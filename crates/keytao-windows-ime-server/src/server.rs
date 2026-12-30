use crate::runtime_state::{
    dispatch_request, reload_candidate, ClientSession, ServerSessionEngine, KEY_WAIT_BUDGET,
};
use crate::voice::VoiceManager;
use keytao_core::deploy_child;
use keytao_core::runtime_log::{self, Level};
use keytao_core::DeployProgress;
use keytao_ime_ipc::{
    read_frame, read_request, read_response, write_frame, ClientRole, EngineError, Request,
    RequestEnvelope, Response, PROTOCOL_VERSION,
};
use keytao_windows_ime::{
    engine_backend::{ImeEngineBackend, InProcEngine},
    engine_status,
    pipe_security::{
        current_identity, keytao_app_root, keytao_runtime_root, pipe_client_identity,
        process_identity, process_image, Identity, OwnedHandle,
    },
};
use parking_lot::Mutex;
use std::{
    fs::File,
    io::{self, Read, Write},
    os::windows::{
        ffi::OsStrExt,
        io::{AsRawHandle, FromRawHandle},
    },
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex as StdMutex, OnceLock,
    },
    time::{Duration, Instant},
};
use windows::{
    core::PCWSTR,
    Win32::{
        Foundation::{
            LocalFree, ERROR_ACCESS_DENIED, ERROR_IO_PENDING, ERROR_PIPE_BUSY,
            ERROR_PIPE_CONNECTED, GENERIC_READ, GENERIC_WRITE, HANDLE, HLOCAL, WAIT_EVENT,
            WAIT_OBJECT_0, WAIT_TIMEOUT,
        },
        Security::{
            Authorization::{
                ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
            },
            PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES,
        },
        Storage::FileSystem::{
            CreateFileW, FindCloseChangeNotification, FindFirstChangeNotificationW,
            FindNextChangeNotification, FlushFileBuffers, ReadFile, WriteFile,
            FILE_FLAG_FIRST_PIPE_INSTANCE, FILE_FLAG_OVERLAPPED, FILE_NOTIFY_CHANGE_FILE_NAME,
            FILE_NOTIFY_CHANGE_LAST_WRITE, FILE_NOTIFY_CHANGE_SIZE, FILE_SHARE_MODE,
            OPEN_EXISTING, PIPE_ACCESS_DUPLEX, SECURITY_IDENTIFICATION, SECURITY_SQOS_PRESENT,
        },
        System::{
            IO::{CancelIoEx, GetOverlappedResult, OVERLAPPED},
            JobObjects::{
                AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
                SetInformationJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
                JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
            },
            Pipes::{
                ConnectNamedPipe, CreateNamedPipeW, DisconnectNamedPipe,
                GetNamedPipeClientProcessId, GetNamedPipeServerProcessId, SetNamedPipeHandleState,
                PIPE_NOWAIT, PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_BYTE, PIPE_UNLIMITED_INSTANCES,
            },
            Threading::{
                CreateEventW, GetCurrentProcess, OpenProcess, ResetEvent, SetEvent,
                WaitForMultipleObjects, WaitForSingleObject, INFINITE,
                PROCESS_QUERY_LIMITED_INFORMATION,
            },
        },
    },
};

/// Shrink per-pipe kernel buffers from 64 KB to 8 KB (messages are < 4 KB).
const PIPE_BUFFER_BYTES: u32 = 8 * 1024;
/// Hibernate an idle client's Rime/Lua session after 30 s with no open composition.
const SESSION_IDLE_HIBERNATE_MS: u32 = 30_000;
/// Worker thread stack size (512 KB vs 1 MB default; safe for librime + Lua).
const SERVER_THREAD_STACK_BYTES: usize = 512 * 1024;

struct SecurityDescriptor(PSECURITY_DESCRIPTOR);
impl Drop for SecurityDescriptor {
    fn drop(&mut self) {
        unsafe {
            LocalFree(HLOCAL(self.0 .0));
        }
    }
}

fn create_pipe(name: &str, sid: &str, first: bool) -> windows::core::Result<OwnedHandle> {
    let sddl: Vec<u16> = crate::engine_config::pipe_sddl(sid)
        .encode_utf16()
        .chain(Some(0))
        .collect();
    let mut descriptor = PSECURITY_DESCRIPTOR::default();
    unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            PCWSTR(sddl.as_ptr()),
            SDDL_REVISION_1,
            &mut descriptor,
            None,
        )
    }?;
    let descriptor = SecurityDescriptor(descriptor);
    let attributes = SECURITY_ATTRIBUTES {
        nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: descriptor.0 .0,
        bInheritHandle: false.into(),
    };
    let name: Vec<u16> = name.encode_utf16().chain(Some(0)).collect();
    let mut flags = PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED;
    if first {
        flags |= FILE_FLAG_FIRST_PIPE_INSTANCE;
    }
    let handle = unsafe {
        CreateNamedPipeW(
            PCWSTR(name.as_ptr()),
            flags,
            PIPE_TYPE_BYTE | PIPE_REJECT_REMOTE_CLIENTS,
            PIPE_UNLIMITED_INSTANCES,
            PIPE_BUFFER_BYTES,
            PIPE_BUFFER_BYTES,
            0,
            Some(&attributes),
        )
    };
    if handle.is_invalid() {
        return Err(windows::core::Error::from_win32());
    }
    Ok(OwnedHandle(handle))
}

