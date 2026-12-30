//! Synchronous, deadline-bounded engine RPCs for the TSF calling thread.

use std::{
    io::Cursor,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        mpsc::{self, Receiver, Sender},
        Arc, Mutex, OnceLock,
    },
    time::{Duration, Instant},
};

use keytao_core::{ImeState, InputContextPolicy, KeyProcessResult};
use keytao_ime_ipc::{
    read_response, write_frame, ClientRole, EngineError, Request, RequestEnvelope, Response,
    MAX_FRAME_SIZE, KEY_LEFT_TO_APPLICATION_PROTOCOL, PROTOCOL_VERSION,
};
use windows::{
    core::{PCWSTR, PWSTR},
    Win32::{
        Foundation::{
            LocalFree, ERROR_ACCESS_DENIED, ERROR_IO_INCOMPLETE, ERROR_IO_PENDING, GENERIC_READ,
            GENERIC_WRITE, HANDLE, HLOCAL, WAIT_OBJECT_0, WAIT_TIMEOUT,
        },
        Security::{
            Authorization::{ConvertSidToStringSidW, GetSecurityInfo, SE_FILE_OBJECT},
            OWNER_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR, PSID,
        },
        Storage::FileSystem::{
            CreateFileW, ReadFile, WriteFile, FILE_FLAG_OVERLAPPED, FILE_SHARE_MODE, OPEN_EXISTING,
            SECURITY_IDENTIFICATION, SECURITY_SQOS_PRESENT,
        },
        System::{
            Pipes::GetNamedPipeServerProcessId,
            Threading::{
                CreateEventW, OpenProcess, WaitForSingleObject, PROCESS_QUERY_LIMITED_INFORMATION,
            },
            IO::{CancelIoEx, GetOverlappedResult, OVERLAPPED},
        },
    },
};

use crate::engine_backend::{EngineHandle, ImeEngineBackend};
use crate::engine_config::is_descendant;
use crate::pipe_security::{keytao_runtime_root, process_image, OwnedHandle};
use crate::state::user_data_dir;

#[path = "generation_activity.rs"]
mod generation_activity;
use generation_activity::{reaper_wait, GenerationActivity};
#[path = "generation_response.rs"]
mod generation_response;
use generation_response::{GenerationResponse, RequestError};

const REQUEST_TIMEOUT: Duration = Duration::from_millis(80);
const KEY_TIMEOUT: Duration = Duration::from_secs(2);
const BUILD_TIMEOUT: Duration = Duration::from_secs(30);
const GENERATION_POLL_INTERVAL: Duration = Duration::from_millis(250);

#[derive(Default)]
pub struct PipeEngine {
    shared: Arc<Shared>,
}

#[derive(Default)]
struct Shared {
    inner: Mutex<PipeState>,
    usable_session: Mutex<Option<Arc<()>>>,
    control: Mutex<Option<Connection>>,
    active: AtomicBool,
    reload_required: AtomicBool,
    reconnect_required: AtomicBool,
    consume_failed_key: AtomicBool,
    generation: AtomicU64,
    epoch: AtomicU64,
    activity: Mutex<GenerationActivity>,
    reaper: OnceLock<Sender<ReaperMessage>>,
    reload_wake: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
}

impl Shared {
    fn track_schema(&self, schema_id: &str) {
        let mut usable = self.usable_session.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if matches!(schema_id, "" | ".default" | keytao_core::switcher_model::SCHEMA_ID) {
            *usable = None;
        } else if usable.is_none() {
            *usable = user_data_dir().map(keytao_core::track_usable_input_session);
        }
    }

    fn clear_usable_session(&self) {
        *self.usable_session.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
    }
}

#[derive(Default)]
struct PipeState {
    connection: Option<Connection>,
    policy: Option<InputContextPolicy>,
    ascii_mode: Option<bool>,
    context_ascii_mode: Option<bool>,
}

impl PipeState {
    fn remember(&mut self, request: &Request, response: &Response) {
        let state = match response {
            Response::Key(Some(result)) => &result.state,
            Response::State(Some(state)) | Response::English(Ok(state)) => state,
            _ => return,
        };
        if let Request::SetInputPolicy { policy } = request {
            self.policy = Some(*policy);
        }
        match request {
            Request::SetContextAsciiMode { enabled } => self.context_ascii_mode = *enabled,
            Request::SetEnglishMode { .. } => self.context_ascii_mode = None,
            Request::ProcessKeys { .. } | Request::ProcessEnter
                if self.ascii_mode != Some(state.ascii_mode) =>
            {
                self.context_ascii_mode = None
            }
            _ => {}
        }
        if !state.schema_id.is_empty() {
            self.ascii_mode = Some(state.ascii_mode);
        }
    }

    fn settings(&self) -> Vec<Request> {
        let mut settings = Vec::new();
        if let Some(policy) = self.policy {
            settings.push(Request::SetInputPolicy { policy });
        }
        // Normal language/schema state is shared by the server, not a context override.
        if let Some(ascii) = self.context_ascii_mode {
            settings.push(Request::SetContextAsciiMode {
                enabled: Some(ascii),
            });
        }
        settings
    }
}

fn request_timeout(request: &Request) -> Duration {
    match request {
        Request::Generation
        | Request::VoiceToggle
        | Request::VoiceCancel
        | Request::VoicePoll { .. } => REQUEST_TIMEOUT,
        _ => KEY_TIMEOUT,
    }
}

impl PipeEngine {
    fn request(&self, request: Request) -> Option<Response> {
        self.request_with(
            request,
            |inner, deadline| self.reconnect(inner, deadline),
            |inner, request, deadline| Some(inner.connection.as_mut()?.request(request, deadline)),
        )
    }

