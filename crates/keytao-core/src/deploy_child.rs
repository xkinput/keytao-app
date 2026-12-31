//! JSON-lines protocol for deployment in a short-lived desktop process.

pub use crate::isolated_deploy::{PackageDeployTarget, PACKAGE_TARGETS_ENV};
pub use crate::{CandidatePreview, PreviewRequest};
use crate::{DeployProgress, DeployStep, RuntimeDirs};
use serde::{Deserialize, Serialize};
use std::{
    ffi::OsString,
    io::{self, BufRead, BufReader, Read, Write},
    path::Path,
    process::{Child, Command, ExitStatus, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

pub const DEPLOY_SUBCOMMAND: &str = "--deploy";
pub const RELOAD_SUBCOMMAND: &str = "--reload";
pub const PREVIEW_SUBCOMMAND: &str = "--preview-candidates";
pub const REDEPLOY_REQUEST_FILE: &str = ".keytao-redeploy";
pub use crate::lua_action::{
    ACTION_REQUEST_FILE, PENDING_APP_ACTION_FILE, LuaActionRequest, claim_lua_action,
    claim_pending_app_action,
};
const PACKAGE_DEPLOY_ARG: &str = "--packages";
const PROGRESS_VERSION_ENV: &str = "KEYTAO_DEPLOY_PROGRESS_VERSION";
const STRUCTURED_PROGRESS_VERSION: &str = "2";
const PREVIEW_SNAPSHOT_PROGRESS_ENV: &str = "KEYTAO_PREVIEW_SNAPSHOT_PROGRESS";
const PREVIEW_SNAPSHOT_READY: &str = "candidate preview snapshot ready";
const MAX_LINE_BYTES: u64 = 64 * 1024;
#[cfg(target_os = "linux")]
const LOCK_FD_ENV: &str = "KEYTAO_LIBRIME_UPGRADE_LOCK_FD";

/// Keep the parent's deployment lock alive in the child; hold `lock` until spawn.
#[cfg(target_os = "linux")]
pub fn inherit_linux_deploy_lock(command: &mut Command, lock: &std::fs::File) {
    use std::os::{fd::AsRawFd, unix::process::CommandExt};

    let lock_fd = lock.as_raw_fd();
    close_linux_wayland_socket(command, Some(lock_fd));
    command.env(LOCK_FD_ENV, lock_fd.to_string());
    unsafe {
        command.pre_exec(move || {
            let flags = libc::fcntl(lock_fd, libc::F_GETFD);
            if flags == -1 || libc::fcntl(lock_fd, libc::F_SETFD, flags & !libc::FD_CLOEXEC) == -1 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
}

/// The deployment child must not keep KWin's private socket alive.
#[cfg(target_os = "linux")]
pub fn close_linux_wayland_socket(command: &mut Command, reserved_fd: Option<i32>) {
    use std::os::unix::process::CommandExt;

    command.env_remove("WAYLAND_SOCKET");
    let fd = std::env::var("WAYLAND_SOCKET")
        .ok()
        .and_then(|value| value.parse::<i32>().ok());
    if let Some(fd) = fd.filter(|fd| *fd > 2 && Some(*fd) != reserved_fd) {
        unsafe {
            command.pre_exec(move || {
                libc::close(fd);
                Ok(())
            });
        }
    }
}

/// Adopt the inherited open file so deployment stays locked if the parent exits.
#[cfg(target_os = "linux")]
pub fn inherited_linux_deploy_lock() -> Result<std::fs::File, String> {
    use std::os::fd::FromRawFd;

    let lock_fd = std::env::var(LOCK_FD_ENV)
        .ok()
        .and_then(|value| value.parse::<i32>().ok())
        .filter(|fd| *fd > 2)
        .ok_or("librime deploy child requires an inherited deployment lock")?;
    if unsafe { libc::fcntl(lock_fd, libc::F_GETFD) } == -1 {
        return Err("librime deploy child received an invalid deployment lock".into());
    }
    Ok(unsafe { std::fs::File::from_raw_fd(lock_fd) })
}

#[derive(Deserialize, Serialize)]
#[serde(untagged, deny_unknown_fields)]
enum Message {
    Progress {
        progress: DeployProgress,
    },
    LegacyProgress {
        progress: String,
    },
    Preview {
        preview: CandidatePreview,
    },
    Final {
        ok: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
}

fn write_message(output: &mut impl Write, message: &Message) -> Result<(), String> {
    serde_json::to_writer(&mut *output, message)
        .map_err(|error| format!("cannot write deployment protocol: {error}"))?;
    output
        .write_all(b"\n")
        .and_then(|()| output.flush())
        .map_err(|error| format!("cannot flush deployment protocol: {error}"))
}

/// Atomically claim a Lua- or script-created `.keytao-redeploy` trigger file
/// from either the active runtime directory (`rime_api.get_user_data_dir()`) or
/// `control_root`. Rejects symlinks and returns `false` while disabled,
/// migrating, or already deploying. The guards run only once a trigger exists,
/// so an idle check is only the trigger lookup.
pub fn claim_redeploy_request(control_root: &Path) -> bool {
    let mut candidates = Vec::with_capacity(2);
    if let Some(dir) = RuntimeDirs::active_package_key(control_root)
        .and_then(|key| RuntimeDirs::isolated_user_data_dir(control_root, &key))
    {
        candidates.push(dir.join(REDEPLOY_REQUEST_FILE));
    }
    let root_request = control_root.join(REDEPLOY_REQUEST_FILE);
    if !candidates.contains(&root_request) {
        candidates.push(root_request);
    }
    candidates.retain(|path| {
        std::fs::symlink_metadata(path)
            .is_ok_and(|metadata| metadata.is_file() && !metadata.file_type().is_symlink())
    });
    if candidates.is_empty() {
        // Idle claims are the periodic refresher of a cached deployment, so
        // re-check only while the cache still says deploying.
        if crate::deployment_state::cached_deployment_in_progress(control_root) {
            crate::deployment_in_progress(control_root);
        }
        return false;
    }
    if !crate::engine_choice::is_enabled(control_root)
        || crate::deployment_in_progress(control_root)
        || RuntimeDirs::needs_migration(control_root)
    {
        return false;
    }
    candidates
        .iter()
        .filter(|path| std::fs::remove_file(path).is_ok())
        .count()
        > 0
}


/// Handle `--deploy`, `--reload`, or `--deploy --packages`; pass the code to [`exit_deploy_child`].
/// No engine session or caller-supplied data paths are accepted.
pub fn run_deploy_child_main_with_prepare(
    prepare: impl FnOnce(&Path) -> Result<(), String>,
) -> i32 {
    let mut args: Vec<_> = std::env::args_os().skip(1).collect();
    if args.len() == 1 && args[0] == RELOAD_SUBCOMMAND {
        args[0] = OsString::from(DEPLOY_SUBCOMMAND);
    }
    let package_plan =
        args.len() == 2 && args[0] == DEPLOY_SUBCOMMAND && args[1] == PACKAGE_DEPLOY_ARG;
    if package_plan {
        args.pop();
    }
    child_main_with_progress(
        args.into_iter(),
        &mut io::stdout().lock(),
        DEPLOY_SUBCOMMAND,
        |emit| {
            let user_dir = crate::default_user_data_dir()
                .ok_or("cannot determine the librime user data directory")?;
            #[cfg(target_os = "linux")]
            let _lock = if std::env::var_os(LOCK_FD_ENV).is_some() {
                inherited_linux_deploy_lock()?
            } else if !package_plan {
                crate::linux_deploy_lock(&user_dir, Duration::from_secs(600))?
                    .ok_or("another deployment is in progress")?
            } else {
                return Err("librime deploy child requires an inherited deployment lock".into());
            };
            prepare(&user_dir)?;
            if RuntimeDirs::needs_migration(&user_dir) {
                return Err("scheme directory migration is required before deployment".into());
            }
            let targets = if package_plan {
                let plan = std::env::var(PACKAGE_TARGETS_ENV)
                    .map_err(|error| format!("read package deployment plan: {error}"))?;
                serde_json::from_str(&plan)
                    .map_err(|error| format!("invalid package deployment plan: {error}"))?
            } else {
                let package_key = RuntimeDirs::active_package_key(&user_dir)
                    .ok_or("cannot determine active package for deployment")?;
                vec![PackageDeployTarget {
                    package_name: package_key.clone(),
                    package_key,
                    materialize_error: None,
                    staged_inputs: None,
                }]
            };
            crate::isolated_deploy::deploy_packages(
                &user_dir,
                Path::new(&crate::default_shared_data_dir()),
                None,
                &targets,
                emit,
            )?;
            if !package_plan {
                crate::ReloadStamp::write(&user_dir)?;
            }
            Ok(())
        },
    )
}

fn compile_progress(user_dir: Option<&Path>) -> DeployProgress {
    let key = user_dir.and_then(RuntimeDirs::active_package_key);
    let key = key.as_deref().unwrap_or("librime");
    DeployProgress::flat(key, key, DeployStep::Compile, "Deploying librime...")
}

/// Inspect deployed data in an isolated user directory, never running deployment.
pub fn run_preview_child_main() -> i32 {
    preview_child_main(
        std::env::args_os().skip(1),
        &mut io::stdin().lock(),
        &mut io::stdout().lock(),
        |request, snapshot_ready| {
            let user_dir = crate::default_user_data_dir()
                .ok_or("cannot determine the librime user data directory")?;
            let snapshot_ready = (std::env::var(PREVIEW_SNAPSHOT_PROGRESS_ENV).as_deref()
                == Ok("1"))
                .then_some(snapshot_ready);
            crate::rime::preview_deployed_candidates(&user_dir, request, snapshot_ready)
        },
    )
}

fn preview_child_main(
    args: impl Iterator<Item = OsString>,
    input: &mut impl Read,
    output: &mut impl Write,
    action: impl FnOnce(
        &PreviewRequest,
        &mut dyn FnMut() -> Result<(), String>,
    ) -> Result<CandidatePreview, String>,
) -> i32 {
    let valid_args = args.eq([OsString::from(PREVIEW_SUBCOMMAND)]);
    let result = (|| {
        if !valid_args {
            return Err(format!(
                "usage: {PREVIEW_SUBCOMMAND} (no additional arguments)"
            ));
        }
        let mut request = Vec::new();
        input
            .take(MAX_LINE_BYTES + 1)
            .read_to_end(&mut request)
            .map_err(|e| format!("read candidate preview request: {e}"))?;
        if request.len() as u64 > MAX_LINE_BYTES {
            return Err("candidate preview request is too long".into());
        }
        let request: PreviewRequest = serde_json::from_slice(&request)
            .map_err(|e| format!("invalid candidate preview request: {e}"))?;
        request.validate()?;
        let preview = action(&request, &mut || {
            write_message(
                output,
                &Message::LegacyProgress {
                    progress: PREVIEW_SNAPSHOT_READY.into(),
                },
            )
        })?;
        write_message(output, &Message::Preview { preview })
    })();
    let code = if !valid_args {
        2
    } else if result.is_ok() {
        0
    } else {
        1
    };
    match write_message(
        output,
        &Message::Final {
            ok: result.is_ok(),
            error: result.err(),
        },
    ) {
        Ok(()) => code,
        Err(_) => 1,
    }
}

/// Handle exactly one trusted subcommand without running the private deployment.
pub fn run_deploy_child_main_with_action(
    subcommand: &str,
    action: impl FnOnce() -> Result<(), String>,
) -> i32 {
    child_main_with_progress(
        std::env::args_os().skip(1),
        &mut io::stdout().lock(),
        subcommand,
        |emit| {
            let user_dir = crate::default_user_data_dir();
            emit(compile_progress(user_dir.as_deref()));
            action()
        },
    )
}

/// Flush deployment output and terminate without running librime's static destructors.
pub fn exit_deploy_child(code: i32) -> ! {
    let code = if io::stdout().flush().is_ok() {
        code
    } else {
        1
    };
    let _ = io::stderr().flush();
    #[cfg(unix)]
    unsafe {
        extern "C" {
            fn _exit(code: i32) -> !;
        }
        // A failed deploy can leave Deployer's maintenance thread joinable.
        _exit(code)
    }
    #[cfg(windows)]
    unsafe {
        #[link(name = "kernel32")]
        extern "system" {
            fn GetCurrentProcess() -> *mut std::ffi::c_void;
            fn TerminateProcess(process: *mut std::ffi::c_void, code: u32) -> i32;
        }
        // ExitProcess still runs DLL detach handlers and their C++ destructors.
        TerminateProcess(GetCurrentProcess(), code as u32);
        std::process::abort();
    }
}

#[cfg(test)]
fn child_main(
    args: impl Iterator<Item = OsString>,
    output: &mut impl Write,
    subcommand: &str,
    action: impl FnOnce() -> Result<(), String>,
) -> i32 {
    child_main_with_progress(args, output, subcommand, |emit| {
        emit(compile_progress(None));
        action()
    })
}

fn child_main_with_progress(
    args: impl Iterator<Item = OsString>,
    output: &mut impl Write,
    subcommand: &str,
    action: impl FnOnce(&mut dyn FnMut(DeployProgress)) -> Result<(), String>,
) -> i32 {
    let valid_args = args.eq([OsString::from(subcommand)]);
    let result = if valid_args {
        // Unversioned parents only understand string progress lines.
        let structured_progress =
            std::env::var(PROGRESS_VERSION_ENV).as_deref() == Ok(STRUCTURED_PROGRESS_VERSION);
        let mut protocol_result = Ok(());
        let result = action(&mut |progress| {
            if protocol_result.is_ok() {
                let message = if structured_progress {
                    Message::Progress { progress }
                } else {
                    Message::LegacyProgress {
                        progress: progress.message(),
                    }
                };
                protocol_result = write_message(output, &message);
            }
        });
        protocol_result.and(result)
    } else {
        Err(format!("usage: {subcommand} (no additional arguments)"))
    };
    let exit_code = if !valid_args {
        2
    } else if result.is_ok() {
        0
    } else {
        1
    };
    if let Err(error) = &result {
        eprintln!("{error}");
    }
    let message = Message::Final {
        ok: result.is_ok(),
        error: result.err(),
    };
    if let Err(error) = write_message(output, &message) {
        eprintln!("{error}");
        return 1;
    }
    exit_code
}

#[derive(Default)]
struct Protocol {
    final_result: Option<Result<(), String>>,
    expect_preview: bool,
    preview: Option<CandidatePreview>,
}

impl Protocol {
    fn line(&mut self, line: &[u8]) -> Result<Option<DeployProgress>, String> {
        if self.final_result.is_some() {
            return Err("deploy child emitted output after its final result".into());
        }
        match serde_json::from_slice(line)
            .map_err(|error| format!("invalid deployment protocol line: {error}"))?
        {
            Message::Progress { progress } => return Ok(Some(progress)),
            // App and installed IME can temporarily run different versions.
            Message::LegacyProgress { progress } => {
                return Ok(Some(DeployProgress::flat(
                    "librime",
                    "librime",
                    DeployStep::Compile,
                    progress,
                )));
            }
            Message::Preview { preview } => {
                if !self.expect_preview
                    || self.preview.is_some()
                    || preview.page_size == 0
                    || preview.candidates.len() > usize::from(preview.page_size)
                {
                    return Err("invalid candidate preview result".into());
                }
                self.preview = Some(preview);
            }
            Message::Final {
                ok: true,
                error: None,
            } => self.final_result = Some(Ok(())),
            Message::Final {
                ok: false,
                error: Some(error),
            } => {
                self.final_result = Some(Err(error));
            }
            Message::Final { .. } => return Err("invalid deployment final result".into()),
        }
        Ok(None)
    }

    fn finish(&self, status: ExitStatus) -> Result<(), String> {
        match &self.final_result {
            Some(Err(error)) => Err(error.clone()),
            _ if !status.success() => Err(format!("deploy child exited unsuccessfully ({status})")),
            Some(Ok(())) if self.expect_preview && self.preview.is_none() => {
                Err("preview child did not emit candidates".into())
            }
            Some(Ok(())) => Ok(()),
            None => Err("deploy child did not emit a final result".into()),
        }
    }
}

pub fn run_preview_child(
    exe: &Path,
    request: &PreviewRequest,
    timeout: Duration,
) -> Result<CandidatePreview, String> {
    run_preview_child_command(&mut Command::new(exe), request, timeout)
}

/// Like deployment, the caller must verify the executable before constructing this command.
pub fn run_preview_child_command(
    command: &mut Command,
    request: &PreviewRequest,
    timeout: Duration,
) -> Result<CandidatePreview, String> {
    run_preview_child_command_with_snapshot_lock(command, request, timeout, || Ok(()), false)
}

pub fn run_preview_child_command_with_snapshot_lock<G>(
    command: &mut Command,
    request: &PreviewRequest,
    timeout: Duration,
    lock_snapshot: impl FnOnce() -> Result<G, String>,
    snapshot_progress: bool,
) -> Result<CandidatePreview, String> {
    request.validate()?;
    let input = serde_json::to_vec(request).map_err(|e| e.to_string())?;
    // The parent owns cleanup even when the bounded child is forcibly terminated.
    let workspace = crate::preview::PreviewDirectory::create()?;
    let mut child = command
        .arg(PREVIEW_SUBCOMMAND)
        .env(
            PREVIEW_SNAPSHOT_PROGRESS_ENV,
            if snapshot_progress { "1" } else { "0" },
        )
        .env(
            crate::preview::PREVIEW_DIRECTORY_ENV,
            workspace
                .path()
                .file_name()
                .ok_or("invalid preview workspace name")?,
        )
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .map_err(|e| format!("cannot spawn preview child: {e}"))?;
    // The child cannot read live inputs until it receives the request.
    let mut snapshot_guard;
    let mut guard = ChildGuard { child: &mut child, kill_on_drop: true };
    snapshot_guard = Some(lock_snapshot()?);
    guard
        .child
        .stdin
        .take()
        .ok_or("preview child stdin is not piped")?
        .write_all(&input)
        .map_err(|e| format!("write preview request: {e}"))?;
    let mut protocol = Protocol {
        expect_preview: true,
        ..Protocol::default()
    };
    wait_for_child_protocol_inner(
        guard.child,
        timeout,
        &mut |progress| {
            if snapshot_progress && progress.message() == PREVIEW_SNAPSHOT_READY {
                drop(snapshot_guard.take());
            }
        },
        &mut protocol,
        false,
    )?;
    guard.kill_on_drop = false;
    protocol
        .preview
        .ok_or("preview child did not emit candidates".into())
}

/// Execute a trusted binary directly with `--deploy`, killing and reaping it on failure.
pub fn run_deploy_child(exe: &Path, timeout: Duration) -> Result<(), String> {
    run_deploy_child_with_progress(exe, timeout, |_| {})
}

/// Like [`run_deploy_child`], forwarding progress on the calling thread.
/// The callback must return promptly so the timeout can be enforced.
pub fn run_deploy_child_with_progress(
    exe: &Path,
    timeout: Duration,
    progress: impl FnMut(&DeployProgress),
) -> Result<(), String> {
    run_deploy_child_command_with_progress(&mut Command::new(exe), timeout, progress)
}

/// Run a command configured with platform environment and inherited handles.
pub fn run_deploy_child_command_with_progress(
    command: &mut Command,
    timeout: Duration,
    progress: impl FnMut(&DeployProgress),
) -> Result<(), String> {
    run_deploy_child_command_with_subcommand(command, DEPLOY_SUBCOMMAND, timeout, progress)
}

pub fn run_deploy_child_command_with_subcommand(
    command: &mut Command,
    subcommand: &str,
    timeout: Duration,
    mut progress: impl FnMut(&DeployProgress),
) -> Result<(), String> {
    let package_plan = subcommand == DEPLOY_SUBCOMMAND
        && command
            .get_envs()
            .any(|(name, value)| name == PACKAGE_TARGETS_ENV && value.is_some());
    command.arg(subcommand);
    if package_plan {
        // A pre-isolation helper rejects the extra argument before touching the active build.
        command.arg(PACKAGE_DEPLOY_ARG);
    }
    let mut child = command
        .env(PROGRESS_VERSION_ENV, STRUCTURED_PROGRESS_VERSION)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .map_err(|error| format!("cannot spawn deploy child: {error}"))?;
    wait_for_child(&mut child, timeout, &mut progress)
}

/// Wait for a spawned deploy child using the JSON-lines protocol.
/// Returns `Ok(true)` if the child finished cleanly, `Ok(false)` if `timeout` elapsed
/// (leaving the child running without killing it), or `Err` on protocol/exit failure.
pub fn wait_for_deploy_child_detachable(
    child: &mut Child,
    timeout: Duration,
) -> Result<bool, String> {
    wait_for_child_protocol_inner(child, timeout, &mut |_| {}, &mut Protocol::default(), true)
}

struct ChildGuard<'a> {
    child: &'a mut Child,
    kill_on_drop: bool,
}

impl Drop for ChildGuard<'_> {
    fn drop(&mut self) {
        if self.kill_on_drop {
            // Also reap the child if a progress callback unwinds.
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

fn wait_for_child(
    child: &mut Child,
    timeout: Duration,
    progress: &mut impl FnMut(&DeployProgress),
) -> Result<(), String> {
    wait_for_child_protocol_inner(child, timeout, progress, &mut Protocol::default(), false)?;
    Ok(())
}

fn wait_for_child_protocol_inner(
    child: &mut Child,
    timeout: Duration,
    progress: &mut impl FnMut(&DeployProgress),
    protocol: &mut Protocol,
    detach_on_timeout: bool,
) -> Result<bool, String> {
    let mut guard = ChildGuard {
        child,
        kill_on_drop: true,
    };
    let started = Instant::now();
    let stdout = guard
        .child
        .stdout
        .take()
        .ok_or("deploy child stdout is not piped")?;
    // Bound both queued output and individual lines, including unterminated garbage.
    let (sender, receiver) = mpsc::sync_channel(1);
    // shortcut: descendants retaining stdout retain this reader; add process-tree cleanup in launchers.
    thread::Builder::new()
        .name("deploy-child-stdout".into())
        .spawn(move || {
            let mut reader = BufReader::new(stdout);
            loop {
                let mut line = Vec::new();
                let result = match reader
                    .by_ref()
                    .take(MAX_LINE_BYTES + 1)
                    .read_until(b'\n', &mut line)
                {
                    Ok(0) => return,
                    Ok(count) if count as u64 <= MAX_LINE_BYTES => Ok(line),
                    Ok(_) => Err("deploy child protocol line is too long".into()),
                    Err(error) => Err(format!("cannot read deploy child stdout: {error}")),
                };
                let failed = result.is_err();
                if sender.send(result).is_err() || failed {
                    return;
                }
            }
        })
        .map_err(|error| format!("cannot read deploy child output: {error}"))?;
    let mut stdout_closed = false;
    loop {
        let remaining = timeout.saturating_sub(started.elapsed());
        if remaining.is_zero() {
            if detach_on_timeout {
                guard.kill_on_drop = false;
                return Ok(false);
            }
            return Err("deploy child timed out".into());
        }
        if stdout_closed {
            if let Some(status) = guard
                .child
                .try_wait()
                .map_err(|error| format!("cannot wait for deploy child: {error}"))?
            {
                guard.kill_on_drop = false;
                protocol.finish(status)?;
                return Ok(true);
            }
            thread::sleep(remaining.min(Duration::from_millis(10)));
        } else {
            match receiver.recv_timeout(remaining) {
                Ok(line) => {
                    if let Some(message) = protocol.line(&line?)? {
                        progress(&message);
                    }
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    if detach_on_timeout {
                        guard.kill_on_drop = false;
                        return Ok(false);
                    }
                    return Err("deploy child timed out".into());
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => stdout_closed = true,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn protocol_golden_cases() {
        for (output, code, expected) in [
            (
                "{\"progress\":\"Compiling...\"}\n{\"ok\":true}\n",
                0,
                Ok(()),
            ),
            (
                "{\"ok\":false,\"error\":\"compile failed\"}\n",
                0,
                Err("compile failed"),
            ),
            (
                "{\"ok\":false,\"error\":\"compile failed\"}\n",
                1,
                Err("compile failed"),
            ),
            (
                "{\"progress\":\"Compiling...\"}\n",
                0,
                Err("deploy child did not emit a final result"),
            ),
            ("", 0, Err("deploy child did not emit a final result")),
            (
                "{\"ok\":true}\n",
                1,
                Err(if cfg!(unix) {
                    "deploy child exited unsuccessfully (exit status: 1)"
                } else {
                    "deploy child exited unsuccessfully (exit code: 1)"
                }),
            ),
        ] {
            let mut protocol = Protocol::default();
            let mut progress = Vec::new();
            for line in output.lines() {
                if let Some(message) = protocol.line(line.as_bytes()).unwrap() {
                    progress.push(message);
                }
            }
            #[cfg(unix)]
            let status = {
                use std::os::unix::process::ExitStatusExt;
                ExitStatus::from_raw(code << 8)
            };
            #[cfg(windows)]
            let status = {
                use std::os::windows::process::ExitStatusExt;
                ExitStatus::from_raw(code)
            };
            assert_eq!(
                protocol.finish(status),
                expected.map_err(str::to_owned),
                "{output:?}"
            );
            assert_eq!(
                progress,
                if output.starts_with("{\"progress\"") {
                    vec![DeployProgress::flat(
                        "librime",
                        "librime",
                        DeployStep::Compile,
                        "Compiling...",
                    )]
                } else {
                    vec![]
                }
            );
        }
    }

    #[test]
    fn protocol_rejects_garbage_and_nonfinal_results() {
        for output in [
            "garbage\n{\"ok\":true}",
            "\n{\"ok\":true}",
            "{\"unrelated\":true}",
            "{\"progress\":3}",
            "{\"ok\":\"true\"}",
            "{\"ok\":false}",
            "{\"ok\":true,\"error\":\"failed\"}",
            "{\"ok\":true,\"extra\":1}",
            "{\"ok\":true,\"progress\":\"ambiguous\"}",
            "{\"ok\":true}\ngarbage",
            "{\"ok\":true}\n{\"progress\":\"late\"}",
            "{\"ok\":true}\n{\"ok\":true}",
            "{\"ok\":false,\"error\":\"failed\"}\n{\"ok\":true}",
        ] {
            let mut protocol = Protocol::default();
            assert!(
                output
                    .lines()
                    .any(|line| protocol.line(line.as_bytes()).is_err()),
                "{output:?}"
            );
        }
        assert!(Protocol::default().line(b"\xff").is_err());
    }

    #[test]
    fn preview_child_validates_requests_and_protocol() {
        for input in [
            b"{\"page_size\":0}".as_slice(),
            b"{\"path\":\"/tmp/data\"}",
            b"{} {}",
        ] {
            let mut output = Vec::new();
            let code = preview_child_main(
                [OsString::from(PREVIEW_SUBCOMMAND)].into_iter(),
                &mut &input[..],
                &mut output,
                |_, _| panic!("invalid request must not initialize librime"),
            );
            assert_eq!(code, 1);
            assert!(String::from_utf8(output).unwrap().contains("\"ok\":false"));
        }
        let mut protocol = Protocol {
            expect_preview: true,
            ..Protocol::default()
        };
        protocol.line(b"{\"preview\":{\"candidates\":[{\"text\":\"real\",\"comment\":\"actual\"}],\"page_size\":1}}").unwrap();
        assert!(protocol
            .line(b"{\"preview\":{\"candidates\":[],\"page_size\":1}}")
            .is_err());
        assert!(Protocol::default()
            .line(b"{\"preview\":{\"candidates\":[],\"page_size\":1}}")
            .is_err());
    }

    #[test]
    fn real_librime_preview_child_preserves_user_config() {
        const FIXTURE: &str = "KEYTAO_PREVIEW_FIXTURE";
        const MODE: &str = "KEYTAO_PREVIEW_FIXTURE_MODE";
        const RESULT: &str = "KEYTAO_PREVIEW_RESULT=";
        if let Some(directory) = std::env::var_os(FIXTURE) {
            let directory = std::path::PathBuf::from(directory);
            let mode = std::env::var(MODE).unwrap();
            if mode == "deploy" {
                crate::deploy(
                    directory.to_string_lossy().into_owned(),
                    directory.to_string_lossy().into_owned(),
                )
                .unwrap();
                exit_deploy_child(0);
            }
            let before = std::fs::read(directory.join("user.yaml")).unwrap();
            #[cfg(target_os = "macos")]
            if mode == "changed-model" {
                let model = directory.join(crate::WANXIANG_GRAMMAR_FILE);
                let result = crate::rime::preview_deployed_candidates(
                    &directory,
                    &PreviewRequest::default(),
                    Some(&mut || std::fs::write(&model, b"new model").map_err(|e| e.to_string())),
                );
                assert_eq!(result, Err("Compiled preview data changed during candidate preview".into()));
                assert_eq!(std::fs::read(directory.join("user.yaml")).unwrap(), before);
                std::fs::remove_file(model).unwrap();
                exit_deploy_child(0);
            }
            let preview = if mode == "live" {
                crate::rime::setup_only(
                    directory.to_string_lossy().into_owned(),
                    directory.to_string_lossy().into_owned(),
                )
                .unwrap();
                crate::rime::preview_session(
                    "keytao_preview",
                    &PreviewRequest { page_size: Some(3) },
                    false,
                )
                .unwrap()
            } else {
                let mut output = Vec::new();
                let input = if mode == "scheme" {
                    "{}"
                } else {
                    "{\"page_size\":3}"
                };
                assert_eq!(
                    preview_child_main(
                        [OsString::from(PREVIEW_SUBCOMMAND)].into_iter(),
                        &mut input.as_bytes(),
                        &mut output,
                        |request, _| {
                            crate::rime::preview_deployed_candidates(&directory, request, None)
                        },
                    ),
                    0,
                    "{}",
                    String::from_utf8_lossy(&output)
                );
                output
                    .split(|byte| *byte == b'\n')
                    .find_map(|line| match serde_json::from_slice::<Message>(line).ok()? {
                        Message::Preview { preview } => Some(preview),
                        _ => None,
                    })
                    .unwrap()
            };
            assert_eq!(std::fs::read(directory.join("user.yaml")).unwrap(), before);
            println!("{RESULT}{}", serde_json::to_string(&preview).unwrap());
            exit_deploy_child(0);
        }
        let directory =
            std::env::temp_dir().join(format!("keytao-preview-fixture-{}", std::process::id()));
        std::fs::create_dir_all(&directory).unwrap();
        std::fs::write(directory.join("default.yaml"), "config_version: '1'\nschema_list:\n  - schema: keytao_decoy\n  - schema: keytao_preview\n").unwrap();
        std::fs::write(
            directory.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: keytao_decoy\n    - schema: keytao_preview\n",
        )
        .unwrap();
        let schema = "schema:\n  schema_id: keytao_preview\n  name: Preview Fixture\n  version: '1'\nmenu:\n  page_size: 2\nengine:\n  processors: [speller, selector, express_editor]\n  segmentors: [abc_segmentor, fallback_segmentor]\n  translators: [table_translator]\nspeller:\n  alphabet: fabcd\ntranslator:\n  dictionary: keytao_preview\n  enable_completion: true\n  enable_sentence: false\n  enable_user_dict: false\n";
        for name in ["keytao_preview", "keytao_decoy"] {
            std::fs::write(
                directory.join(format!("{name}.schema.yaml")),
                schema.replace("schema_id: keytao_preview", &format!("schema_id: {name}")),
            )
            .unwrap();
        }
        std::fs::write(directory.join("keytao_preview.dict.yaml"), "---\nname: keytao_preview\nversion: '1'\nsort: by_weight\nuse_preset_vocabulary: false\n...\n甲\tfa\t100\n乙\tfb\t90\n丙\tfc\t80\n丁\tfd\t70\n").unwrap();
        let child = |mode: &str| {
            Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "deploy_child::tests::real_librime_preview_child_preserves_user_config",
                    "--nocapture",
                ])
                .env(FIXTURE, &directory)
                .env(MODE, mode)
                .output()
                .unwrap()
        };
        let deployed = child("deploy");
        assert!(
            deployed.status.success(),
            "{}",
            String::from_utf8_lossy(&deployed.stderr)
        );
        let user =
            b"var:\n  previously_selected_schema: keytao_preview\n  preview_fixture: keep-me\n";
        std::fs::write(directory.join("user.yaml"), user).unwrap();
        let originals: Vec<_> = std::fs::read_dir(directory.join("build"))
            .unwrap()
            .map(|entry| {
                let path = entry.unwrap().path();
                let bytes = std::fs::read(&path).unwrap();
                (path, bytes)
            })
            .collect();
        for mode in ["scheme", "override", "live"] {
            let output = child(mode);
            assert!(
                output.status.success(),
                "{mode}: {}\n{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            let stdout = String::from_utf8(output.stdout).unwrap();
            let preview: CandidatePreview = serde_json::from_str(
                stdout
                    .lines()
                    .find_map(|line| line.strip_prefix(RESULT))
                    .unwrap(),
            )
            .unwrap();
            let count = if mode == "scheme" { 2 } else { 3 };
            assert_eq!(usize::from(preview.page_size), count);
            assert_eq!(preview.candidates.len(), count);
            assert_eq!(
                preview
                    .candidates
                    .iter()
                    .map(|candidate| candidate.text.as_str())
                    .collect::<Vec<_>>(),
                ["甲", "乙", "丙"][..count]
            );
            assert_eq!(
                preview
                    .candidates
                    .iter()
                    .map(|candidate| candidate.comment.as_str())
                    .collect::<Vec<_>>(),
                ["~a", "~b", "~c"][..count]
            );
            assert_eq!(std::fs::read(directory.join("user.yaml")).unwrap(), user);
            for (path, bytes) in &originals {
                assert_eq!(std::fs::read(path).unwrap(), *bytes, "{}", path.display());
            }
        }
        #[cfg(target_os = "macos")]
        {
            let changed = child("changed-model");
            assert!(
                changed.status.success(),
                "{}\n{}",
                String::from_utf8_lossy(&changed.stdout),
                String::from_utf8_lossy(&changed.stderr)
            );
        }
        std::fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn isolated_deploy_child_compiles_each_package_then_skips_the_unchanged_build() {
        use std::{collections::BTreeMap, fs, path::PathBuf};

        const FIXTURE: &str = "KEYTAO_ISOLATED_DEPLOY_FIXTURE";
        const SCHEMA: &str = "keytao_isolated_fixture";
        if let Some(root) = std::env::var_os(FIXTURE).map(PathBuf::from) {
            let shared = root.join("bundled");
            let dirs = crate::RuntimeDirs::resolve(&root, &shared).unwrap();
            assert_eq!(dirs.active_package_key.as_deref(), Some("local-fixture"));
            assert_eq!(dirs.user_data_dir, root.join("runtime/local-fixture"));
            assert_eq!(
                dirs.staging_dir,
                crate::RuntimeDirs::build_dir(&dirs.user_data_dir).unwrap()
            );
            assert_eq!(
                dirs.shared_data_dir,
                root.join("scheme-packages/local/local-fixture/files")
            );
            assert_eq!(dirs.prebuilt_data_dir, dirs.shared_data_dir.join("build"));
            let targets = [
                PackageDeployTarget {
                    package_key: "local-other".into(),
                    package_name: "Other".into(),
                    materialize_error: None,
                    staged_inputs: None,
                },
                PackageDeployTarget {
                    package_key: "local-fixture".into(),
                    package_name: "Active".into(),
                    materialize_error: None,
                    staged_inputs: None,
                },
            ];
            let code = child_main_with_progress(
                [OsString::from(DEPLOY_SUBCOMMAND)].into_iter(),
                &mut io::stdout().lock(),
                DEPLOY_SUBCOMMAND,
                |emit| {
                    crate::isolated_deploy::deploy_packages(&root, &shared, None, &targets, emit)?;
                    assert!(crate::schema_install_state(&root).deployed);
                    Ok(())
                },
            );
            exit_deploy_child(code);
        }

        fn tree(root: &Path) -> BTreeMap<PathBuf, Option<Vec<u8>>> {
            let mut entries = BTreeMap::new();
            let mut pending = vec![root.to_path_buf()];
            while let Some(dir) = pending.pop() {
                for entry in fs::read_dir(dir).unwrap() {
                    let entry = entry.unwrap();
                    let path = entry.path();
                    let relative = path.strip_prefix(root).unwrap().to_path_buf();
                    if entry.file_type().unwrap().is_dir() {
                        entries.insert(relative, None);
                        pending.push(path);
                    } else {
                        entries.insert(relative, Some(fs::read(path).unwrap()));
                    }
                }
            }
            entries
        }

        #[cfg(target_os = "macos")]
        fn md5(entries: &BTreeMap<PathBuf, Option<Vec<u8>>>) -> Vec<u8> {
            let mut child = Command::new("md5")
                .arg("-q")
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap();
            child
                .stdin
                .take()
                .unwrap()
                .write_all(&serde_json::to_vec(entries).unwrap())
                .unwrap();
            let result = child.wait_with_output().unwrap();
            assert!(result.status.success());
            result.stdout
        }

        let root =
            std::env::temp_dir().join(format!("keytao-isolated-deploy-{}", std::process::id()));
        let package = root.join("scheme-packages/local/local-fixture/files");
        let runtime = root.join("runtime/local-fixture");
        let other = root.join("runtime/local-other");
        let other_package = root.join("scheme-packages/local/local-other/files");
        let bundled = root.join("bundled");
        for dir in [
            package.join("build"),
            runtime.clone(),
            other.clone(),
            other_package.clone(),
            bundled.clone(),
        ] {
            fs::create_dir_all(dir).unwrap();
        }
        fs::write(
            root.join("scheme-packages/active-manifest.json"),
            r#"{"active_package":"local-fixture"}"#,
        )
        .unwrap();
        fs::write(
            bundled.join("default.yaml"),
            "config_version: '1'\nschema_list: []\n",
        )
        .unwrap();
        fs::write(
            package.join("default.yaml"),
            "config_version: '1'\nschema_list: []\n",
        )
        .unwrap();
        fs::write(
            package.join(format!("{SCHEMA}.schema.yaml")),
            format!(
                "schema: {{schema_id: {SCHEMA}, name: Isolation Fixture, version: '1'}}\n\
                 menu: {{page_size: 2}}\n\
                 engine:\n  processors: [speller, selector, express_editor]\n  segmentors: [abc_segmentor]\n  translators: [table_translator]\n\
                 translator: {{dictionary: {SCHEMA}, enable_user_dict: false}}\n"
            ),
        )
        .unwrap();
        fs::write(
            package.join(format!("{SCHEMA}.dict.yaml")),
            format!("---\nname: {SCHEMA}\nversion: '1'\nuse_preset_vocabulary: false\n...\n甲\ta\t100\n"),
        )
        .unwrap();
        fs::write(
            runtime.join("default.custom.yaml"),
            format!("patch:\n  schema_list: [{{schema: {SCHEMA}}}]\n"),
        )
        .unwrap();
        fs::write(
            runtime.join(format!("{SCHEMA}.custom.yaml")),
            "patch: {menu/page_size: 7}\n",
        )
        .unwrap();
        for name in [
            "default.yaml".into(),
            format!("{SCHEMA}.schema.yaml"),
            format!("{SCHEMA}.dict.yaml"),
        ] {
            fs::copy(package.join(&name), other_package.join(&name)).unwrap();
        }
        fs::copy(
            other_package.join("default.yaml"),
            bundled.join("default.yaml"),
        )
        .unwrap();
        fs::copy(
            runtime.join("default.custom.yaml"),
            other.join("default.custom.yaml"),
        )
        .unwrap();
        fs::write(
            other.join(format!("{SCHEMA}.custom.yaml")),
            "patch: {menu/page_size: 3}\n",
        )
        .unwrap();

        let run = || {
            let output = Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "deploy_child::tests::isolated_deploy_child_compiles_each_package_then_skips_the_unchanged_build",
                    "--nocapture",
                ])
                .env(FIXTURE, &root)
                .env(PROGRESS_VERSION_ENV, STRUCTURED_PROGRESS_VERSION)
                .env("KEYTAO_RIME_SHARED_DATA_DIR", &bundled)
                .output()
                .unwrap();
            let messages = std::str::from_utf8(&output.stdout)
                .unwrap()
                .lines()
                .filter_map(|line| serde_json::from_str::<Message>(line).ok())
                .collect::<Vec<_>>();
            (output, messages)
        };
        let (output, messages) = run();
        assert!(
            output.status.success(),
            "{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(matches!(
            messages.last(),
            Some(Message::Final {
                ok: true,
                error: None
            })
        ));
        let steps = |messages: &[Message]| {
            messages
                .iter()
                .filter_map(|message| match message {
                    Message::Progress { progress } => {
                        Some((progress.index, progress.total, progress.step))
                    }
                    _ => None,
                })
                .collect::<Vec<_>>()
        };
        use DeployStep::*;
        assert_eq!(
            steps(&messages),
            [1, 2]
                .into_iter()
                .flat_map(|index| {
                    [Materialize, Compile, Validate, Prune, Done]
                        .into_iter()
                        .map(move |step| (index, 2, step))
                })
                .collect::<Vec<_>>()
        );
        let build = RuntimeDirs::build_dir(&runtime).unwrap();
        let other_build = RuntimeDirs::build_dir(&other).unwrap();
        for (build, size) in [(&build, 7), (&other_build, 3)] {
            let compiled: serde_yaml::Value = serde_yaml::from_slice(
                &fs::read(build.join(format!("{SCHEMA}.schema.yaml"))).unwrap(),
            )
            .unwrap();
            assert_eq!(compiled["menu"]["page_size"].as_u64(), Some(size));
            assert!(build.join(format!("{SCHEMA}.table.bin")).is_file());
        }
        assert!(!root.join("build").exists());
        let originals = [tree(&build), tree(&other_build)];
        let (output, messages) = run();
        assert!(output.status.success(), "{output:?}");
        assert_eq!(
            steps(&messages),
            [
                (1, 2, Materialize),
                (1, 2, Skip),
                (2, 2, Materialize),
                (2, 2, Skip)
            ]
        );

        fs::write(
            runtime.join("default.custom.yaml"),
            "patch: {schema_list: [{schema: missing}]}\n",
        )
        .unwrap();
        let (output, messages) = run();
        assert!(!output.status.success(), "{output:?}");
        assert!(messages.iter().any(|message| matches!(message, Message::Progress { progress } if progress.index == 1 && progress.step == Failed && progress.error.is_some())));
        assert!(steps(&messages).ends_with(&[(1, 2, Failed), (2, 2, Materialize), (2, 2, Skip)]));
        assert_eq!(
            RuntimeDirs::active_package_key(&root).as_deref(),
            Some("local-fixture")
        );
        assert!(!crate::schema_install_state(&root).deployed);
        for (original, build) in originals.iter().zip([&build, &other_build]) {
            let after = tree(build);
            #[cfg(target_os = "macos")]
            assert_eq!(md5(original), md5(&after));
            assert_eq!(*original, after);
        }
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn child_rejects_path_and_extra_arguments_without_deploying() {
        for args in [
            vec![],
            vec!["--other"],
            vec!["--deploy", "/tmp/data"],
            vec!["--deploy", "--deploy"],
        ] {
            let mut output = Vec::new();
            assert_eq!(
                child_main(
                    args.into_iter().map(OsString::from),
                    &mut output,
                    DEPLOY_SUBCOMMAND,
                    || panic!("invalid arguments must not deploy"),
                ),
                2
            );
            assert_eq!(
                String::from_utf8(output).unwrap(),
                "{\"ok\":false,\"error\":\"usage: --deploy (no additional arguments)\"}\n"
            );
        }
    }

    #[test]
    fn child_acknowledges_failure_before_reporting_success() {
        for result in [Ok(()), Err("public publication failed".to_owned())] {
            let mut output = Vec::new();
            let code = child_main(
                [OsString::from(DEPLOY_SUBCOMMAND)].into_iter(),
                &mut output,
                DEPLOY_SUBCOMMAND,
                || result.clone(),
            );
            let mut protocol = Protocol::default();
            let mut progress = Vec::new();
            for line in output
                .split(|byte| *byte == b'\n')
                .filter(|line| !line.is_empty())
            {
                progress.extend(protocol.line(line).unwrap());
            }
            assert_eq!(progress.len(), 1);
            assert_eq!(progress[0].step, DeployStep::Compile);
            assert_eq!((progress[0].index, progress[0].total), (1, 1));
            assert_eq!(progress[0].message(), "Deploying librime...");
            assert_eq!(code, if result.is_ok() { 0 } else { 1 });
            assert_eq!(protocol.final_result, Some(result));
        }
    }

    #[test]
    fn child_progress_defaults_to_text_and_supports_version_two() {
        const CHILD: &str = "KEYTAO_DEPLOY_PROGRESS_TEST";
        if std::env::var_os(CHILD).is_some() {
            let code = child_main(
                [OsString::from(DEPLOY_SUBCOMMAND)].into_iter(),
                &mut io::stdout().lock(),
                DEPLOY_SUBCOMMAND,
                || Ok(()),
            );
            exit_deploy_child(code);
        }

        for version in [None, Some("99"), Some("2")] {
            let mut command = Command::new(std::env::current_exe().unwrap());
            command
                .args([
                    "--exact",
                    "deploy_child::tests::child_progress_defaults_to_text_and_supports_version_two",
                    "--nocapture",
                ])
                .env(CHILD, "1");
            match version {
                Some(version) => command.env(PROGRESS_VERSION_ENV, version),
                None => command.env_remove(PROGRESS_VERSION_ENV),
            };
            let output = command.output().unwrap();
            assert!(output.status.success(), "{output:?}");
            let stdout = std::str::from_utf8(&output.stdout).unwrap();
            let line = stdout.lines().find(|line| line.starts_with('{')).unwrap();
            if version == Some("2") {
                assert!(matches!(
                    serde_json::from_str::<Message>(line).unwrap(),
                    Message::Progress { progress } if progress.step == DeployStep::Compile
                ));
            } else {
                assert_eq!(line, r#"{"progress":"Deploying librime..."}"#);
            }
        }
    }

    #[test]
    fn child_exit_preserves_result_and_skips_static_destructors() {
        const CHILD: &str = "KEYTAO_DEPLOY_EXIT_TEST";
        if let Ok(outcome) = std::env::var(CHILD) {
            #[cfg(unix)]
            unsafe {
                extern "C" {
                    fn atexit(callback: extern "C" fn()) -> i32;
                }
                extern "C" fn abort_on_normal_exit() {
                    std::process::abort();
                }
                assert_eq!(atexit(abort_on_normal_exit), 0);
            }
            let code = child_main(
                [OsString::from(DEPLOY_SUBCOMMAND)].into_iter(),
                &mut io::stdout().lock(),
                DEPLOY_SUBCOMMAND,
                || match outcome.as_str() {
                    "success" => Ok(()),
                    "failure" => Err("compile failed".into()),
                    _ => panic!("unexpected child outcome"),
                },
            );
            exit_deploy_child(code);
        }
        for (outcome, code, final_line) in [
            ("success", 0, "{\"ok\":true}\n"),
            (
                "failure",
                1,
                "{\"ok\":false,\"error\":\"compile failed\"}\n",
            ),
        ] {
            let output = Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "deploy_child::tests::child_exit_preserves_result_and_skips_static_destructors",
                    "--nocapture",
                ])
                .env(CHILD, outcome)
                .output()
                .unwrap();
            assert_eq!(output.status.code(), Some(code), "{output:?}");
            assert!(output.stdout.ends_with(final_line.as_bytes()), "{output:?}");
        }
    }

    #[test]
    fn action_child_runs_only_requested_action_and_rejects_extra_arguments() {
        for args in [
            vec!["--deploy-public"],
            vec!["--deploy-public", "/tmp/data"],
            vec!["--deploy"],
        ] {
            let valid = args.len() == 1 && args[0] == "--deploy-public";
            let mut output = Vec::new();
            let mut action_ran = false;
            let code = child_main(
                args.into_iter().map(OsString::from),
                &mut output,
                "--deploy-public",
                || {
                    action_ran = true;
                    Ok(())
                },
            );
            assert_eq!(action_ran, valid);
            assert_eq!(code, if valid { 0 } else { 2 });
            let mut protocol = Protocol::default();
            for line in output
                .split(|byte| *byte == b'\n')
                .filter(|line| !line.is_empty())
            {
                protocol.line(line).unwrap();
            }
            assert_eq!(
                protocol.final_result,
                Some(if valid {
                    Ok(())
                } else {
                    Err("usage: --deploy-public (no additional arguments)".into())
                })
            );
        }
    }

    #[cfg(unix)]
    fn helper_script(name: &str, body: &str) -> std::path::PathBuf {
        use std::os::unix::fs::PermissionsExt;
        let dir =
            std::env::temp_dir().join(format!("keytao-deploy-child-{}-{name}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let exe = dir.join("helper");
        std::fs::write(&exe, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o700)).unwrap();
        exe
    }

    #[cfg(unix)]
    #[test]
    fn parent_passes_only_subcommand_and_null_stdin_and_forwards_progress() {
        let exe = helper_script(
            "success",
            r#"
case "$#:$1" in 1:--deploy) ;; *) exit 2 ;; esac
if read ignored; then exit 3; fi
case "$KEYTAO_DEPLOY_PROGRESS_VERSION" in 2) ;; *) exit 4 ;; esac
printf '%s\n' '{"progress":"Compiling..."}' \
    '{"progress":{"package_key":"local-fixture","package_name":"Fixture","index":1,"total":2,"step":"validate"}}' \
    '{"ok":true}'
"#,
        );
        let mut progress = Vec::new();
        let result = run_deploy_child_with_progress(&exe, Duration::from_secs(5), |message| {
            progress.push(message.to_owned())
        });
        std::fs::remove_dir_all(exe.parent().unwrap()).unwrap();
        assert_eq!(result, Ok(()));
        assert_eq!(progress.len(), 2);
        assert_eq!(
            progress[0],
            DeployProgress::flat("librime", "librime", DeployStep::Compile, "Compiling...")
        );
        assert_eq!(progress[1].package_key, "local-fixture");
        assert_eq!(progress[1].step, DeployStep::Validate);
        assert_eq!((progress[1].index, progress[1].total), (1, 2));
    }

    #[cfg(unix)]
    #[test]
    fn package_plan_passes_an_argument_older_children_will_reject() {
        let exe = helper_script(
            "package-plan",
            r#"
case "$#:$1:$2:$KEYTAO_DEPLOY_PACKAGES" in '2:--deploy:--packages:[]') ;; *) exit 2 ;; esac
printf '%s\n' '{"ok":true}'
"#,
        );
        let mut command = Command::new(&exe);
        command.env(PACKAGE_TARGETS_ENV, "[]");
        let result =
            run_deploy_child_command_with_progress(&mut command, Duration::from_secs(5), |_| {});
        std::fs::remove_dir_all(exe.parent().unwrap()).unwrap();
        assert_eq!(result, Ok(()));
    }

    #[cfg(unix)]
    #[test]
    fn parent_preserves_final_error_after_signal() {
        let exe = helper_script(
            "signal-error",
            "printf '%s\\n' '{\"ok\":false,\"error\":\"Rime deploy failed: compile failed\"}'; kill -TERM $$",
        );
        let result = run_deploy_child(&exe, Duration::from_secs(5));
        std::fs::remove_dir_all(exe.parent().unwrap()).unwrap();
        assert_eq!(result, Err("Rime deploy failed: compile failed".into()));
    }

    #[cfg(unix)]
    #[test]
    fn parent_reports_signal_without_treating_done_as_success() {
        for (name, body) in [
            ("signal-silent", "kill -TERM $$"),
            (
                "signal-done",
                "printf '%s\\n' '{\"ok\":true}'; kill -TERM $$",
            ),
        ] {
            let exe = helper_script(name, body);
            let error = run_deploy_child(&exe, Duration::from_secs(5)).unwrap_err();
            std::fs::remove_dir_all(exe.parent().unwrap()).unwrap();
            assert!(
                error.contains("deploy child exited unsuccessfully"),
                "{error}"
            );
            assert!(error.contains("signal: 15"), "{error}");
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn inherited_deploy_lock_survives_parent_file_close() {
        let exe = helper_script("inherited-lock", "exec sleep 30");
        let dir = exe.parent().unwrap();
        let lock = crate::linux_deploy_lock(dir, Duration::ZERO)
            .unwrap()
            .unwrap();
        let mut command = Command::new(&exe);
        inherit_linux_deploy_lock(&mut command, &lock);
        let mut child = command.spawn().unwrap();
        let guard = ChildGuard {
            child: &mut child,
            kill_on_drop: true,
        };
        drop(lock);
        assert!(crate::linux_deploy_lock(dir, Duration::ZERO)
            .unwrap()
            .is_none());
        guard.child.kill().unwrap();
        guard.child.wait().unwrap();
        assert!(crate::linux_deploy_lock(dir, Duration::ZERO)
            .unwrap()
            .is_some());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn timeout_kills_and_reaps_child_even_after_final_or_stdout_close() {
        for (name, body) in [
            ("silent", "exec sleep 30"),
            ("final", "printf '%s\\n' '{\"ok\":true}'; exec sleep 30"),
            ("closed", "exec 1>&-; exec sleep 30"),
        ] {
            let exe = helper_script(name, body);
            let mut child = Command::new(&exe).stdout(Stdio::piped()).spawn().unwrap();
            let started = Instant::now();
            let result = wait_for_child(&mut child, Duration::from_millis(100), &mut |_| {});
            let status = child.try_wait().unwrap();
            std::fs::remove_dir_all(exe.parent().unwrap()).unwrap();
            assert_eq!(result, Err("deploy child timed out".into()));
            assert!(started.elapsed() < Duration::from_secs(5));
            assert!(status.is_some_and(|status| !status.success()));
        }
    }

    #[cfg(unix)]
    #[test]
    fn preview_parent_reads_bounded_result_and_enforces_timeout() {
        let exe = helper_script(
            "preview-result",
            r#"
case "$#:$1" in 1:--preview-candidates) ;; *) exit 2 ;; esac
cat >/dev/null
printf '%s' "$KEYTAO_CANDIDATE_PREVIEW_WORKSPACE" > "$0.workspace"
printf '%s\n' '{"preview":{"candidates":[{"text":"real","comment":"actual"}],"page_size":1}}' '{"ok":true}'
"#,
        );
        let preview = run_preview_child(
            &exe,
            &PreviewRequest { page_size: Some(1) },
            Duration::from_secs(5),
        )
        .unwrap();
        assert_eq!(preview.candidates[0].comment, "actual");
        let workspace = std::fs::read_to_string(exe.with_extension("workspace")).unwrap();
        assert!(!std::env::temp_dir().join(workspace).exists());
        std::fs::remove_dir_all(exe.parent().unwrap()).unwrap();
        let exe = helper_script(
            "preview-timeout",
            "printf '%s' \"$KEYTAO_CANDIDATE_PREVIEW_WORKSPACE\" > \"$0.workspace\"\nexec sleep 30",
        );
        let started = Instant::now();
        assert!(
            run_preview_child(&exe, &PreviewRequest::default(), Duration::from_secs(1))
                .unwrap_err()
                .contains("timed out")
        );
        assert!(started.elapsed() < Duration::from_secs(5));
        let workspace = std::fs::read_to_string(exe.with_extension("workspace")).unwrap();
        assert!(!std::env::temp_dir().join(workspace).exists());
        std::fs::remove_dir_all(exe.parent().unwrap()).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn preview_snapshot_lock_releases_on_progress_and_supports_older_children() {
        struct SnapshotGuard(std::path::PathBuf);

        impl Drop for SnapshotGuard {
            fn drop(&mut self) {
                std::fs::remove_file(&self.0).unwrap();
            }
        }

        let exe = helper_script(
            "preview-snapshot",
            r#"
touch "$0.spawned"
cat >/dev/null
test -f "$0.lock" || exit 1
if test "$PREVIEW_TEST_MODE" = modern; then
    test "$KEYTAO_PREVIEW_SNAPSHOT_PROGRESS" = 1 || exit 1
    printf '%s\n' '{"progress":"candidate preview snapshot ready"}'
    while test -f "$0.lock"; do sleep 0.01; done
fi
printf '%s\n' '{"preview":{"candidates":[],"page_size":1}}' '{"ok":true}'
"#,
        );
        let spawned = exe.with_extension("spawned");
        let lock = exe.with_extension("lock");
        for mode in ["modern", "legacy"] {
            let preview = run_preview_child_command_with_snapshot_lock(
                Command::new(&exe).env("PREVIEW_TEST_MODE", mode),
                &PreviewRequest::default(),
                Duration::from_secs(5),
                || {
                    let deadline = Instant::now() + Duration::from_secs(5);
                    while !spawned.is_file() {
                        if Instant::now() >= deadline {
                            return Err("child did not start before acquiring snapshot lock".into());
                        }
                        thread::sleep(Duration::from_millis(10));
                    }
                    std::fs::write(&lock, "").unwrap();
                    Ok(SnapshotGuard(lock.clone()))
                },
                true,
            )
            .unwrap();
            assert_eq!(preview.page_size, 1);
            assert!(!lock.exists());
            std::fs::remove_file(&spawned).unwrap();
        }
        std::fs::remove_dir_all(exe.parent().unwrap()).unwrap();
    }

    #[test]
    fn claim_redeploy_request_consumes_runtime_and_control_triggers_once() {
        let root = std::env::temp_dir().join(format!(
            "keytao-redeploy-claim-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let runtime = root.join("runtime/keytao");
        std::fs::create_dir_all(&runtime).unwrap();
        std::fs::write(
            root.join(RuntimeDirs::MIGRATION_MARKER),
            serde_json::json!({"version": 1, "runtime_package": "keytao"}).to_string(),
        )
        .unwrap();
        let active_dir = root.join("scheme-packages");
        std::fs::create_dir_all(&active_dir).unwrap();
        std::fs::write(
            active_dir.join("active.json"),
            serde_json::json!({"active_package": "keytao"}).to_string(),
        )
        .unwrap();

        assert!(!claim_redeploy_request(&root));

        // Lua writes `.keytao-redeploy` inside rime_api.get_user_data_dir() (runtime/keytao).
        let runtime_trigger = runtime.join(REDEPLOY_REQUEST_FILE);
        std::fs::write(&runtime_trigger, "1\n").unwrap();
        assert!(claim_redeploy_request(&root));
        assert!(!runtime_trigger.exists());
        assert!(!claim_redeploy_request(&root));

        // Fallback trigger in control_root is also supported.
        let root_trigger = root.join(REDEPLOY_REQUEST_FILE);
        std::fs::write(&root_trigger, "1\n").unwrap();
        assert!(claim_redeploy_request(&root));
        assert!(!root_trigger.exists());

        // Disabled engine does not consume pending requests.
        crate::engine_choice::set_enabled(&root, false).unwrap();
        std::fs::write(&runtime_trigger, "1\n").unwrap();
        assert!(!claim_redeploy_request(&root));
        assert!(runtime_trigger.is_file());
        crate::engine_choice::set_enabled(&root, true).unwrap();
        assert!(claim_redeploy_request(&root));
        assert!(!runtime_trigger.exists());

        #[cfg(unix)]
        {
            let target = root.join("outside.txt");
            std::fs::write(&target, "keep").unwrap();
            std::os::unix::fs::symlink(&target, &runtime_trigger).unwrap();
            assert!(!claim_redeploy_request(&root));
            assert!(target.is_file());
        }

        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn claim_redeploy_request_checks_the_trigger_before_its_guards() {
        use crate::deployment_state::cached_deployment_in_progress;
        let root = std::env::temp_dir().join(format!(
            "keytao-redeploy-guards-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        // A flat `build/` is legacy data (migration needed) and holds a live sentinel.
        let sentinel = root.join("build").join(crate::DEPLOYING_FILE);
        std::fs::create_dir_all(sentinel.parent().unwrap()).unwrap();
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::fs::write(&sentinel, format!("{now}/{}\n", std::process::id())).unwrap();

        // No trigger: no guard runs, so the deployment cache is never written.
        assert!(!claim_redeploy_request(&root));
        assert!(!cached_deployment_in_progress(&root));

        // Deploying: the guard observed the deployment and the trigger stays.
        let trigger = root.join(REDEPLOY_REQUEST_FILE);
        std::fs::write(&trigger, "1\n").unwrap();
        assert!(!claim_redeploy_request(&root));
        assert!(cached_deployment_in_progress(&root));
        assert!(trigger.is_file());

        // Migration needed: not deploying any more, the trigger still stays.
        std::fs::remove_file(&sentinel).unwrap();
        assert!(!claim_redeploy_request(&root));
        assert!(!cached_deployment_in_progress(&root));
        assert!(trigger.is_file());

        // Without legacy data every guard passes and the trigger is consumed.
        std::fs::remove_dir(root.join("build")).unwrap();
        assert!(claim_redeploy_request(&root));
        assert!(!trigger.exists());

        std::fs::remove_dir_all(&root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn idle_claim_clears_a_deployment_cache_left_by_a_dead_deployer() {
        use crate::deployment_state::cached_deployment_in_progress;
        let root = std::env::temp_dir().join(format!(
            "keytao-redeploy-stale-cache-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let sentinel = root.join("build").join(crate::DEPLOYING_FILE);
        std::fs::create_dir_all(sentinel.parent().unwrap()).unwrap();
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::fs::write(&sentinel, format!("{now}/{}\n", std::process::id())).unwrap();
        assert!(crate::deployment_in_progress(&root));
        assert!(cached_deployment_in_progress(&root));

        // The deployer dies without removing its sentinel; no trigger exists.
        let mut child = std::process::Command::new("true").spawn().unwrap();
        let dead = child.id();
        child.wait().unwrap();
        std::fs::write(&sentinel, format!("{now}/{dead}\n")).unwrap();
        assert!(!claim_redeploy_request(&root));
        assert!(!cached_deployment_in_progress(&root));

        std::fs::remove_dir_all(&root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn callback_unwind_kills_and_reaps_child() {
        let exe = helper_script(
            "callback-panic",
            "printf '%s\\n' '{\"progress\":\"Compiling...\"}'; exec sleep 30",
        );
        let mut child = Command::new(&exe).stdout(Stdio::piped()).spawn().unwrap();
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            wait_for_child(&mut child, Duration::from_secs(5), &mut |_| {
                panic!("progress callback failed")
            })
        }));
        let status = child.try_wait().unwrap();
        std::fs::remove_dir_all(exe.parent().unwrap()).unwrap();
        assert!(result.is_err());
        assert!(status.is_some_and(|status| !status.success()));
    }

    #[test]
    fn lua_action_keeps_its_runtime_package_after_switch_and_staging() {
        let root = std::env::temp_dir().join(format!(
            "keytao-lua-action-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let runtime = root.join("runtime").join("keytao");
        std::fs::create_dir_all(&runtime).unwrap();

        let marker = root.join(RuntimeDirs::MIGRATION_MARKER);
        std::fs::write(&marker, r#"{"version":1,"runtime_package":"keytao"}"#).unwrap();
        assert!(claim_lua_action(&root).is_none());
        let trigger = runtime.join(ACTION_REQUEST_FILE);
        std::fs::write(
            &trigger,
            r#"{"action":"add_user_word","packageKey":"local-other","schema":"keytao-yjl","word":"语句流","code":"yjlu"}"#,
        )
        .unwrap();

        std::fs::create_dir_all(root.join("runtime/local-other")).unwrap();
        std::fs::write(&marker, r#"{"version":1,"runtime_package":"local-other"}"#).unwrap();
        let claimed = claim_lua_action(&root).expect("action claimed");
        assert!(!trigger.exists());
        assert_eq!(claimed.action, "add_user_word");
        assert_eq!(claimed.package_key.as_deref(), Some("keytao"));
        assert_eq!(claimed.schema.as_deref(), Some("keytao-yjl"));
        assert_eq!(claimed.word.as_deref(), Some("语句流"));
        assert_eq!(claimed.code.as_deref(), Some("yjlu"));
        assert!(claim_lua_action(&root).is_none());

        crate::lua_action::stage_quick_add_action(&root, &claimed).unwrap();
        let edit = LuaActionRequest { action: "edit_code_order".into(), ..claimed.clone() };
        crate::lua_action::stage_quick_add_action(&root, &edit).unwrap();
        let insert = LuaActionRequest { action: "insert_code_word".into(), ..claimed.clone() };
        crate::lua_action::stage_quick_add_action(&root, &insert).unwrap();
        assert!(claim_pending_app_action(&root).is_none());
        assert_eq!(crate::lua_action::claim_quick_add_action(&root), Some(claimed.clone()));
        assert_eq!(crate::lua_action::claim_quick_add_action(&root), Some(edit));
        assert_eq!(crate::lua_action::claim_quick_add_action(&root), Some(insert));
        assert!(crate::lua_action::claim_quick_add_action(&root).is_none());
        crate::lua_action::stage_pending_app_action(&root, &claimed);
        let pending = claim_pending_app_action(&root).expect("pending claimed");
        assert_eq!(pending, claimed);
        assert!(claim_pending_app_action(&root).is_none());

        for action in ["pin_candidate", "hide_candidate"] {
            let request = LuaActionRequest { action: action.into(), ..claimed.clone() };
            std::fs::write(root.join(ACTION_REQUEST_FILE), serde_json::to_vec(&request).unwrap()).unwrap();
            assert!(claim_lua_action(&root).is_none());
            crate::lua_action::stage_quick_add_action(&root, &request).unwrap();
            assert_eq!(crate::lua_action::claim_quick_add_action(&root), Some(request.clone()));
            crate::lua_action::stage_pending_app_action(&root, &request);
            assert_eq!(claim_pending_app_action(&root), Some(request.clone()));
            let unbound = LuaActionRequest { package_key: None, ..request };
            assert!(crate::lua_action::stage_quick_add_action(&root, &unbound).is_err());
        }

        std::fs::remove_dir_all(&root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn detachable_wait_leaves_child_running_after_timeout() {
        let dir = crate::preview::PreviewDirectory::create().unwrap();
        let marker = dir.path().join("child-done.txt");
        let exe = helper_script(
            "detachable-timeout",
            &format!("sleep 0.25\nprintf finished > '{}'\nprintf '{{\"ok\":true}}\\n'", marker.display()),
        );
        let mut child = Command::new(&exe)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let finished = wait_for_deploy_child_detachable(&mut child, Duration::from_millis(60))
            .expect("timeout should detach cleanly");
        assert!(!finished, "parent wait must time out before child finishes");
        let status = child.wait().unwrap();
        let _ = std::fs::remove_dir_all(exe.parent().unwrap());
        assert!(status.success(), "detached child must finish cleanly: {status}");
        assert_eq!(std::fs::read(&marker).unwrap(), b"finished");
    }
}