fn acquire_listener(
    name: &str,
    identity: &Identity,
    root: &Path,
) -> Result<Option<OwnedHandle>, String> {
    match create_pipe(name, &identity.sid, true) {
        Ok(listener) => return Ok(Some(listener)),
        Err(error) if error.code() == ERROR_ACCESS_DENIED.to_hresult() => {}
        Err(error) => return Err(format!("create exclusive IME pipe: {error}")),
    }
    if !keytao_core::engine_choice::is_enabled(root) {
        return Ok(None);
    }
    let deadline = Instant::now() + Duration::from_secs(3);
    if !request_shutdown(name, identity, deadline)? {
        return Ok(None);
    }
    for _ in 0..30 {
        if Instant::now() >= deadline {
            break;
        }
        match create_pipe(name, &identity.sid, true) {
            Ok(listener) => return Ok(Some(listener)),
            Err(error) if error.code() == ERROR_ACCESS_DENIED.to_hresult() => {}
            Err(error) => return Err(format!("replace IME pipe: {error}")),
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    Err("old IME server did not release its pipe within 3 seconds".into())
}

fn request_shutdown(name: &str, identity: &Identity, deadline: Instant) -> Result<bool, String> {
    let name: Vec<u16> = name.encode_utf16().chain(Some(0)).collect();
    let handle = loop {
        let result = unsafe {
            CreateFileW(
                PCWSTR(name.as_ptr()),
                GENERIC_READ.0 | GENERIC_WRITE.0,
                FILE_SHARE_MODE(0),
                None,
                OPEN_EXISTING,
                SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION,
                HANDLE::default(),
            )
        };
        match result {
            Ok(handle) => break handle,
            Err(error)
                if error.code() == ERROR_PIPE_BUSY.to_hresult() && Instant::now() < deadline =>
            {
                std::thread::sleep(Duration::from_millis(10));
            }
            Err(error) => return Err(format!("connect to old IME server: {error}")),
        }
    };
    let handle = OwnedHandle(handle);
    let mut pid = 0;
    unsafe { GetNamedPipeServerProcessId(handle.0, &mut pid) }.map_err(|e| e.to_string())?;
    let peer = process_identity(pid)?;
    if peer.session_id != identity.session_id {
        return Err("old IME server session does not match".into());
    }
    let image = installed_process(pid, &peer.sid, &identity.sid, &[keytao_runtime_root()])
        .map_err(|error| format!("old IME server failed runtime root verification: {error}"))?;
    let current_image = std::env::current_exe()
        .and_then(|path| path.canonicalize())
        .map_err(|error| format!("resolve current server image: {error}"))?;
    if image
        .to_string_lossy()
        .eq_ignore_ascii_case(&current_image.to_string_lossy())
    {
        return Ok(false);
    }
    unsafe { SetNamedPipeHandleState(handle.0, Some(&PIPE_NOWAIT), None, None) }
        .map_err(|error| format!("set replacement pipe deadline mode: {error}"))?;
    let file = unsafe { File::from_raw_handle(handle.0 .0) };
    std::mem::forget(handle);
    let mut pipe = DeadlinePipe { file, deadline };
    let hello = RequestEnvelope {
        seq: 1,
        message: Request::Hello {
            protocol: PROTOCOL_VERSION - 1,
            client_build: env!("CARGO_PKG_VERSION").into(),
            role: ClientRole::App,
            is_appcontainer: false,
        },
    };
    write_frame(&mut pipe, &hello).map_err(|e| e.to_string())?;
    match read_response(&mut pipe, hello.seq).map_err(|e| e.to_string())? {
        Response::HelloOk { protocol, .. } if protocol == PROTOCOL_VERSION - 1 => {}
        response => return Err(format!("old IME server handshake failed: {response:?}")),
    }
    let shutdown = RequestEnvelope {
        seq: 2,
        message: Request::Shutdown,
    };
    write_frame(&mut pipe, &shutdown).map_err(|e| e.to_string())?;
    match read_response(&mut pipe, shutdown.seq).map_err(|e| e.to_string())? {
        Response::Ok => Ok(true),
        response => Err(format!("old IME server rejected replacement: {response:?}")),
    }
}

struct DeadlinePipe {
    file: File,
    deadline: Instant,
}

impl DeadlinePipe {
    fn check_deadline(&self) -> io::Result<()> {
        if Instant::now() >= self.deadline {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "server replacement timed out",
            ));
        }
        Ok(())
    }

    fn wait(&self) -> io::Result<()> {
        self.check_deadline()?;
        std::thread::sleep(Duration::from_millis(10));
        Ok(())
    }
}

impl Read for DeadlinePipe {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        loop {
            self.check_deadline()?;
            let mut bytes_read = 0;
            // File::read turns ERROR_NO_DATA into EOF before we can retry it.
            let result = unsafe {
                ReadFile(
                    HANDLE(self.file.as_raw_handle()),
                    Some(buffer),
                    Some(&mut bytes_read),
                    None,
                )
            }
            .map_err(|error| error.code().0 & 0xffff);
            match keytao_ime_ipc::classify_read(result, bytes_read)? {
                Some(count) => return Ok(count),
                None => self.wait()?,
            }
        }
    }
}

impl Write for DeadlinePipe {
    fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
        loop {
            self.check_deadline()?;
            match self.file.write(buffer) {
                Ok(0) if !buffer.is_empty() => self.wait()?,
                result => return result,
            }
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        self.file.flush()
    }
}

fn installed_process(
    pid: u32,
    caller_sid: &str,
    server_sid: &str,
    roots: &[Result<PathBuf, String>],
) -> Result<PathBuf, String> {
    let process = OwnedHandle(
        unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) }
            .map_err(|error| format!("open installed caller process: {error}"))?,
    );
    let image = process_image(process.0)
        .map_err(|error| format!("read installed caller image: {error}"))?
        .canonicalize()
        .map_err(|error| format!("resolve installed caller image: {error}"))?;
    if !crate::authorization::installed_caller(
        caller_sid,
        server_sid,
        &image,
        roots.iter().filter_map(|root| root.as_deref().ok()),
    ) {
        return Err(format!(
            "caller image or user is outside the trusted KeyTao roots: {roots:?}"
        ));
    }
    Ok(image)
}

type Runtime = crate::runtime_state::Runtime<InProcEngine>;

const SESSION_WAIT_BUDGET: Duration = Duration::from_secs(29);
static MAINTENANCE_LOCK: Mutex<()> = Mutex::new(());

fn ensure_deploy_job() -> Result<(), String> {
    // Keep the sole, non-inherited handle until server exit; children inherit job membership.
    static JOB: OnceLock<Result<OwnedHandle, String>> = OnceLock::new();
    JOB.get_or_init(|| {
        let job = OwnedHandle(
            unsafe { CreateJobObjectW(None, PCWSTR::null()) }
                .map_err(|error| format!("create deploy job: {error}"))?,
        );
        let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        unsafe {
            SetInformationJobObject(
                job.0,
                JobObjectExtendedLimitInformation,
                &limits as *const _ as *const _,
                std::mem::size_of_val(&limits) as u32,
            )
        }
        .map_err(|error| format!("configure deploy job: {error}"))?;
        // Joining before spawn avoids an orphan window between spawn and assignment.
        unsafe { AssignProcessToJobObject(job.0, GetCurrentProcess()) }
            .map_err(|error| format!("join deploy job: {error}"))?;
        Ok(job)
    })
    .as_ref()
    .map(|_| ())
    .map_err(Clone::clone)
}

fn deploy(
    runtime: &Mutex<Runtime>,
    package_plan: Option<&str>,
    progress: impl FnMut(&DeployProgress),
) -> Result<(), String> {
    let _deploy = MAINTENANCE_LOCK.lock();
    let root = keytao_core::default_user_data_dir().ok_or("cannot determine Rime directory")?;
    let migrating = keytao_core::RuntimeDirs::needs_migration(&root);
    ensure_deploy_job()?;
    let executable = std::env::current_exe().map_err(|error| error.to_string())?;
    let mut command = std::process::Command::new(executable);
    if let Some(plan) = package_plan {
        command.env(deploy_child::PACKAGE_TARGETS_ENV, plan);
    }
    // Published generations keep the old build available while the child compiles.
    runtime.lock().deploying = true;
    let result = deploy_child::run_deploy_child_command_with_progress(
        &mut command,
        Duration::from_secs(600),
        progress,
    );
    runtime.lock().deploying = false;
    result?;
    if package_plan.is_none() {
        keytao_core::ReloadStamp::write(&root)?;
        refresh(runtime)?;
    }
    drop(_deploy);
    if migrating && keytao_core::RuntimeDirs::migration_complete(&root) {
        if let Err(error) = keytao_app_core::windows_public_schemas::publish_active_if_needed(&root) {
            keytao_app_core::windows_public_schemas::public_warning("migration", &error);
        }
    }
    Ok(())
}