    fn request_with(
        &self,
        request: Request,
        reconnect: impl FnOnce(&mut PipeState, Instant) -> Result<u64, String>,
        send: impl FnOnce(&mut PipeState, Request, Instant) -> Option<Result<Response, RequestError>>,
    ) -> Option<Response> {
        let started = Instant::now();
        let timeout = request_timeout(&request);
        let deadline = started + timeout;
        let key_request = matches!(
            &request,
            Request::ProcessKeys { .. } | Request::ProcessEnter
        );
        self.shared
            .consume_failed_key
            .store(false, Ordering::Release);
        if !self.shared.active.load(Ordering::Acquire)
            || self.shared.reload_required.load(Ordering::Acquire)
        {
            return None;
        }
        let epoch = self.shared.epoch.load(Ordering::Acquire);
        // A background build or another callback must never hold up the STA.
        let mut inner = self.shared.inner.try_lock().ok()?;
        if !self.shared.active.load(Ordering::Acquire)
            || self.shared.reload_required.load(Ordering::Acquire)
        {
            return None;
        }
        if self.shared.reconnect_required.load(Ordering::Acquire) {
            let generation = match reconnect(&mut inner, deadline) {
                Ok(generation) => generation,
                Err(error) => {
                    self.shared.clear_usable_session();
                    self.shared.reload_required.store(true, Ordering::Release);
                    log_disconnect(&error);
                    return None;
                }
            };
            if self.shared.generation.load(Ordering::Acquire) != generation {
                self.shared.clear_usable_session();
                inner.connection = None;
                self.shared.reload_required.store(true, Ordering::Release);
                return None;
            }
            self.shared
                .reconnect_required
                .store(false, Ordering::Release);
        }
        let result = send(&mut inner, request.clone(), deadline)?;
        if self.shared.epoch.load(Ordering::Acquire) != epoch
            || !self.shared.active.load(Ordering::Acquire)
        {
            self.shared.clear_usable_session();
            inner.connection = None;
            return None;
        }
        match result {
            Ok(Response::Err(EngineError::NotReady)) => {
                self.shared.clear_usable_session();
                inner.connection = None;
                self.shared.reload_required.store(true, Ordering::Release);
                None
            }
            Ok(response) => {
                match &response {
                    Response::Key(Some(result)) => self.shared.track_schema(&result.state.schema_id),
                    Response::State(Some(state)) | Response::English(Ok(state)) => self.shared.track_schema(&state.schema_id),
                    Response::Key(None) | Response::State(None) | Response::Err(EngineError::Failed(_)) => self.shared.clear_usable_session(),
                    _ => {}
                }
                inner.remember(&request, &response);
                Some(response)
            }
            Err(error) => {
                self.shared.clear_usable_session();
                inner.connection = None;
                let consume = key_request && error.consume_key();
                self.shared
                    .consume_failed_key
                    .store(consume, Ordering::Release);
                if consume {
                    self.shared.epoch.fetch_add(1, Ordering::AcqRel);
                    self.shared
                        .reconnect_required
                        .store(true, Ordering::Release);
                } else {
                    self.shared.reload_required.store(true, Ordering::Release);
                }
                drop(inner);
                if key_request && error.timed_out {
                    keytao_core::rt_log!(
                        keytao_core::runtime_log::Level::Info,
                        "ipc",
                        "key_request_timeout",
                        duration_ms = started.elapsed().as_millis(),
                        timeout_ms = timeout.as_millis(),
                        written = error.written
                    );
                }
                log_disconnect(&error.message);
                None
            }
        }
    }

    fn reconnect(&self, inner: &mut PipeState, deadline: Instant) -> Result<u64, String> {
        let (mut connection, control, _) = Connection::connect_until(
            self.shared
                .reaper
                .get()
                .ok_or("pipe reaper unavailable")?
                .clone(),
            deadline,
        )?;
        for setting in inner.settings() {
            match connection.request(setting, deadline)? {
                Response::State(Some(_)) | Response::English(Ok(_)) => {}
                _ => return Err("could not restore engine session settings".into()),
            }
        }
        let state = connection.request(Request::GetState, deadline)?;
        if !matches!(state, Response::State(Some(_))) {
            return Err("could not resync engine session state".into());
        }
        inner.remember(&Request::GetState, &state);
        if let Response::State(Some(state)) = &state {
            self.shared.track_schema(&state.schema_id);
        }
        let generation = connection.generation;
        *self
            .shared
            .control
            .lock()
            .unwrap_or_else(|p| p.into_inner()) = Some(control);
        inner.connection = Some(connection);
        Ok(generation)
    }
}

impl ImeEngineBackend for PipeEngine {
    fn build(&self) -> Result<EngineHandle, String> {
        self.shared.clear_usable_session();
        self.shared.active.store(false, Ordering::Release);
        let epoch = self.shared.epoch.fetch_add(1, Ordering::AcqRel) + 1;
        self.shared.reload_required.store(false, Ordering::Release);
        self.shared
            .reconnect_required
            .store(false, Ordering::Release);
        self.shared
            .consume_failed_key
            .store(false, Ordering::Release);
        if self.shared.reaper.get().is_none() {
            let reaper = start_reaper(Arc::downgrade(&self.shared))?;
            let _ = self.shared.reaper.set(reaper);
        }
        let (connection, control, handle) =
            Connection::connect(self.shared.reaper.get().unwrap().clone())?;
        *self
            .shared
            .control
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(control);
        let mut inner = self
            .shared
            .inner
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if self.shared.epoch.load(Ordering::Acquire) != epoch {
            return Err("pipe engine build was superseded".into());
        }
        self.shared
            .generation
            .store(connection.generation, Ordering::Release);
        inner.connection = Some(connection);
        inner.policy = None;
        inner.ascii_mode = None;
        inner.context_ascii_mode = None;
        self.shared.active.store(true, Ordering::Release);
        self.shared.track_schema(&handle.schema_id);
        drop(inner);
        let _ = self
            .shared
            .reaper
            .get()
            .unwrap()
            .send(ReaperMessage::Activity);
        Ok(handle)
    }

    fn reload_needed(&self) -> bool {
        let was_idle = self
            .shared
            .activity
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .record_key(Instant::now());
        if was_idle {
            if let Some(reaper) = self.shared.reaper.get() {
                let _ = reaper.send(ReaperMessage::Activity);
            }
        }
        self.shared.reload_required.load(Ordering::Acquire)
    }

    fn set_reload_wake(&self, wake: Arc<dyn Fn() + Send + Sync>) {
        *self
            .shared
            .reload_wake
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(Arc::clone(&wake));
        if self.shared.reload_required.load(Ordering::Acquire) {
            wake();
        }
    }

    fn drop_session(&self) {
        self.shared.clear_usable_session();
        self.shared.active.store(false, Ordering::Release);
        self.shared.epoch.fetch_add(1, Ordering::AcqRel);
        self.shared.reload_required.store(false, Ordering::Release);
        self.shared
            .reconnect_required
            .store(false, Ordering::Release);
        self.shared
            .consume_failed_key
            .store(false, Ordering::Release);
        *self
            .shared
            .reload_wake
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
        if let Ok(mut inner) = self.shared.inner.try_lock() {
            // Disconnect releases the server session without a second STA wait.
            inner.connection = None;
        }
        if let Ok(mut control) = self.shared.control.try_lock() {
            *control = None;
        }
    }

    fn supports_voice(&self) -> bool {
        true
    }

    fn process_key(&self, keysym: u32, mods: u32) -> Option<KeyProcessResult> {
        self.process_keys(&[(keysym, mods)])
    }

    fn process_keys(&self, keys: &[(u32, u32)]) -> Option<KeyProcessResult> {
        self.request(Request::ProcessKeys {
            keys: keys.to_vec(),
        })?
        .into_key_result()
        .ok()
        .flatten()
    }

    fn process_enter(&self) -> Option<KeyProcessResult> {
        self.request(Request::ProcessEnter)?
            .into_key_result()
            .ok()
            .flatten()
    }

    fn consume_failed_key(&self) -> bool {
        self.shared.consume_failed_key.swap(false, Ordering::AcqRel)
    }

    fn select_candidate_on_page(&self, index: usize) -> Option<ImeState> {
        self.request(Request::SelectCandidate { index })?
            .into_state()
            .ok()
            .flatten()
    }

    fn change_page(&self, backward: bool) -> Option<ImeState> {
        self.request(Request::ChangePage { backward })?
            .into_state()
            .ok()
            .flatten()
    }