impl Runtime {
    fn write_status(error: Option<&str>, schema: Option<String>) {
        if let Some(dir) = keytao_core::default_user_data_dir() {
            if let Err(error) = engine_status::write_status(&dir, error, schema.as_deref()) {
                keytao_core::rt_log!(
                    Level::Info,
                    "ipc",
                    "status_write_failed",
                    msg = error.to_string()
                );
            }
        }
    }

    fn session(&self) -> Result<(InProcEngine, u64, String), String> {
        let engine = self.engine.as_ref().unwrap().fork_session()?;
        let schema_id = ImeEngineBackend::state(&engine).schema_id;
        Ok((engine, self.generation, schema_id))
    }

    fn shutdown(&mut self, only_when_disabled: Option<&Path>) -> Result<bool, String> {
        let _init = keytao_app_core::ime_status::windows::WindowsImeEngineInitGuard::acquire()?;
        if only_when_disabled.is_some_and(keytao_core::engine_choice::is_enabled) {
            return Ok(false);
        }
        if let Some(engine) = &self.engine {
            engine.shutdown_server()?;
        }
        self.ready = false;
        self.engine = None;
        runtime_log::flush_blocking(Duration::from_millis(200));
        Ok(true)
    }
}

// Callers hold MAINTENANCE_LOCK so deployment cannot race the unlocked checks/reload.
fn refresh(runtime: &Mutex<Runtime>) -> Result<bool, String> {
    if let Some(engine) = reload_candidate(runtime, InProcEngine::reload_needed) {
        let was_ready = {
            let mut runtime = runtime.lock();
            let was_ready = runtime.ready;
            runtime.ready = false;
            runtime.refreshing = true;
            was_ready
        };
        let result = engine.reload_server();
        if result
            .as_ref()
            .is_err_and(|error| error == keytao_core::PACKAGE_SWITCH_PENDING)
        {
            let mut runtime = runtime.lock();
            runtime.ready = was_ready;
            runtime.refreshing = false;
            return Ok(false);
        }
        let schema = result
            .as_ref()
            .ok()
            .map(|_| ImeEngineBackend::state(engine.as_ref()).schema_id);
        {
            let mut runtime = runtime.lock();
            // Schema-only requests preserve sessions, including their composition.
            if was_ready && !matches!(&result, Ok(false)) {
                runtime.generation = runtime.generation.wrapping_add(1);
            }
            runtime.ready = result.is_ok();
            runtime.refreshing = false;
        }
        Runtime::write_status(result.as_ref().err().map(String::as_str), schema);
        result?;
    } else if runtime.lock().engine.is_none() {
        let build_started = Instant::now();
        if let Some(provider) = keytao_app_core::prediction::HttpPredictionProvider::for_desktop() {
            keytao_windows_ime::engine_backend::set_global_prediction_provider(Some(Arc::new(
                provider,
            )));
        }
        let engine = Arc::new(InProcEngine::default());
        let result = engine.build_server();
        keytao_core::rt_log!(
            Level::Info,
            "lifecycle",
            "server_build_end",
            dur_ms = build_started.elapsed().as_secs_f64() * 1000.0,
            ok = result.is_ok(),
        );
        Runtime::write_status(
            result.as_ref().err().map(String::as_str),
            result.as_ref().ok().map(|handle| handle.schema_id.clone()),
        );
        result?;
        let mut runtime = runtime.lock();
        runtime.engine = Some(engine);
        runtime.generation = runtime.generation.wrapping_add(1);
        runtime.ready = true;
    }
    Ok(true)
}

/// Idle safety net for writers the root notification cannot see: request files
/// under runtime/<package>/ and the runtime/ migration marker.
const IDLE_WAIT_MS: u32 = 5_000;
/// The previous poll cadence, kept only while work was claimed or deferred.
const RETRY_WAIT_MS: u32 = 500;

/// Auto-reset event: key requests set it so the reload thread claims in-process
/// Lua requests right after the key. Sets before the next wait coalesce.
static CLAIM_WAKE: OnceLock<OwnedHandle> = OnceLock::new();

/// Requests that can run the Lua processor writing `.keytao-action.json`/`.keytao-redeploy`.
fn wakes_claims(request: &Request) -> bool {
    matches!(
        request,
        Request::ProcessKeys { .. }
            | Request::ProcessEnter
            | Request::SelectCandidate { .. }
            | Request::ChangePage { .. }
    )
}

fn win32_io_error(error: windows::core::Error) -> io::Error {
    io::Error::from_raw_os_error((error.code().0 & 0xffff) as i32)
}

/// Overlapped byte-mode named pipe wrapper with small read buffering and an
/// idle-timeout wait that runs a hook once before sleeping `INFINITE` on the
/// same pending `ReadFile` (zero polling wake-ups after hibernation).
struct OverlappedPipe {
    handle: OwnedHandle,
    read_event: OwnedHandle,
    write_event: OwnedHandle,
    read_buf: [u8; 4096],
    read_pos: usize,
    read_len: usize,
    read_timeout_ms: Option<u32>,
}

impl OverlappedPipe {
    fn new(handle: OwnedHandle) -> Result<Self, String> {
        let read_event = OwnedHandle(
            unsafe { CreateEventW(None, true, false, PCWSTR::null()) }
                .map_err(|error| format!("create pipe read event: {error}"))?,
        );
        let write_event = OwnedHandle(
            unsafe { CreateEventW(None, true, false, PCWSTR::null()) }
                .map_err(|error| format!("create pipe write event: {error}"))?,
        );
        Ok(Self {
            handle,
            read_event,
            write_event,
            read_buf: [0u8; 4096],
            read_pos: 0,
            read_len: 0,
            read_timeout_ms: None,
        })
    }

    fn raw_handle(&self) -> HANDLE {
        self.handle.0
    }

    /// Ensure at least one byte is buffered. When idle for `idle_timeout_ms`,
    /// invokes `on_idle` once while the kernel `ReadFile` stays pending and then
    /// waits `INFINITE` until data or EOF arrives.
    fn wait_for_data_or_idle(
        &mut self,
        idle_timeout_ms: u32,
        on_idle: impl FnOnce(),
    ) -> io::Result<()> {
        if self.read_pos < self.read_len {
            return Ok(());
        }
        let _ = unsafe { ResetEvent(self.read_event.0) };
        let mut overlapped = OVERLAPPED {
            hEvent: self.read_event.0,
            ..Default::default()
        };
        let mut bytes_read = 0u32;
        let result = unsafe {
            ReadFile(
                self.handle.0,
                Some(&mut self.read_buf),
                Some(&mut bytes_read),
                Some(&mut overlapped),
            )
        };
        match result {
            Ok(()) => {}
            Err(error) if error.code() == ERROR_IO_PENDING.to_hresult() => {
                if idle_timeout_ms != INFINITE {
                    let wait = unsafe { WaitForSingleObject(self.read_event.0, idle_timeout_ms) };
                    if wait == WAIT_TIMEOUT {
                        on_idle();
                    }
                }
                unsafe {
                    GetOverlappedResult(self.handle.0, &overlapped, &mut bytes_read, true)
                }
                .map_err(win32_io_error)?;
            }
            Err(error) => return Err(win32_io_error(error)),
        }
        if bytes_read == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "pipe closed",
            ));
        }
        self.read_pos = 0;
        self.read_len = bytes_read as usize;
        Ok(())
    }

    fn read_overlapped(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        let _ = unsafe { ResetEvent(self.read_event.0) };
        let mut overlapped = OVERLAPPED {
            hEvent: self.read_event.0,
            ..Default::default()
        };
        let mut bytes_read = 0u32;
        let result = unsafe {
            ReadFile(
                self.handle.0,
                Some(buffer),
                Some(&mut bytes_read),
                Some(&mut overlapped),
            )
        };
        match result {
            Ok(()) => Ok(bytes_read as usize),
            Err(error) if error.code() == ERROR_IO_PENDING.to_hresult() => {
                if let Some(timeout_ms) = self.read_timeout_ms {
                    let wait = unsafe { WaitForSingleObject(self.read_event.0, timeout_ms) };
                    if wait == WAIT_TIMEOUT {
                        let _ = unsafe { CancelIoEx(self.handle.0, Some(&overlapped)) };
                        let _ = unsafe {
                            GetOverlappedResult(self.handle.0, &overlapped, &mut bytes_read, true)
                        };
                        return Err(io::Error::new(
                            io::ErrorKind::TimedOut,
                            "pipe read timed out",
                        ));
                    }
                }
                unsafe {
                    GetOverlappedResult(self.handle.0, &overlapped, &mut bytes_read, true)
                }
                .map_err(win32_io_error)?;
                Ok(bytes_read as usize)
            }
            Err(error) => Err(win32_io_error(error)),
        }
    }
}

impl Read for OverlappedPipe {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if buffer.is_empty() {
            return Ok(0);
        }
        if self.read_pos < self.read_len {
            let available = self.read_len - self.read_pos;
            let count = available.min(buffer.len());
            buffer[..count].copy_from_slice(&self.read_buf[self.read_pos..self.read_pos + count]);
            self.read_pos += count;
            return Ok(count);
        }
        if buffer.len() < self.read_buf.len() {
            let mut tmp = [0u8; 4096];
            let count = self.read_overlapped(&mut tmp)?;
            if count == 0 {
                return Ok(0);
            }
            let copy = count.min(buffer.len());
            buffer[..copy].copy_from_slice(&tmp[..copy]);
            if count > copy {
                let rem = count - copy;
                self.read_buf[..rem].copy_from_slice(&tmp[copy..count]);
                self.read_pos = 0;
                self.read_len = rem;
            }
            return Ok(copy);
        }
        self.read_overlapped(buffer)
    }
}