    fn reset(&self) -> Option<ImeState> {
        self.request(Request::Reset)?.into_state().ok().flatten()
    }

    fn key_left_to_application(&self, keysym: u32, mask: u32) {
        let _ = self.request_with(
            Request::KeyLeftToApplication { keysym, mask },
            |inner, deadline| self.reconnect(inner, deadline),
            |inner, request, deadline| {
                let conn = inner.connection.as_mut()?;
                if conn.protocol < KEY_LEFT_TO_APPLICATION_PROTOCOL {
                    // Older v5 host does not understand KeyLeftToApplication;
                    // skip sending so the connection stays alive.
                    return Some(Ok(Response::Ok));
                }
                Some(conn.request(request, deadline))
            },
        );
    }

    fn mark_prediction_in_use(&self) {
        let _ = self.request_with(
            Request::MarkPredictionInUse,
            |inner, deadline| self.reconnect(inner, deadline),
            |inner, request, deadline| {
                let conn = inner.connection.as_mut()?;
                if conn.protocol < KEY_LEFT_TO_APPLICATION_PROTOCOL {
                    return Some(Ok(Response::Ok));
                }
                Some(conn.request(request, deadline))
            },
        );
    }

    fn forget_habit_suggestion(&self, text: &str) -> Option<ImeState> {
        self.request_with(
            Request::ForgetHabitSuggestion {
                text: text.to_owned(),
            },
            |inner, deadline| self.reconnect(inner, deadline),
            |inner, request, deadline| {
                let conn = inner.connection.as_mut()?;
                if conn.protocol < KEY_LEFT_TO_APPLICATION_PROTOCOL {
                    return Some(Ok(Response::State(None)));
                }
                Some(conn.request(request, deadline))
            },
        )?
        .into_state()
        .ok()
        .flatten()
    }

    fn state(&self) -> ImeState {
        self.request(Request::GetState)
            .and_then(|response| response.into_state().ok().flatten())
            .unwrap_or_else(ImeState::empty)
    }

    fn candidate_word_action(
        &self,
        index: usize,
    ) -> Option<keytao_core::lua_action::LuaActionRequest> {
        match self.request(Request::CandidateWordAction { index })? {
            Response::CandidateWordAction(action) => action,
            _ => None,
        }
    }

    fn set_input_policy(&self, policy: InputContextPolicy) -> Option<ImeState> {
        self.request(Request::SetInputPolicy { policy })?
            .into_state()
            .ok()
            .flatten()
    }

    fn set_context_ascii_mode(&self, enabled: Option<bool>) -> Option<ImeState> {
        self.request(Request::SetContextAsciiMode { enabled })?
            .into_state()
            .ok()
            .flatten()
    }

    fn set_english_mode(&self, enabled: bool) -> Result<ImeState, String> {
        match self.request(Request::SetEnglishMode { enabled }) {
            Some(Response::English(result)) => result,
            _ => Err("pipe engine is unavailable".into()),
        }
    }
}

struct Connection {
    pipe: Arc<OwnedHandle>,
    reaper: Sender<ReaperMessage>,
    sequence: u64,
    generation: u64,
    protocol: u32,
}

enum OpenError {
    HelloRejected(RequestError),
    Other(RequestError),
}

impl From<RequestError> for OpenError {
    fn from(error: RequestError) -> Self {
        Self::Other(error)
    }
}

impl Connection {
    fn connect(reaper: Sender<ReaperMessage>) -> Result<(Self, Self, EngineHandle), String> {
        Self::connect_until(reaper, Instant::now() + BUILD_TIMEOUT)
    }

    fn connect_until(
        reaper: Sender<ReaperMessage>,
        deadline: Instant,
    ) -> Result<(Self, Self, EngineHandle), String> {
        let mut connection = Self::open(reaper.clone(), deadline)?;
        let schema_id = match connection.request(Request::CreateSession, deadline)? {
            Response::Handle { schema_id } => schema_id,
            Response::Err(error) => return Err(format!("create engine session: {error:?}")),
            _ => return Err("invalid create-session response".into()),
        };
        connection.generation = match connection.request(Request::Generation, deadline)? {
            Response::Generation(generation) => generation,
            _ => return Err("invalid engine generation response".into()),
        };
        // Generation has a separate authenticated pipe and never owns a session.
        let control = Self::open(reaper, deadline)?;
        Ok((connection, control, EngineHandle { schema_id }))
    }

    fn open(reaper: Sender<ReaperMessage>, deadline: Instant) -> Result<Self, RequestError> {
        match Self::open_with_protocol(reaper.clone(), PROTOCOL_VERSION, deadline) {
            Ok(connection) => Ok(connection),
            Err(OpenError::HelloRejected(_)) if PROTOCOL_VERSION > 1 => {
                // Rolling update: an already-running previous-version server
                // rejects `PROTOCOL_VERSION` with `HelloErr`; reconnect with
                // `PROTOCOL_VERSION - 1` so we keep working without sending
                // newer request variants it does not understand.
                Self::open_with_protocol(reaper, PROTOCOL_VERSION - 1, deadline)
                    .map_err(|err| match err {
                        OpenError::HelloRejected(e) | OpenError::Other(e) => e,
                    })
            }
            Err(OpenError::HelloRejected(error)) | Err(OpenError::Other(error)) => Err(error),
        }
    }

    fn open_with_protocol(
        reaper: Sender<ReaperMessage>,
        protocol: u32,
        deadline: Instant,
    ) -> Result<Self, OpenError> {
        let identity = crate::pipe_security::current_identity().map_err(RequestError::from)?;
        let name = wide(&crate::engine_config::pipe_name(
            &identity.sid,
            identity.session_id,
        ));
        let pipe = unsafe {
            CreateFileW(
                PCWSTR(name.as_ptr()),
                GENERIC_READ.0 | GENERIC_WRITE.0,
                FILE_SHARE_MODE(0),
                None,
                OPEN_EXISTING,
                FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION,
                HANDLE::default(),
            )
        }
        .map_err(|error| {
            RequestError::open(format!("connect to engine pipe: {error}"), error.code().0)
        })?;
        let pipe = Arc::new(OwnedHandle(pipe));
        verify_server_image(pipe.0, &identity).inspect_err(|error| {
            keytao_core::rt_log!(
                keytao_core::runtime_log::Level::Info,
                "ipc",
                "server_identity_rejected",
                msg = &error.message
            );
        })?;
        let mut connection = Self {
            pipe,
            reaper,
            sequence: 0,
            generation: 0,
            protocol,
        };
        match connection.request(
            Request::Hello {
                protocol,
                client_build: env!("CARGO_PKG_VERSION").into(),
                role: ClientRole::Ime,
                is_appcontainer: identity.is_appcontainer,
            },
            deadline,
        )? {
            Response::HelloOk { protocol: accepted, .. } if accepted == protocol => {}
            Response::HelloErr(error) => {
                return Err(OpenError::HelloRejected(
                    format!("engine handshake: {error}").into(),
                ));
            }
            _ => return Err(RequestError::from("invalid engine handshake response").into()),
        }
        Ok(connection)
    }