impl Write for OverlappedPipe {
    fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
        if buffer.is_empty() {
            return Ok(0);
        }
        let _ = unsafe { ResetEvent(self.write_event.0) };
        let mut overlapped = OVERLAPPED {
            hEvent: self.write_event.0,
            ..Default::default()
        };
        let mut written = 0u32;
        let result = unsafe {
            WriteFile(
                self.handle.0,
                Some(buffer),
                Some(&mut written),
                Some(&mut overlapped),
            )
        };
        match result {
            Ok(()) => Ok(written as usize),
            Err(error) if error.code() == ERROR_IO_PENDING.to_hresult() => {
                unsafe {
                    GetOverlappedResult(self.handle.0, &overlapped, &mut written, true)
                }
                .map_err(win32_io_error)?;
                Ok(written as usize)
            }
            Err(error) => Err(win32_io_error(error)),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

struct ReloadNotification {
    root: HANDLE,
    runtime_dir: PathBuf,
    runtime: Option<HANDLE>,
}

impl ReloadNotification {
    fn watch_dir(dir: &Path, watch_subtree: bool) -> Option<HANDLE> {
        let path: Vec<u16> = dir.as_os_str().encode_wide().chain(Some(0)).collect();
        unsafe {
            FindFirstChangeNotificationW(
                PCWSTR(path.as_ptr()),
                watch_subtree,
                FILE_NOTIFY_CHANGE_LAST_WRITE
                    | FILE_NOTIFY_CHANGE_FILE_NAME
                    | FILE_NOTIFY_CHANGE_SIZE,
            )
        }
        .ok()
    }

    fn new(dir: &Path) -> Option<Self> {
        let root = Self::watch_dir(dir, false)?;
        let runtime_dir = dir.join("runtime");
        let runtime = Self::watch_dir(&runtime_dir, true);
        Some(Self {
            root,
            runtime_dir,
            runtime,
        })
    }

    /// True when both the root directory and `runtime/` subtree are watched so
    /// the reload thread can sleep `INFINITE` with zero idle wake-ups.
    fn covers_runtime_subtree(&self) -> bool {
        self.runtime.is_some()
    }

    fn maybe_attach_runtime(&mut self) {
        if self.runtime.is_none() && self.runtime_dir.is_dir() {
            self.runtime = Self::watch_dir(&self.runtime_dir, true);
        }
    }

    fn wait(&mut self, timeout_ms: u32) -> bool {
        self.maybe_attach_runtime();
        let wake = CLAIM_WAKE.get().map(|event| event.0);
        let mut handles = [HANDLE::default(); 3];
        let mut count = 0usize;
        handles[count] = self.root;
        count += 1;
        let runtime_idx = if let Some(rt) = self.runtime {
            let idx = count;
            handles[count] = rt;
            count += 1;
            Some(idx)
        } else {
            None
        };
        let wake_idx = if let Some(event) = wake {
            let idx = count;
            handles[count] = event;
            count += 1;
            Some(idx)
        } else {
            None
        };
        match unsafe { WaitForMultipleObjects(&handles[..count], false, timeout_ms) } {
            // Rearm before refreshing so a stamp written during reload is still observed.
            WAIT_OBJECT_0 => {
                let ok = unsafe { FindNextChangeNotification(self.root) }.is_ok();
                self.maybe_attach_runtime();
                ok
            }
            ev if runtime_idx.is_some_and(|idx| ev == WAIT_EVENT(idx as u32)) => {
                if let Some(rt) = self.runtime {
                    if unsafe { FindNextChangeNotification(rt) }.is_err() {
                        let _ = unsafe { FindCloseChangeNotification(rt) };
                        self.runtime = None;
                    }
                }
                true
            }
            ev if wake_idx.is_some_and(|idx| ev == WAIT_EVENT(idx as u32)) => true,
            WAIT_TIMEOUT => true,
            _ => false,
        }
    }
}

impl Drop for ReloadNotification {
    fn drop(&mut self) {
        let _ = unsafe { FindCloseChangeNotification(self.root) };
        if let Some(rt) = self.runtime.take() {
            let _ = unsafe { FindCloseChangeNotification(rt) };
        }
    }
}

pub fn run() -> Result<(), String> {
    let dir =
        keytao_core::default_user_data_dir().ok_or("cannot determine KeyTao user directory")?;
    if !keytao_core::engine_choice::is_enabled(&dir) {
        return Ok(());
    }
    let identity = Arc::new(current_identity()?);
    runtime_log::init(&dir, "windows-ime-server");
    let name = crate::engine_config::pipe_name(&identity.sid, identity.session_id);
    let runtime = Arc::new(Mutex::new(Runtime::default()));
    let voice = VoiceManager::new_for_server();
    let Some(mut listener) = acquire_listener(&name, &identity, &dir)? else {
        return Ok(());
    };
    if !keytao_core::engine_choice::is_enabled(&dir) {
        return Ok(());
    }
    // Without the event, in-process Lua requests fall back to the idle safety net.
    if let Ok(event) = unsafe { CreateEventW(None, false, false, PCWSTR::null()) } {
        let _ = CLAIM_WAKE.set(OwnedHandle(event));
    }
    // Pre-warm Rime/Lua in the background right after binding the pipe so the
    // first program to focus after login does not pay cold init on its first key.
    {
        let warmup_runtime = Arc::clone(&runtime);
        let _ = std::thread::Builder::new()
            .name("ime-runtime-warmup".into())
            .stack_size(SERVER_THREAD_STACK_BYTES)
            .spawn(move || {
                let _maintenance = MAINTENANCE_LOCK.lock();
                if warmup_runtime.lock().engine.is_none() {
                    if let Err(error) = refresh(&warmup_runtime) {
                        keytao_core::rt_log!(
                            Level::Info,
                            "ipc",
                            "startup_warmup_failed",
                            msg = error
                        );
                    }
                }
            });
    }
    loop {
        let watched_runtime = Arc::clone(&runtime);
        let watched_voice = Arc::clone(&voice);
        let watched_dir = dir.clone();
        let mut stamp = keytao_core::ReloadStampGate::new(&watched_dir);
        let started = std::thread::Builder::new()
            .name("ime-runtime-reload".into())
            .stack_size(SERVER_THREAD_STACK_BYTES)
            .spawn(move || {
                let mut notification = ReloadNotification::new(&watched_dir);
                let mut retry_soon = false;
                loop {
                    let timeout = if std::mem::take(&mut retry_soon) {
                        RETRY_WAIT_MS
                    } else if notification
                        .as_ref()
                        .is_some_and(ReloadNotification::covers_runtime_subtree)
                    {
                        INFINITE
                    } else {
                        IDLE_WAIT_MS
                    };
                    if !notification.as_mut().is_some_and(|n| n.wait(timeout)) {
                        drop(notification.take());
                        std::thread::sleep(Duration::from_secs(1));
                        notification = ReloadNotification::new(&watched_dir);
                    }
                    if !keytao_core::engine_choice::is_enabled(&watched_dir) {
                        if let Some(_maintenance) = MAINTENANCE_LOCK.try_lock() {
                            match watched_runtime.lock().shutdown(Some(&watched_dir)) {
                                Ok(true) => {
                                    watched_voice.shutdown();
                                    std::process::exit(0);
                                }
                                Ok(false) => {}
                                Err(error) => {
                                    keytao_core::rt_log!(Level::Info, "ipc", "shutdown_failed", msg = error);
                                }
                            }
                        } else {
                            retry_soon = true;
                        }
                        continue;
                    }
                    if let Some(action) =
                        keytao_core::deploy_child::claim_lua_action(&watched_dir)
                    {
                        let staged =
                            keytao_core::lua_action::stage_quick_add_action(&watched_dir, &action);
                        if let Err(error) = staged.and_then(|()| {
                            std::process::Command::new("rundll32.exe")
                                .args(["url.dll,FileProtocolHandler", "keytao://ime/quick-add"])
                                .spawn()
                        }) {
                            keytao_core::rt_log!(
                                Level::Info,
                                "ipc",
                                "dictionary_action_launch_failed",
                                msg = error.to_string()
                            );
                        }
                        retry_soon = true;
                        continue;
                    }
                    if keytao_core::deploy_child::claim_redeploy_request(&watched_dir) {
                        match deploy(&watched_runtime, None, |_| {}) {
                            Ok(()) => {
                                if let Some(signature) = stamp.pending() {
                                    stamp.commit(signature);
                                }
                            }
                            Err(error) => {
                                keytao_core::rt_log!(
                                    Level::Info,
                                    "ipc",
                                    "lua_redeploy_failed",
                                    msg = error
                                );
                            }
                        }
                        retry_soon = true;
                        continue;
                    }
                    // Status/current-schema writes and timeouts are not reload requests.
                    let Some(signature) = stamp.pending() else {
                        continue;
                    };
                    let Some(_maintenance) = MAINTENANCE_LOCK.try_lock() else {
                        retry_soon = true;
                        continue;
                    };
                    if watched_runtime.lock().engine.is_none() {
                        continue;
                    }
                    let result = refresh(&watched_runtime);
                    if matches!(&result, Ok(true)) {
                        stamp.commit(signature);
                    }
                    drop(_maintenance);
                    if let Err(error) = result {
                        keytao_core::rt_log!(Level::Info, "ipc", "reload_failed", msg = error);
                        std::thread::sleep(Duration::from_secs(5));
                        retry_soon = true;
                    }
                }
            });
        match started {
            Ok(_) => break,
            Err(error) => {
                keytao_core::rt_log!(
                    Level::Info,
                    "ipc",
                    "reload_thread_failed",
                    severity = "warn",
                    msg = error.to_string()
                );
                std::thread::sleep(Duration::from_millis(100));
            }
        }
    }
    let accept_event = OwnedHandle(
        unsafe { CreateEventW(None, true, false, PCWSTR::null()) }
            .map_err(|error| format!("create accept event: {error}"))?,
    );
    loop {
        let _ = unsafe { ResetEvent(accept_event.0) };
        let mut accept_overlapped = OVERLAPPED {
            hEvent: accept_event.0,
            ..Default::default()
        };
        let connected = unsafe { ConnectNamedPipe(listener.0, Some(&mut accept_overlapped)) };
        if let Err(error) = connected {
            let code = error.code();
            if code == ERROR_IO_PENDING.to_hresult() {
                let mut transferred = 0u32;
                if let Err(wait_error) = unsafe {
                    GetOverlappedResult(listener.0, &accept_overlapped, &mut transferred, true)
                } {
                    keytao_core::rt_log!(
                        Level::Info,
                        "ipc",
                        "accept_failed",
                        severity = "warn",
                        msg = wait_error.to_string()
                    );
                    let _ = unsafe { DisconnectNamedPipe(listener.0) };
                    std::thread::sleep(Duration::from_millis(100));
                    continue;
                }
            } else if code != ERROR_PIPE_CONNECTED.to_hresult() {
                keytao_core::rt_log!(
                    Level::Info,
                    "ipc",
                    "accept_failed",
                    severity = "warn",
                    msg = error.to_string()
                );
                let _ = unsafe { DisconnectNamedPipe(listener.0) };
                std::thread::sleep(Duration::from_millis(100));
                continue;
            }
        }
        // Keep this instance open on failure so another process cannot acquire the pipe name.
        let next = match create_pipe(&name, &identity.sid, false) {
            Ok(next) => next,
            Err(error) => {
                keytao_core::rt_log!(
                    Level::Info,
                    "ipc",
                    "create_next_pipe_failed",
                    severity = "warn",
                    msg = error.to_string()
                );
                let _ = unsafe { DisconnectNamedPipe(listener.0) };
                std::thread::sleep(Duration::from_millis(100));
                continue;
            }
        };
        let connection = Arc::new(StdMutex::new(Some(std::mem::replace(&mut listener, next))));
        let client_connection = Arc::clone(&connection);
        let identity = identity.clone();
        let runtime = runtime.clone();
        let voice = Arc::clone(&voice);
        if let Err(error) = std::thread::Builder::new()
            .name("ime-pipe-client".into())
            .stack_size(SERVER_THREAD_STACK_BYTES)
            .spawn(move || {
                let connection = client_connection
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .take()
                    .unwrap();
                if let Err(error) = serve(connection, &identity, &runtime, &voice) {
                    keytao_core::rt_log!(Level::Info, "ipc", "connection_closed", msg = error);
                }
            })
        {
            keytao_core::rt_log!(
                Level::Info,
                "ipc",
                "client_thread_failed",
                severity = "warn",
                msg = error.to_string()
            );
            if let Some(connection) = connection.lock().unwrap_or_else(|p| p.into_inner()).take() {
                reject_busy_connection(connection, &error.to_string());
            }
        }
    }
}

fn reject_busy_connection(pipe: OwnedHandle, reason: &str) {
    let Ok(mut pipe) = OverlappedPipe::new(pipe) else {
        return;
    };
    pipe.read_timeout_ms = Some(250);
    let Ok(hello) = read_frame::<_, RequestEnvelope>(&mut pipe) else {
        return;
    };
    if write_frame(
        &mut pipe,
        &hello.reply(Response::HelloErr(format!("server busy: {reason}"))),
    )
    .is_ok()
    {
        // Keep the reply alive until the client closes, without an unbounded FlushFileBuffers.
        let _ = io::copy(&mut pipe, &mut io::sink());
    }
}

static NEXT_SESSION_ID: AtomicU64 = AtomicU64::new(1);

struct VoiceSessionGuard<'a> {
    voice: &'a VoiceManager,
    session_id: u64,
}

impl Drop for VoiceSessionGuard<'_> {
    fn drop(&mut self) {
        self.voice.on_session_closed(self.session_id);
    }
}

fn serve(
    pipe: OwnedHandle,
    server: &Identity,
    runtime: &Mutex<Runtime>,
    voice: &Arc<VoiceManager>,
) -> Result<(), String> {
    let mut pipe = OverlappedPipe::new(pipe)?;
    let handle = pipe.raw_handle();
    let mut pid = 0;
    let authenticated = crate::handshake::accept(
        &mut pipe,
        || {
            unsafe { GetNamedPipeClientProcessId(handle, &mut pid) }
                .map_err(|error| format!("read pipe client pid: {error}"))?;
            let client = pipe_client_identity(handle, pid)?;
            if !crate::authorization::same_user_session(
                &client.sid,
                &server.sid,
                client.session_id,
                server.session_id,
            ) {
                return Err("pipe client user or session does not match".into());
            }
            Ok(client)
        },
        env!("CARGO_PKG_VERSION"),
    );
    let (hello, client) = match authenticated {
        Ok(Some(authenticated)) => authenticated,
        Ok(None) => return Ok(()),
        Err(error) => {
            // The shared logger has no Warn level and reserves pid for the server process.
            eprintln!("WARN KeyTao IME server rejected client {pid}: {error}");
            keytao_core::rt_log!(
                Level::Info,
                "ipc",
                "hello_rejected",
                severity = "warn",
                client_pid = pid,
                msg = error.clone()
            );
            // Do not discard a rejection reply when closing the server end immediately.
            let _ = unsafe { FlushFileBuffers(handle) };
            return Err(error);
        }
    };
    keytao_core::rt_log!(
        Level::Info,
        "ipc",
        "client_authenticated",
        client_pid = pid,
        is_appcontainer = client.is_appcontainer
    );
    let role = match hello.message {
        Request::Hello { role, .. } => role,
        _ => unreachable!(),
    };
    let session_id = NEXT_SESSION_ID.fetch_add(1, Ordering::Relaxed);
    let _voice_guard = VoiceSessionGuard { voice, session_id };
    // Decided once per connection from the kernel pipe client token
    // (`pipe_client_identity`), never from the untrusted `Hello` payload.
    // Low-integrity or unreadable integrity tokens are treated identically to
    // AppContainer clients (no voice shortcut, Unsupported on voice RPCs).
    let mut session = ClientSession::new(
        session_id,
        Some(client.is_appcontainer),
        client.integrity_level,
        voice.helper_exists(),
    );
    let mut sequence = hello.seq;
    loop {
        let idle_timeout = if session.has_live_engine() {
            SESSION_IDLE_HIBERNATE_MS
        } else {
            INFINITE
        };
        pipe.wait_for_data_or_idle(idle_timeout, || {
            let _ = session.hibernate_if_idle();
        })
        .map_err(|e| e.to_string())?;
        let request: RequestEnvelope = read_request(&mut pipe).map_err(|e| e.to_string())?;
        if request.seq <= sequence {
            return Err("non-increasing request sequence".into());
        }
        sequence = request.seq;
        let shutdown = matches!(request.message, Request::Shutdown);
        // A replacement must wait for deployment/userdb maintenance before exiting.
        let mut shutdown_guard = if shutdown
            && !client.is_appcontainer
            && installed_process(
                pid,
                &client.sid,
                &server.sid,
                &[keytao_app_root(), keytao_runtime_root()],
            )
            .is_ok()
        {
            Some((MAINTENANCE_LOCK.lock(), runtime.lock()))
        } else {
            None
        };
        let response = if shutdown {
            if let Some((_, runtime)) = &mut shutdown_guard {
                match runtime.shutdown(None) {
                    Ok(_) => Response::Ok,
                    Err(error) => Response::Err(EngineError::Failed(error)),
                }
            } else {
                Response::Err(EngineError::Failed(
                    "Shutdown requires an authenticated caller under the KeyTao app or runtime root".into(),
                ))
            }
        } else if matches!(
            request.message,
            Request::Deploy | Request::DeployPackages { .. }
        ) {
            // Identification tokens' AppContainer flag cannot independently authorize deployment.
            if crate::authorization::deployment_allowed(
                role,
                client.is_appcontainer,
                installed_process(pid, &client.sid, &server.sid, &[keytao_app_root()]).is_ok(),
            ) {
                let package_plan = match &request.message {
                    Request::DeployPackages { plan } => Some(plan.as_str()),
                    _ => None,
                };
                Response::Deployed(deploy(runtime, package_plan, |progress| {
                    if package_plan.is_some() {
                        // A disconnected App must not interrupt the deployment or engine reload.
                        let _ = write_frame(
                            &mut pipe,
                            &request.reply(Response::DeployProgress(progress.clone())),
                        );
                    }
                }))
            } else {
                Response::Deployed(Err(
                    "Deploy requires an authenticated App caller under the KeyTao app root".into(),
                ))
            }
        } else {
            dispatch(&request.message, &mut session, runtime, voice)
        };
        let exit = shutdown && matches!(response, Response::Ok);
        let written = write_frame(&mut pipe, &request.reply(response));
        if exit {
            voice.shutdown();
            // Flush waits until the replacement consumes the acknowledgment.
            if written.is_ok() {
                let _ = unsafe { FlushFileBuffers(pipe.raw_handle()) };
            }
            std::process::exit(0);
        }
        // After the reply, so the claim's file I/O stays off the key path.
        if wakes_claims(&request.message) {
            if let Some(event) = CLAIM_WAKE.get() {
                let _ = unsafe { SetEvent(event.0) };
            }
        }
        written.map_err(|e| e.to_string())?;
    }
}