    fn request(&mut self, request: Request, deadline: Instant) -> Result<Response, RequestError> {
        send_pipe_request(
            &self.pipe,
            &self.reaper,
            &mut self.sequence,
            request,
            deadline,
            None,
        )
    }
}

fn send_pipe_request(
    pipe: &Arc<OwnedHandle>,
    reaper: &Sender<ReaperMessage>,
    sequence: &mut u64,
    request: Request,
    deadline: Instant,
    stop: Option<&AtomicBool>,
) -> Result<Response, RequestError> {
    let mut written = false;
    let result = (|| {
        if stop.is_some_and(|flag| flag.load(Ordering::Acquire)) {
            return Err(RequestError::from("pipe request stopped"));
        }
        *sequence = sequence.checked_add(1).ok_or("IPC sequence exhausted")?;
        let seq = *sequence;
        let mut frame = Vec::new();
        write_frame(
            &mut frame,
            &RequestEnvelope {
                seq,
                message: request,
            },
        )
        .map_err(|error| format!("encode engine request: {error}"))?;
        while !frame.is_empty() {
            let (buffer, count) = transfer_on_pipe(pipe, reaper, frame, false, deadline, stop)?;
            if count == 0 {
                return Err("engine pipe disconnected while writing".into());
            }
            frame = buffer[count..].to_vec();
        }
        written = true;
        let header = read_exact_on_pipe(pipe, reaper, 4, deadline, stop)?;
        let length = u32::from_le_bytes(header.as_slice().try_into().unwrap()) as usize;
        if length > MAX_FRAME_SIZE {
            return Err("engine response exceeds 1 MiB".into());
        }
        let mut frame = header;
        frame.extend(read_exact_on_pipe(pipe, reaper, length, deadline, stop)?);
        read_response(&mut Cursor::new(frame), seq)
            .map_err(|error| RequestError::from(format!("decode engine response: {error}")))
    })();
    result.map_err(|mut error| {
        error.written = written;
        error
    })
}

fn read_exact_on_pipe(
    pipe: &Arc<OwnedHandle>,
    reaper: &Sender<ReaperMessage>,
    length: usize,
    deadline: Instant,
    stop: Option<&AtomicBool>,
) -> Result<Vec<u8>, RequestError> {
    let mut output = Vec::with_capacity(length);
    while output.len() < length {
        let (buffer, count) = transfer_on_pipe(
            pipe,
            reaper,
            vec![0; length - output.len()],
            true,
            deadline,
            stop,
        )?;
        if count == 0 {
            return Err("engine pipe disconnected while reading".into());
        }
        output.extend_from_slice(&buffer[..count]);
    }
    Ok(output)
}