impl ServerSessionEngine for InProcEngine {
    fn set_voice_available(&self, available: bool) {
        InProcEngine::set_voice_available(self, available);
    }

    fn process_keys(&self, keys: &[(u32, u32)]) -> Option<keytao_core::KeyProcessResult> {
        ImeEngineBackend::process_keys(self, keys)
    }

    fn process_enter(&self) -> Option<keytao_core::KeyProcessResult> {
        ImeEngineBackend::process_enter(self)
    }

    fn select_candidate_on_page(&self, index: usize) -> Option<keytao_core::ImeState> {
        ImeEngineBackend::select_candidate_on_page(self, index)
    }

    fn change_page(&self, backward: bool) -> Option<keytao_core::ImeState> {
        ImeEngineBackend::change_page(self, backward)
    }

    fn reset(&self) -> Option<keytao_core::ImeState> {
        ImeEngineBackend::reset(self)
    }

    fn state(&self) -> keytao_core::ImeState {
        ImeEngineBackend::state(self)
    }

    fn candidate_word_action(
        &self,
        index: usize,
    ) -> Option<keytao_core::lua_action::LuaActionRequest> {
        ImeEngineBackend::candidate_word_action(self, index)
    }

    fn set_input_policy(
        &self,
        policy: keytao_core::InputContextPolicy,
    ) -> Option<keytao_core::ImeState> {
        ImeEngineBackend::set_input_policy(self, policy)
    }

    fn set_context_ascii_mode(&self, enabled: Option<bool>) -> Option<keytao_core::ImeState> {
        ImeEngineBackend::set_context_ascii_mode(self, enabled)
    }

    fn set_english_mode(&self, enabled: bool) -> Result<keytao_core::ImeState, String> {
        ImeEngineBackend::set_english_mode(self, enabled)
    }

    fn key_left_to_application(&self, keysym: u32, mask: u32) {
        ImeEngineBackend::key_left_to_application(self, keysym, mask);
    }

    fn mark_prediction_in_use(&self) {
        ImeEngineBackend::mark_prediction_in_use(self);
    }

    fn forget_habit_suggestion(&self, text: &str) -> Option<keytao_core::ImeState> {
        ImeEngineBackend::forget_habit_suggestion(self, text)
    }
}

fn create_session(
    runtime: &Mutex<Runtime>,
    deadline: Instant,
) -> Result<(InProcEngine, u64, String), EngineError> {
    let result = loop {
        let current = runtime.try_lock_until(deadline).ok_or(EngineError::Busy)?;
        let now = Instant::now();
        if now >= deadline {
            return Err(EngineError::Busy);
        }
        if current.deploying && current.ready {
            // Staging keeps the live engine available to new sessions too.
            break current.session();
        }
        drop(current);
        let poll_until = deadline.min(now + KEY_WAIT_BUDGET);
        let Some(_maintenance) = MAINTENANCE_LOCK.try_lock_until(poll_until) else {
            continue;
        };
        if Instant::now() >= deadline {
            return Err(EngineError::Busy);
        }
        refresh(runtime).map_err(EngineError::Failed)?;
        let current = runtime.try_lock_until(deadline).ok_or(EngineError::Busy)?;
        if Instant::now() >= deadline {
            return Err(EngineError::Busy);
        }
        break current.session();
    };
    result.map_err(EngineError::Failed)
}

fn dispatch(
    request: &Request,
    session: &mut ClientSession<InProcEngine>,
    runtime: &Mutex<Runtime>,
    voice: &Arc<VoiceManager>,
) -> Response {
    dispatch_request(request, session, runtime, voice, || {
        create_session(runtime, Instant::now() + SESSION_WAIT_BUDGET)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use keytao_ime_ipc::VoicePhase;
    use keytao_voice::HelperSpec;
    use windows::Win32::System::Threading::WaitForSingleObject;

    fn test_voice_manager() -> Arc<VoiceManager> {
        VoiceManager::with_config(None, crate::voice::SILENT_CLIENT_TIMEOUT, Arc::new(|| None))
    }

    #[test]
    fn only_key_requests_wake_the_claim_thread() {
        for request in [
            Request::ProcessKeys { keys: vec![] },
            Request::ProcessEnter,
            Request::SelectCandidate { index: 0 },
            Request::ChangePage { backward: false },
        ] {
            assert!(wakes_claims(&request), "{request:?}");
        }
        for request in [
            Request::GetState,
            Request::Generation,
            Request::Reset,
            Request::CreateSession,
            Request::SetEnglishMode { enabled: true },
            Request::SetContextAsciiMode { enabled: None },
            Request::VoiceToggle,
            Request::VoiceCancel,
            Request::VoicePoll { ack: 0 },
        ] {
            assert!(!wakes_claims(&request), "{request:?}");
        }
    }

    #[test]
    fn reload_notification_rearms_after_stamp_changes() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-reload-notification-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&dir).unwrap();
        let mut notification = ReloadNotification::new(&dir).unwrap();
        for contents in ["first", "second"] {
            std::fs::write(keytao_core::ReloadStamp::path(&dir), contents).unwrap();
            assert_eq!(
                unsafe { WaitForSingleObject(notification.root, 5_000) },
                WAIT_OBJECT_0
            );
            assert!(notification.wait(IDLE_WAIT_MS));
        }
        drop(notification);
        std::fs::remove_dir_all(&dir).unwrap();
        assert!(ReloadNotification::new(&dir).is_none());
    }

    #[test]
    fn requests_cannot_use_an_uncreated_session() {
        let runtime = Mutex::new(Runtime::default());
        let voice = test_voice_manager();
        let mut session = ClientSession::default();
        for request in [
            Request::ProcessEnter,
            Request::Reset,
            Request::GetState,
            Request::SetContextAsciiMode {
                enabled: Some(true),
            },
            Request::ProcessKeys {
                keys: vec![(97, 0)],
            },
        ] {
            assert!(matches!(
                dispatch(&request, &mut session, &runtime, &voice),
                Response::Err(EngineError::NotReady)
            ));
        }
    }

    #[test]
    fn create_session_returns_busy_during_unready_deployment() {
        let _maintenance = MAINTENANCE_LOCK.lock();
        let runtime = Mutex::new(Runtime {
            deploying: true,
            ..Runtime::default()
        });
        assert!(matches!(
            create_session(&runtime, Instant::now() + Duration::from_millis(10)),
            Err(EngineError::Busy)
        ));
    }

    #[test]
    fn deployment_dispatch_requires_authenticated_caller_authorization() {
        let voice = test_voice_manager();
        for request in [
            Request::Deploy,
            Request::DeployPackages { plan: "[]".into() },
        ] {
            assert!(matches!(
                dispatch(
                    &request,
                    &mut ClientSession::default(),
                    &Mutex::new(Runtime::default()),
                    &voice
                ),
                Response::Deployed(Err(_))
            ));
        }
    }

    #[test]
    fn generation_does_not_build_or_wait_for_a_runtime() {
        let runtime = Mutex::new(Runtime::default());
        let voice = test_voice_manager();
        let guard = runtime.lock();
        assert!(matches!(
            dispatch(
                &Request::Generation,
                &mut ClientSession::default(),
                &runtime,
                &voice
            ),
            Response::Err(EngineError::Busy)
        ));
        drop(guard);
        assert!(matches!(
            dispatch(
                &Request::Generation,
                &mut ClientSession::default(),
                &runtime,
                &voice
            ),
            Response::Generation(0)
        ));
        assert!(runtime.lock().engine.is_none());
    }

    #[test]
    fn voice_requests_do_not_build_or_wait_for_a_runtime() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-win-server-voice-rt-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let stub_helper = dir.join(crate::voice::VOICE_HELPER_EXE);
        std::fs::write(&stub_helper, b"stub").unwrap();
        let voice = VoiceManager::with_config(
            Some(HelperSpec {
                program: stub_helper,
                args: vec![],
                mic: true,
            }),
            crate::voice::SILENT_CLIENT_TIMEOUT,
            Arc::new(|| None),
        );
        let runtime = Mutex::new(Runtime {
            deploying: true,
            ..Runtime::default()
        });
        let mut session = ClientSession::new(
            42,
            Some(false),
            Some(crate::voice::SECURITY_MANDATORY_MEDIUM_RID),
            voice.helper_exists(),
        );
        // Hold both runtime and maintenance locks to simulate an active deployment.
        let _maintenance = MAINTENANCE_LOCK.lock();
        let _guard = runtime.lock();
        assert!(matches!(
            dispatch(&Request::VoiceToggle, &mut session, &runtime, &voice),
            Response::Voice(view) if view.phase == VoicePhase::NoModel
        ));
        assert!(matches!(
            dispatch(&Request::VoicePoll { ack: 0 }, &mut session, &runtime, &voice),
            Response::Voice(view) if view.phase == VoicePhase::NoModel
        ));
        assert!(matches!(
            dispatch(&Request::VoiceCancel, &mut session, &runtime, &voice),
            Response::Voice(view) if view.phase == VoicePhase::Hidden
        ));
        assert!(runtime.try_lock().is_none(), "runtime lock is still held");
        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn voice_requests_unsupported_when_session_disallows_voice() {
        let runtime = Mutex::new(Runtime::default());
        let voice = test_voice_manager();
        let mut session = ClientSession {
            id: 1,
            voice_allowed: false,
            ..ClientSession::default()
        };
        let _guard = runtime.lock();
        for request in [
            Request::VoiceToggle,
            Request::VoiceCancel,
            Request::VoicePoll { ack: 0 },
        ] {
            assert!(matches!(
                dispatch(&request, &mut session, &runtime, &voice),
                Response::Err(EngineError::Unsupported)
            ));
        }
    }

    #[test]
    fn initial_generation_does_not_swallow_a_racing_reload() {
        let runtime = Mutex::new(Runtime {
            engine: None,
            generation: 8,
            ready: false,
            deploying: false,
            refreshing: false,
        });
        let voice = test_voice_manager();
        let mut session = ClientSession {
            id: 1,
            voice_allowed: false,
            engine: None,
            generation: Some(7),
            initial_generation: Some(7),
            ..ClientSession::default()
        };
        assert!(matches!(
            dispatch(&Request::Generation, &mut session, &runtime, &voice),
            Response::Generation(7)
        ));
        assert!(matches!(
            dispatch(&Request::Generation, &mut session, &runtime, &voice),
            Response::Generation(8)
        ));
    }

    #[test]
    fn reload_invalidates_sessions_even_when_the_runtime_is_not_ready() {
        let runtime = Mutex::new(Runtime {
            engine: Some(Arc::new(InProcEngine::default())),
            generation: 8,
            ready: true,
            deploying: false,
            refreshing: false,
        });
        let voice = test_voice_manager();
        let mut session = ClientSession {
            id: 1,
            voice_allowed: false,
            engine: Some(InProcEngine::default()),
            generation: Some(7),
            initial_generation: None,
            ..ClientSession::default()
        };
        let request = Request::ProcessKeys { keys: vec![] };
        assert!(matches!(
            dispatch(&request, &mut session, &runtime, &voice),
            Response::Err(EngineError::NotReady)
        ));
        session.generation = Some(8);
        assert!(matches!(
            dispatch(&request, &mut session, &runtime, &voice),
            Response::Key(None)
        ));
        runtime.lock().ready = false;
        assert!(matches!(
            dispatch(&request, &mut session, &runtime, &voice),
            Response::Err(EngineError::NotReady)
        ));
    }

    #[test]
    fn unknown_request_returns_unsupported_without_invalidating_session() {
        let runtime = Mutex::new(Runtime {
            engine: Some(Arc::new(InProcEngine::default())),
            generation: 8,
            ready: true,
            deploying: false,
            refreshing: false,
        });
        let voice = test_voice_manager();
        let mut session = ClientSession {
            id: 1,
            voice_allowed: false,
            engine: Some(InProcEngine::default()),
            generation: Some(8),
            initial_generation: None,
            ..ClientSession::default()
        };
        assert!(matches!(
            dispatch(&Request::Unknown, &mut session, &runtime, &voice),
            Response::Err(EngineError::Unsupported)
        ));
        // Session stays live and handles subsequent requests normally.
        assert!(matches!(
            dispatch(
                &Request::KeyLeftToApplication {
                    keysym: 0xff08,
                    mask: 0
                },
                &mut session,
                &runtime,
                &voice
            ),
            Response::Ok
        ));
        assert!(matches!(
            dispatch(&Request::Generation, &mut session, &runtime, &voice),
            Response::Generation(8)
        ));
    }
}