fn transfer_on_pipe(
    pipe: &Arc<OwnedHandle>,
    reaper: &Sender<ReaperMessage>,
    buffer: Vec<u8>,
    read: bool,
    deadline: Instant,
    stop: Option<&AtomicBool>,
) -> Result<(Vec<u8>, usize), RequestError> {
    if stop.is_some_and(|flag| flag.load(Ordering::Acquire)) {
        return Err(RequestError::from("pipe I/O stopped"));
    }
    if Instant::now() >= deadline {
        return Err(RequestError::timeout());
    }
    let event = unsafe { CreateEventW(None, true, false, PCWSTR::null()) }
        .map_err(|error| format!("create pipe I/O event: {error}"))?;
    let mut pending = PendingIo {
        pipe: pipe.clone(),
        event: OwnedHandle(event),
        overlapped: Box::new(OVERLAPPED {
            hEvent: event,
            ..OVERLAPPED::default()
        }),
        buffer,
    };
    let started = unsafe {
        if read {
            ReadFile(
                pipe.0,
                Some(&mut pending.buffer),
                None,
                Some(&mut *pending.overlapped),
            )
        } else {
            WriteFile(
                pipe.0,
                Some(&pending.buffer),
                None,
                Some(&mut *pending.overlapped),
            )
        }
    };
    if let Err(error) = &started {
        if error.code() != ERROR_IO_PENDING.to_hresult() {
            return Err(format!("start pipe I/O: {error}").into());
        }
    }
    if started.is_err() {
        // Close the TOCTOU window where `stop()` ran `CancelIoEx` just before
        // `ReadFile`/`WriteFile` queued the IRP into the kernel.
        if stop.is_some_and(|flag| flag.load(Ordering::Acquire)) {
            cancel_pending_on_pipe(pipe, reaper, pending);
            return Err(RequestError::from("pipe I/O stopped"));
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        let milliseconds = remaining.as_millis().min(u32::MAX as u128) as u32;
        let wait = unsafe { WaitForSingleObject(pending.event.0, milliseconds) };
        if wait != WAIT_OBJECT_0 {
            // CancelIoEx is nonblocking. Keep every kernel-visible allocation
            // alive until a background reaper observes actual completion.
            cancel_pending_on_pipe(pipe, reaper, pending);
            return Err(if wait == WAIT_TIMEOUT {
                RequestError::timeout()
            } else {
                format!("wait for pipe I/O failed: {wait:?}").into()
            });
        }
    }
    let mut count = 0;
    if let Err(error) =
        unsafe { GetOverlappedResult(pipe.0, &*pending.overlapped, &mut count, false) }
    {
        if error.code() == ERROR_IO_INCOMPLETE.to_hresult() {
            cancel_pending_on_pipe(pipe, reaper, pending);
        }
        return Err(format!("complete pipe I/O: {error}").into());
    }
    Ok((pending.buffer, count as usize))
}

fn cancel_pending_on_pipe(
    pipe: &Arc<OwnedHandle>,
    reaper: &Sender<ReaperMessage>,
    pending: PendingIo,
) {
    unsafe {
        let _ = CancelIoEx(pipe.0, Some(&*pending.overlapped));
    }
    if let Err(error) = reaper.send(ReaperMessage::Pending(pending)) {
        // A failed reaper must leak rather than free pending I/O memory.
        std::mem::forget(error.0);
    }
}

enum ReaperMessage {
    Activity,
    Pending(PendingIo),
}

struct PendingIo {
    pipe: Arc<OwnedHandle>,
    event: OwnedHandle,
    overlapped: Box<OVERLAPPED>,
    buffer: Vec<u8>,
}

// SAFETY: The buffer and OVERLAPPED live in stable heap allocations and are
// accessed only after the kernel reports completion, including cancellation.
unsafe impl Send for PendingIo {}

impl PendingIo {
    fn completed(&self) -> bool {
        let mut count = 0;
        match unsafe { GetOverlappedResult(self.pipe.0, &*self.overlapped, &mut count, false) } {
            Ok(()) => true,
            Err(error) => error.code() != ERROR_IO_INCOMPLETE.to_hresult(),
        }
    }
}

fn start_reaper(shared: std::sync::Weak<Shared>) -> Result<Sender<ReaperMessage>, String> {
    crate::globals::pin_module().map_err(|error| format!("pin pipe worker module: {error}"))?;
    let (sender, receiver) = mpsc::channel();
    std::thread::Builder::new()
        .name("keytao-pipe-io-reaper".into())
        .stack_size(128 * 1024)
        .spawn(move || reap_pending(receiver, shared))
        .map_err(|error| format!("start pipe I/O reaper: {error}"))?;
    Ok(sender)
}

fn reap_pending(receiver: Receiver<ReaperMessage>, shared: std::sync::Weak<Shared>) {
    let mut pending = Vec::new();
    let mut disconnected = false;
    let mut check_at = Instant::now() + GENERATION_POLL_INTERVAL;
    loop {
        let now = Instant::now();
        let activity_remaining = shared.upgrade().and_then(|shared| {
            if !shared.active.load(Ordering::Acquire)
                || shared.reload_required.load(Ordering::Acquire)
            {
                return None;
            }
            let remaining = shared
                .activity
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .remaining(now);
            remaining
        });
        let message = match reaper_wait(
            activity_remaining,
            check_at.saturating_duration_since(now),
            !pending.is_empty(),
        ) {
            Some(wait) => receiver.recv_timeout(wait),
            None => receiver
                .recv()
                .map_err(|_| mpsc::RecvTimeoutError::Disconnected),
        };
        match message {
            Ok(ReaperMessage::Pending(operation)) => pending.push(operation),
            Ok(ReaperMessage::Activity) => {
                check_at = Instant::now() + GENERATION_POLL_INTERVAL;
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => disconnected = true,
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }
        pending.retain(|operation| !operation.completed());
        if Instant::now() >= check_at {
            check_at = Instant::now() + GENERATION_POLL_INTERVAL;
            if let Some(shared) = shared.upgrade() {
                let active = shared
                    .activity
                    .lock()
                    .unwrap_or_else(|poisoned| poisoned.into_inner())
                    .remaining(Instant::now())
                    .is_some();
                if active {
                    poll_generation(&shared);
                }
            }
        }
        if disconnected {
            if pending.is_empty() {
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
    }
}

fn poll_generation(shared: &Shared) {
    poll_generation_with(shared, Connection::open);
}

fn poll_generation_with(
    shared: &Shared,
    open: impl FnOnce(Sender<ReaperMessage>, Instant) -> Result<Connection, RequestError>,
) {
    if !shared.active.load(Ordering::Acquire)
        || shared.reload_required.load(Ordering::Acquire)
        || shared.reconnect_required.load(Ordering::Acquire)
    {
        return;
    }
    let deadline = Instant::now() + REQUEST_TIMEOUT;
    let Ok(mut control) = shared.control.try_lock() else {
        return;
    };
    if !shared.active.load(Ordering::Acquire)
        || shared.reload_required.load(Ordering::Acquire)
        || shared.reconnect_required.load(Ordering::Acquire)
    {
        return;
    }
    let epoch = shared.epoch.load(Ordering::Acquire);
    let response = (|| {
        if control.is_none() {
            // A timed-out control stream cannot be reused, but its key session is still valid.
            let reaper = shared
                .reaper
                .get()
                .ok_or("pipe reaper unavailable")?
                .clone();
            *control = Some(open(reaper, deadline)?);
        }
        control
            .as_mut()
            .unwrap()
            .request(Request::Generation, deadline)
    })();
    if shared.epoch.load(Ordering::Acquire) != epoch {
        *control = None;
        return;
    }
    if !matches!(
        response,
        Ok(Response::Generation(_) | Response::Err(EngineError::Busy))
    ) {
        *control = None;
    }
    drop(control);
    apply_generation_response(shared, epoch, response);
}

fn apply_generation_response(
    shared: &Shared,
    epoch: u64,
    response: Result<Response, RequestError>,
) {
    // Serialize the decision with key timeouts, which must recover without a State reload.
    let mut inner = shared.inner.lock().unwrap_or_else(|p| p.into_inner());
    if !shared.active.load(Ordering::Acquire)
        || shared.epoch.load(Ordering::Acquire) != epoch
        || shared.reconnect_required.load(Ordering::Acquire)
    {
        return;
    }
    let generation_response = match &response {
        Ok(Response::Generation(generation)) => GenerationResponse::Generation(*generation),
        Ok(Response::Err(EngineError::Busy)) => GenerationResponse::Busy,
        Err(error) => error.generation_response(),
        _ => GenerationResponse::Disconnected,
    };
    if !generation_response.requires_reload(shared.generation.load(Ordering::Acquire)) {
        return;
    }
    shared.clear_usable_session();
    shared.reload_required.store(true, Ordering::Release);
    match response {
        Ok(Response::Generation(_)) => {}
        Ok(_) => {
            inner.connection = None;
            log_disconnect("invalid engine generation response");
        }
        Err(error) => {
            inner.connection = None;
            log_disconnect(&error.message);
        }
    }
    let wake = shared
        .reload_wake
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clone();
    drop(inner);
    if let Some(wake) = wake {
        wake();
    }
}

fn should_fallback_to_pipe_owner(error_code: i32) -> bool {
    error_code == ERROR_ACCESS_DENIED.to_hresult().0
}

fn verify_server_image(
    pipe: HANDLE,
    identity: &crate::pipe_security::Identity,
) -> Result<(), RequestError> {
    let mut process_id = 0;
    if let Err(error) = unsafe { GetNamedPipeServerProcessId(pipe, &mut process_id) } {
        if should_fallback_to_pipe_owner(error.code().0) {
            return verify_pipe_owner(pipe, identity);
        }
        return Err(RequestError::verification(
            format!("read engine server process ID: {error}"),
            error.code().0,
        ));
    }
    let process = match unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, process_id) }
    {
        Ok(process) => OwnedHandle(process),
        Err(error) if should_fallback_to_pipe_owner(error.code().0) => {
            return verify_pipe_owner(pipe, identity);
        }
        Err(error) => {
            return Err(RequestError::verification(
                format!("open engine server process: {error}"),
                error.code().0,
            ));
        }
    };
    let image = match process_image(process.0) {
        Ok(image) => image,
        Err(error) if should_fallback_to_pipe_owner(error.code().0) => {
            return verify_pipe_owner(pipe, identity);
        }
        Err(error) => {
            return Err(RequestError::verification(
                format!("read engine server image path: {error}"),
                error.code().0,
            ));
        }
    };
    let root = keytao_runtime_root().map_err(RequestError::verification_unavailable)?;
    let image = image
        .canonicalize()
        .map_err(|error| {
            RequestError::verification_unavailable(format!(
                "resolve engine server image path: {error}"
            ))
        })?;
    if !is_descendant(&image, &root) {
        return Err("engine server image is outside the KeyTao runtime root".into());
    }
    log_server_verification("exe_path");
    Ok(())
}

fn verify_pipe_owner(
    pipe: HANDLE,
    identity: &crate::pipe_security::Identity,
) -> Result<(), RequestError> {
    let mut owner = PSID::default();
    let mut descriptor = PSECURITY_DESCRIPTOR::default();
    unsafe {
        GetSecurityInfo(
            pipe,
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION,
            Some(&mut owner),
            None,
            None,
            None,
            Some(&mut descriptor),
        )
    }
    .ok()
    .map_err(|error| {
        RequestError::verification(format!("read engine pipe owner: {error}"), error.code().0)
    })?;
    let owner_sid = (|| {
        if owner.0.is_null() {
            return Err("engine pipe has no owner SID".into());
        }
        let mut sid_text = PWSTR::null();
        unsafe { ConvertSidToStringSidW(owner, &mut sid_text) }
            .map_err(|error| {
                RequestError::verification(
                    format!("encode engine pipe owner SID: {error}"),
                    error.code().0,
                )
            })?;
        let sid = unsafe { sid_text.to_string() };
        unsafe { LocalFree(HLOCAL(sid_text.0.cast())) };
        sid.map_err(|error| {
            RequestError::verification_unavailable(format!("decode engine pipe owner SID: {error}"))
        })
    })();
    unsafe { LocalFree(HLOCAL(descriptor.0)) };
    let owner = owner_sid?;
    if owner != identity.sid {
        return Err(format!("engine pipe owner {owner} does not match the client user").into());
    }
    log_server_verification(if identity.is_appcontainer {
        "pipe_owner_sid"
    } else {
        "pipe_owner_sid_access_denied"
    });
    Ok(())
}

fn log_server_verification(check: &str) {
    keytao_core::rt_log!(
        keytao_core::runtime_log::Level::Info,
        "ipc",
        "server_identity_verified",
        check = check
    );
}

fn wide(value: &str) -> Vec<u16> {
    value.encode_utf16().chain(Some(0)).collect()
}

fn log_disconnect(error: &str) {
    keytao_core::rt_log!(
        keytao_core::runtime_log::Level::Info,
        "ipc",
        "pipe_disconnected",
        msg = error
    );
}

/// Process-wide lazy reaper shared across all `VoicePipeClient` instances so at
/// most one extra reaper thread exists per program, never one per connection.
static VOICE_PIPE_REAPER: Mutex<Option<Sender<ReaperMessage>>> = Mutex::new(None);

fn ensure_voice_reaper() -> Result<Sender<ReaperMessage>, ()> {
    let mut slot = VOICE_PIPE_REAPER.lock().unwrap_or_else(|p| p.into_inner());
    if let Some(reaper) = slot.as_ref() {
        return Ok(reaper.clone());
    }
    let reaper = start_reaper(std::sync::Weak::new()).map_err(|_| ())?;
    *slot = Some(reaper.clone());
    Ok(reaper)
}

/// Dedicated lazy pipe backend used by the voice worker thread via
/// `ManagedVoiceTransport`, so voice polls never contend with the key pipe
/// mutex, never block the STA, register their handle for `CancelIoEx` before
/// `Hello`, and share a single process-wide I/O reaper thread.
pub(crate) struct VoicePipeClient {
    identity: Option<crate::pipe_security::Identity>,
    reaper: Option<Sender<ReaperMessage>>,
    sequence: u64,
}

impl VoicePipeClient {
    pub(crate) fn new_transport() -> crate::voice_runtime::ManagedVoiceTransport<Self> {
        crate::voice_runtime::ManagedVoiceTransport::new(Self {
            identity: None,
            reaper: None,
            sequence: 0,
        })
    }

    fn reaper(&mut self) -> Result<Sender<ReaperMessage>, ()> {
        if let Some(reaper) = &self.reaper {
            return Ok(reaper.clone());
        }
        let reaper = ensure_voice_reaper()?;
        self.reaper = Some(reaper.clone());
        Ok(reaper)
    }
}

impl crate::voice_runtime::VoicePipeBackend for VoicePipeClient {
    type Pipe = Arc<OwnedHandle>;

    fn open_pipe(&mut self) -> Result<Self::Pipe, crate::voice_state::VoiceRpcResult> {
        let _ = self
            .reaper()
            .map_err(|()| crate::voice_state::VoiceRpcResult::TransientError)?;
        let identity = crate::pipe_security::current_identity()
            .map_err(|_| crate::voice_state::VoiceRpcResult::TransientError)?;
        let name = wide(&crate::engine_config::pipe_name(
            &identity.sid,
            identity.session_id,
        ));
        let pipe = unsafe {
            CreateFileW(
                PCWSTR(name.as_ptr()),
                GENERIC_READ.0 | GENERIC_WRITE.0,
                FILE_SHARE_MODE(0),
                None,
                OPEN_EXISTING,
                FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION,
                HANDLE::default(),
            )
        }
        .map_err(|_| crate::voice_state::VoiceRpcResult::TransientError)?;
        self.identity = Some(identity);
        self.sequence = 0;
        Ok(Arc::new(OwnedHandle(pipe)))
    }

    fn verify_server(&mut self, pipe: &Self::Pipe) -> Result<(), crate::voice_state::VoiceRpcResult> {
        let Some(identity) = self.identity.as_ref() else {
            return Err(crate::voice_state::VoiceRpcResult::TransientError);
        };
        verify_server_image(pipe.0, identity)
            .inspect_err(|error| {
                keytao_core::rt_log!(
                    keytao_core::runtime_log::Level::Info,
                    "ipc",
                    "server_identity_rejected",
                    msg = &error.message
                );
            })
            .map_err(|_| crate::voice_state::VoiceRpcResult::TransientError)
    }

    fn send_hello(
        &mut self,
        pipe: &Self::Pipe,
        stop: &AtomicBool,
        deadline: Instant,
    ) -> Result<(), crate::voice_state::VoiceRpcResult> {
        let Some(identity) = self.identity.as_ref() else {
            return Err(crate::voice_state::VoiceRpcResult::TransientError);
        };
        let is_appcontainer = identity.is_appcontainer;
        let reaper = self
            .reaper()
            .map_err(|()| crate::voice_state::VoiceRpcResult::TransientError)?;
        match send_pipe_request(
            pipe,
            &reaper,
            &mut self.sequence,
            Request::Hello {
                protocol: PROTOCOL_VERSION,
                client_build: env!("CARGO_PKG_VERSION").into(),
                role: ClientRole::Ime,
                is_appcontainer,
            },
            deadline,
            Some(stop),
        ) {
            Ok(Response::HelloOk {
                protocol: accepted, ..
            }) if accepted == PROTOCOL_VERSION => Ok(()),
            Ok(Response::HelloErr(_)) => Err(crate::voice_state::VoiceRpcResult::Unsupported),
            _ => Err(crate::voice_state::VoiceRpcResult::TransientError),
        }
    }

    fn send_request(
        &mut self,
        pipe: &Self::Pipe,
        request: Request,
        stop: &AtomicBool,
        deadline: Instant,
    ) -> Result<crate::voice_state::VoiceRpcResult, crate::voice_runtime::PipeRequestError> {
        let reaper = self
            .reaper()
            .map_err(|()| crate::voice_runtime::PipeRequestError::ClosePipe)?;
        match send_pipe_request(
            pipe,
            &reaper,
            &mut self.sequence,
            request,
            deadline,
            Some(stop),
        ) {
            Ok(Response::Voice(view)) => Ok(crate::voice_state::VoiceRpcResult::View(view)),
            Ok(Response::Err(EngineError::Unsupported)) => {
                Err(crate::voice_runtime::PipeRequestError::Unsupported)
            }
            Ok(Response::Err(EngineError::Busy | EngineError::NotReady)) => {
                Err(crate::voice_runtime::PipeRequestError::Retryable)
            }
            Err(err) if !err.written && err.timed_out => {
                // Nothing was written to the pipe; stream framing is still intact.
                Err(crate::voice_runtime::PipeRequestError::Retryable)
            }
            Ok(_) | Err(_) => Err(crate::voice_runtime::PipeRequestError::ClosePipe),
        }
    }

    fn send_cancel_best_effort(&mut self, pipe: &Self::Pipe, stop: &AtomicBool) {
        if let Ok(reaper) = self.reaper() {
            let deadline = Instant::now() + Duration::from_millis(500);
            let _ = send_pipe_request(
                pipe,
                &reaper,
                &mut self.sequence,
                Request::VoiceCancel,
                deadline,
                Some(stop),
            );
        }
    }

    fn cancel_io(pipe: &Self::Pipe) {
        unsafe {
            let _ = CancelIoEx(pipe.0, None);
        }
    }

    fn close_pipe(&mut self, _pipe: Self::Pipe) {
        self.identity = None;
        self.sequence = 0;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key() -> Request {
        Request::ProcessKeys {
            keys: vec![(b'0' as u32, 0)],
        }
    }

    fn engine() -> PipeEngine {
        let engine = PipeEngine::default();
        engine.shared.active.store(true, Ordering::Release);
        engine
    }

    fn written_timeout(engine: &PipeEngine) {
        assert!(engine
            .request_with(
                key(),
                |_, _| panic!("connected key must not reconnect"),
                |_, _, _| Some(Err(RequestError {
                    written: true,
                    ..RequestError::timeout()
                })),
            )
            .is_none());
        assert!(engine.shared.consume_failed_key.load(Ordering::Acquire));
        assert!(engine.shared.reconnect_required.load(Ordering::Acquire));
        assert!(!engine.reload_needed());
    }

    #[test]
    fn session_requests_allow_slow_lua_but_generation_stays_short() {
        for request in [
            key(),
            Request::ProcessEnter,
            Request::Reset,
            Request::GetState,
            Request::SetInputPolicy {
                policy: InputContextPolicy::default(),
            },
            Request::SetContextAsciiMode { enabled: None },
            Request::SelectCandidate { index: 0 },
            Request::ChangePage { backward: false },
        ] {
            assert_eq!(request_timeout(&request), Duration::from_secs(2));
        }
        assert_eq!(
            request_timeout(&Request::Generation),
            Duration::from_millis(80)
        );
    }

    #[test]
    fn only_written_timeouts_consume_failed_keys() {
        for (written, timed_out, expected) in [
            (true, true, true),
            (false, true, false),
            (true, false, false),
            (false, false, false),
        ] {
            let engine = engine();
            let error = RequestError {
                written,
                timed_out,
                message: "pipe failure".into(),
            };
            assert!(engine
                .request_with(key(), |_, _| unreachable!(), |_, _, _| Some(Err(error)))
                .is_none());
            assert_eq!(engine.consume_failed_key(), expected);
            assert_eq!(
                engine.shared.reconnect_required.load(Ordering::Acquire),
                expected
            );
        }
    }

    #[test]
    fn next_key_reconnects_then_processes_without_entering_reload() {
        let engine = engine();
        written_timeout(&engine);
        let reconnected = std::cell::Cell::new(false);
        let response = engine.request_with(key(), |_, _| {
            reconnected.set(true);
            Ok(0)
        }, |_, request, _| {
            assert!(reconnected.get(), "recover before sending the next key");
            assert!(matches!(request, Request::ProcessKeys { keys } if keys == vec![(b'0' as u32, 0)]));
            Some(Ok(Response::Key(Some(KeyProcessResult { accepted: true, state: ImeState::empty() }))))
        });
        assert!(
            response
                .unwrap()
                .into_key_result()
                .unwrap()
                .unwrap()
                .accepted
        );
        assert!(!engine.consume_failed_key());
        assert!(!engine.shared.reconnect_required.load(Ordering::Acquire));
        assert!(!engine.reload_needed());
    }

    #[test]
    fn reconnect_failure_before_next_key_write_passes_through_and_requires_rebuild() {
        for first_request in [key(), Request::SetContextAsciiMode { enabled: None }] {
            let engine = engine();
            written_timeout(&engine);
            assert!(engine
                .request_with(
                    first_request,
                    |_, deadline| {
                        assert!(deadline <= Instant::now() + KEY_TIMEOUT);
                        Err("connect failed".into())
                    },
                    |_, _, _| panic!("must not write after connect failure")
                )
                .is_none());
            assert!(!engine.consume_failed_key());
            assert!(engine.reload_needed());
            for request in [Request::GetState, Request::ProcessEnter, key()] {
                assert!(engine
                    .request_with(
                        request,
                        |_, _| panic!("must not reconnect again before background rebuild"),
                        |_, _, _| panic!("must not write before background rebuild")
                    )
                    .is_none());
            }
        }
    }

    #[test]
    fn reconnect_generation_change_requires_reload_before_next_key_write() {
        let engine = engine();
        engine.shared.generation.store(7, Ordering::Release);
        written_timeout(&engine);
        assert!(engine
            .request_with(
                key(),
                |_, _| Ok(8),
                |_, _, _| panic!("must not write a key after generation changed")
            )
            .is_none());
        assert!(engine.reload_needed());
        assert_eq!(engine.shared.generation.load(Ordering::Acquire), 7);
        assert!(!engine.consume_failed_key());
    }

    #[test]
    fn failed_key_consumption_is_taken_once_without_another_request() {
        let engine = engine();
        written_timeout(&engine);
        assert!(engine.consume_failed_key());
        assert!(
            !engine.consume_failed_key(),
            "a later key skipped before sending a request must pass through"
        );
    }

    #[test]
    fn recovery_uses_mode_after_key_toggle_instead_of_old_setter() {
        let mut inner = PipeState::default();
        let mut state = ImeState::empty();
        state.schema_id = "xmjd6".into();
        state.ascii_mode = true;
        inner.remember(
            &Request::SetEnglishMode { enabled: true },
            &Response::English(Ok(state.clone())),
        );
        state.ascii_mode = false;
        inner.remember(
            &key(),
            &Response::Key(Some(KeyProcessResult {
                state,
                accepted: true,
            })),
        );
        assert!(
            inner.settings().is_empty(),
            "use the server's current global mode"
        );
        inner.remember(
            &Request::SetContextAsciiMode {
                enabled: Some(false),
            },
            &Response::State(Some(ImeState {
                schema_id: "xmjd6".into(),
                prediction: false,
                cloud_start: None,
                ..ImeState::empty()
            })),
        );
        assert!(matches!(
            inner.settings().as_slice(),
            [Request::SetContextAsciiMode {
                enabled: Some(false)
            }]
        ));
        inner.remember(
            &key(),
            &Response::Key(Some(KeyProcessResult {
                state: ImeState {
                    schema_id: "xmjd6".into(),
                    ascii_mode: true,
                    prediction: false,
                    cloud_start: None,
                    ..ImeState::empty()
                },
                accepted: true,
            })),
        );
        assert!(
            inner.settings().is_empty(),
            "a key toggle clears the context override"
        );
        inner.remember(
            &Request::SetInputPolicy {
                policy: InputContextPolicy::sensitive(),
            },
            &Response::State(Some(ImeState::empty())),
        );
        assert!(
            matches!(inner.settings().first(), Some(Request::SetInputPolicy { policy }) if !policy.composing)
        );
    }

    #[test]
    fn old_generation_timeout_cannot_turn_key_recovery_into_reload() {
        let engine = engine();
        let epoch = engine.shared.epoch.load(Ordering::Acquire);
        written_timeout(&engine);
        apply_generation_response(&engine.shared, epoch, Err(RequestError::timeout()));
        assert!(!engine.reload_needed());
        assert!(engine.shared.reconnect_required.load(Ordering::Acquire));
        assert!(engine.consume_failed_key());
        assert!(engine
            .request_with(key(), |_, _| Ok(0), |_, _, _| Some(Ok(Response::Key(None))))
            .is_some());
        apply_generation_response(&engine.shared, epoch, Err(RequestError::timeout()));
        assert!(
            !engine.reload_needed(),
            "old poll must stay stale after reconnect"
        );
    }

    #[test]
    fn reset_reconnect_failure_does_not_reuse_previous_key_consumption() {
        let engine = engine();
        written_timeout(&engine);
        assert!(engine
            .request_with(
                Request::Reset,
                |_, _| Err("connect failed".into()),
                |_, _, _| panic!("must not write after connect failure")
            )
            .is_none());
        assert!(!engine.consume_failed_key());
        assert!(engine.reload_needed());
    }

    #[test]
    fn generation_timeout_and_busy_do_not_reload_current_session() {
        let engine = engine();
        apply_generation_response(&engine.shared, 0, Err(RequestError::timeout()));
        assert!(!engine.reload_needed());
        apply_generation_response(&engine.shared, 0, Ok(Response::Err(EngineError::Busy)));
        assert!(!engine.reload_needed());
    }

    #[test]
    fn control_reopen_after_timeout_preserves_or_invalidates_the_session_by_failure() {
        use windows::Win32::Foundation::{
            ERROR_BROKEN_PIPE, ERROR_NOT_ENOUGH_MEMORY, ERROR_PIPE_BUSY, ERROR_SEM_TIMEOUT,
            ERROR_TIMEOUT,
        };

        for (error, requires_reload) in [
            (
                RequestError::open("pipe busy".into(), ERROR_PIPE_BUSY.to_hresult().0),
                false,
            ),
            (
                RequestError::open("open timeout".into(), ERROR_SEM_TIMEOUT.to_hresult().0),
                false,
            ),
            (
                RequestError::open("open timeout".into(), ERROR_TIMEOUT.to_hresult().0),
                false,
            ),
            (RequestError::timeout(), false),
            (
                RequestError::verification(
                    "server query unavailable".into(),
                    ERROR_NOT_ENOUGH_MEMORY.to_hresult().0,
                ),
                false,
            ),
            (
                RequestError::open("pipe disconnected".into(), ERROR_BROKEN_PIPE.to_hresult().0),
                true,
            ),
            (
                RequestError::from("engine server image is outside the KeyTao runtime root"),
                true,
            ),
            (
                RequestError::from("engine pipe owner does not match the client user"),
                true,
            ),
        ] {
            let engine = engine();
            let (reaper, _receiver) = mpsc::channel();
            engine.shared.reaper.set(reaper).unwrap();
            *engine.shared.usable_session.lock().unwrap() = Some(Arc::new(()));
            apply_generation_response(&engine.shared, 0, Err(RequestError::timeout()));
            assert!(!engine.reload_needed());

            let opened = std::cell::Cell::new(false);
            poll_generation_with(&engine.shared, |_, _| {
                opened.set(true);
                Err(error)
            });
            assert!(opened.get());
            assert!(engine.shared.control.lock().unwrap().is_none());
            assert_eq!(engine.reload_needed(), requires_reload);
            assert_eq!(
                engine.shared.usable_session.lock().unwrap().is_some(),
                !requires_reload
            );
        }
    }

    #[test]
    fn generation_mismatch_reloads_current_session() {
        let engine = engine();
        apply_generation_response(&engine.shared, 0, Ok(Response::Generation(1)));
        assert!(engine.reload_needed());
    }

    #[test]
    fn access_denied_falls_back_to_pipe_owner_verification_only() {
        assert!(should_fallback_to_pipe_owner(
            ERROR_ACCESS_DENIED.to_hresult().0
        ));
        assert!(!should_fallback_to_pipe_owner(
            windows::Win32::Foundation::ERROR_NOT_ENOUGH_MEMORY
                .to_hresult()
                .0
        ));
        assert!(!should_fallback_to_pipe_owner(
            windows::Win32::Foundation::ERROR_BROKEN_PIPE
                .to_hresult()
                .0
        ));
        assert!(!should_fallback_to_pipe_owner(0));
    }

    #[test]
    fn generation_disconnect_is_applied_after_current_key_releases_connection() {
        let engine = engine();
        let inner = engine.shared.inner.lock().unwrap();
        let shared = engine.shared.clone();
        let ready = Arc::new(std::sync::Barrier::new(2));
        let worker_ready = ready.clone();
        let (done, completed) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            worker_ready.wait();
            apply_generation_response(&shared, 0, Err("engine pipe disconnected".into()));
            done.send(()).unwrap();
        });
        ready.wait();
        assert_eq!(
            completed.recv_timeout(Duration::from_millis(100)),
            Err(std::sync::mpsc::RecvTimeoutError::Timeout)
        );
        drop(inner);
        worker.join().unwrap();
        assert!(engine.reload_needed());
    }

    #[test]
    fn unknown_and_unsupported_responses_do_not_disconnect_reload_or_swallow_keys() {
        for response in [
            Response::Unknown,
            Response::Err(EngineError::Unsupported),
        ] {
            let engine = engine();
            *engine.shared.usable_session.lock().unwrap() = Some(Arc::new(()));
            let received = engine.request_with(
                Request::KeyLeftToApplication {
                    keysym: 0xff08,
                    mask: 0,
                },
                |_, _| panic!("must not reconnect on unknown/unsupported response"),
                |_, _, _| Some(Ok(response.clone())),
            );
            assert!(received.is_some());
            assert!(!engine.reload_needed());
            assert!(!engine.shared.reconnect_required.load(Ordering::Acquire));
            assert!(!engine.consume_failed_key());
            assert!(engine.shared.usable_session.lock().unwrap().is_some());

            // A subsequent key request still runs on the same live session.
            let next = engine.request_with(
                key(),
                |_, _| panic!("must not reconnect after unknown/unsupported response"),
                |_, _, _| {
                    Some(Ok(Response::Key(Some(KeyProcessResult {
                        state: ImeState::empty(),
                        accepted: true,
                    }))))
                },
            );
            assert!(matches!(next, Some(Response::Key(Some(_)))));
            assert!(!engine.reload_needed());
            assert!(!engine.consume_failed_key());
        }
    }
}
