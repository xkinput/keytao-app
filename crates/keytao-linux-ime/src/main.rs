//! Entry point: detect the display server, initialize the engine, and launch frontends.

#[cfg(target_os = "linux")]
mod ai_actions;
#[cfg(any(target_os = "linux", test))]
mod ai_key_tracker;
#[cfg(target_os = "linux")]
mod engine;
mod frontend;
#[cfg(target_os = "linux")]
mod gnome_ibus_engine;
#[cfg(any(target_os = "linux", test))]
mod hot_update;
#[cfg(target_os = "linux")]
mod ibus_backend;
#[cfg(target_os = "linux")]
mod ibus_shared;
#[cfg(target_os = "linux")]
mod kimpanel;
#[cfg(target_os = "linux")]
mod panel;
#[cfg(any(target_os = "linux", test))]
#[allow(dead_code)]
#[path = "../../keytao-theme/src/panel_background.rs"]
pub(crate) mod panel_background;
mod panel_hit;
#[cfg(any(target_os = "linux", test))]
mod panel_scale;
#[cfg(target_os = "linux")]
mod reload_bus;
#[cfg(any(target_os = "linux", test))]
mod session_watch;
mod surrounding;
#[cfg(target_os = "linux")]
mod tray;
#[cfg(target_os = "linux")]
mod upgrade_deploy;
#[cfg(any(target_os = "linux", test))]
mod voice;
#[cfg(any(target_os = "linux", test))]
mod voice_painter;
#[cfg(any(target_os = "linux", test))]
mod voice_wiring;
#[cfg(target_os = "linux")]
mod wayland_backend;
#[cfg(target_os = "linux")]
mod wayland_backend_kde;
#[cfg(target_os = "linux")]
mod wayland_common;
#[cfg(target_os = "linux")]
mod x11_backend;

#[cfg(target_os = "linux")]
#[derive(Clone, Copy, Debug, Default)]
struct BackendSelection {
    wayland: bool,
    xim: bool,
    ibus: bool,
    /// Run as a standalone IBus engine that connects to an existing ibus-daemon
    /// (used on GNOME or when launched by ibus-daemon via a component XML).
    ibus_engine: bool,
}

#[cfg(target_os = "linux")]
impl BackendSelection {
    fn from_args(args: &[String]) -> Result<Self, String> {
        let mut selection = Self::default();
        let mut explicit = false;

        for arg in args {
            if arg == "--ibus-engine" {
                // Launched by ibus-daemon as a standalone engine process.
                // Override everything and run in IBus engine mode only.
                return Ok(Self {
                    ibus_engine: true,
                    ..Default::default()
                });
            }
            if let Some(value) = arg.strip_prefix("--backend=") {
                explicit = true;
                selection = Self::parse_list(value)?;
            } else if arg == "--wayland" {
                explicit = true;
                selection.wayland = true;
            } else if arg == "--xim" {
                explicit = true;
                selection.xim = true;
            } else if arg == "--ibus" {
                explicit = true;
                selection.ibus = true;
            }
        }

        if explicit {
            if !selection.any() {
                return Err("no backends selected".into());
            }
            Ok(selection)
        } else {
            Ok(Self::default())
        }
    }

    fn parse_list(value: &str) -> Result<Self, String> {
        let mut selection = Self::default();
        for raw in value.split(',') {
            let item = raw.trim();
            if item.is_empty() {
                continue;
            }
            match item {
                "wayland" => selection.wayland = true,
                "xim" | "x11" => selection.xim = true,
                "ibus" => selection.ibus = true,
                other => return Err(format!("unknown backend '{other}'")),
            }
        }
        if !selection.any() {
            return Err("no backends selected".into());
        }
        Ok(selection)
    }

    fn for_session(has_wayland: bool, has_x11: bool, is_gnome: bool, is_kde: bool) -> Self {
        if is_gnome {
            // GNOME does not support zwp_input_method_manager_v2.
            // Use the IBus engine backend which connects to GNOME's ibus-daemon,
            // plus XIM for any XWayland apps.
            return Self {
                ibus_engine: true,
                xim: has_x11,
                ..Default::default()
            };
        }
        if is_kde {
            // A normal KDE autostart daemon is not the KWin Virtual Keyboard owner,
            // so it must not try the native Wayland input-method path. KWin launches
            // the virtual-keyboard instance separately with WAYLAND_SOCKET.
            return Self {
                ibus: has_wayland || has_x11,
                xim: has_x11,
                ..Default::default()
            };
        }
        match (has_wayland, has_x11) {
            (true, true) => Self {
                wayland: true,
                xim: true,
                ibus: true,
                ..Default::default()
            },
            (true, false) => Self {
                wayland: true,
                ..Default::default()
            },
            (false, true) => Self {
                xim: true,
                ibus: true,
                ..Default::default()
            },
            (false, false) => Self::default(),
        }
    }

    fn any(self) -> bool {
        self.wayland || self.xim || self.ibus || self.ibus_engine
    }

    fn describe(self) -> String {
        let mut parts = Vec::new();
        if self.ibus_engine {
            parts.push("ibus-engine");
        }
        if self.wayland {
            parts.push("wayland");
        }
        if self.xim {
            parts.push("xim");
        }
        if self.ibus {
            parts.push("ibus");
        }
        parts.join(",")
    }
}

#[cfg(target_os = "linux")]
const LEGACY_LOG_DIR: &str = "/tmp";
#[cfg(target_os = "linux")]
const LOG_PREFIX: &str = "keytao-ime.log";
#[cfg(target_os = "linux")]
const LOG_RETENTION_DAYS: usize = 3;

#[cfg(target_os = "linux")]
static STOP_REQUESTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
/// eventfd the signal handler writes so the blocked main loop notices a stop.
#[cfg(target_os = "linux")]
static STOP_WAKE_FD: std::sync::atomic::AtomicI32 = std::sync::atomic::AtomicI32::new(-1);

#[cfg(target_os = "linux")]
extern "C" fn request_stop(_: libc::c_int) {
    STOP_REQUESTED.store(true, std::sync::atomic::Ordering::Relaxed);
    let fd = STOP_WAKE_FD.load(std::sync::atomic::Ordering::Relaxed);
    if fd >= 0 {
        // write(2) is async-signal-safe; keep the interrupted thread's errno.
        unsafe {
            let errno = *libc::__errno_location();
            let one = 1u64;
            libc::write(fd, std::ptr::addr_of!(one).cast(), 8);
            *libc::__errno_location() = errno;
        }
    }
}

/// Turn a stop signal into a frontend-channel wake so `wait_for_frontends`
/// can block. Returns false when no forwarder runs; the caller must then poll
/// `STOP_REQUESTED`.
#[cfg(target_os = "linux")]
fn forward_stop_signal(events: std::sync::mpsc::Sender<frontend::Event>) -> bool {
    let fd = STOP_WAKE_FD.load(std::sync::atomic::Ordering::Relaxed);
    if fd < 0 {
        return false;
    }
    let spawned = std::thread::Builder::new()
        .name("stop-signal".into())
        .spawn(move || {
            let mut counter = 0u64;
            while !STOP_REQUESTED.load(std::sync::atomic::Ordering::Relaxed) {
                let read = unsafe { libc::read(fd, std::ptr::addr_of_mut!(counter).cast(), 8) };
                let error = std::io::Error::last_os_error();
                if read < 0 && error.kind() != std::io::ErrorKind::Interrupted {
                    tracing::warn!("stop-signal forwarder stopped: {error}");
                    return;
                }
            }
            let _ = events.send(frontend::Event::Wake);
        });
    if let Err(error) = &spawned {
        tracing::warn!(
            "cannot start stop-signal forwarder ({error}); checking for stop every second"
        );
    }
    spawned.is_ok()
}

/// Wakes the reload watcher to claim Lua-action and redeploy requests.
#[cfg(target_os = "linux")]
static CLAIM_REQUEST: std::sync::OnceLock<std::sync::mpsc::SyncSender<()>> =
    std::sync::OnceLock::new();

/// Call after the engine handled a key: an in-process Lua may have written a
/// request. Never blocks and never does I/O; at most one claim is pending.
#[cfg(target_os = "linux")]
pub(crate) fn request_claim() {
    if let Some(requests) = CLAIM_REQUEST.get() {
        let _ = requests.try_send(());
    }
}

/// Idle safety net for request writers the stamp-directory watch cannot see:
/// request files under runtime/<package>/ and the runtime/ migration marker.
#[cfg(any(target_os = "linux", test))]
const RELOAD_SAFETY_NET: std::time::Duration = std::time::Duration::from_secs(5);
/// The previous poll cadence, kept only while a package switch retry is pending.
#[cfg(any(target_os = "linux", test))]
const RELOAD_RETRY_WAIT: std::time::Duration = std::time::Duration::from_millis(500);

#[cfg(test)]
fn reload_wait(retry_pending: bool) -> std::time::Duration {
    if retry_pending {
        RELOAD_RETRY_WAIT
    } else {
        RELOAD_SAFETY_NET
    }
}

#[cfg(any(target_os = "linux", test))]
fn reload_wait_with_watch(
    retry_pending: bool,
    inotify_covers_runtime: bool,
) -> Option<std::time::Duration> {
    if retry_pending {
        Some(RELOAD_RETRY_WAIT)
    } else if inotify_covers_runtime {
        None
    } else {
        Some(RELOAD_SAFETY_NET)
    }
}

#[cfg(target_os = "linux")]
fn add_inotify_dir_watch(fd: std::os::fd::RawFd, dir: &std::path::Path) -> bool {
    use std::os::unix::ffi::OsStrExt;
    let Ok(path) = std::ffi::CString::new(dir.as_os_str().as_bytes()) else {
        return false;
    };
    let mask = libc::IN_CLOSE_WRITE | libc::IN_MOVED_TO | libc::IN_CREATE | libc::IN_ATTRIB;
    unsafe { libc::inotify_add_watch(fd, path.as_ptr(), mask) >= 0 }
}

/// Attach watches to `runtime/` and its package directories (depth <= 2) so
/// request files under `runtime/<package>/` wake the reload watcher immediately
/// without polling on a 5 s timer.
#[cfg(target_os = "linux")]
fn attach_runtime_watches(fd: std::os::fd::RawFd, root: &std::path::Path) -> bool {
    let runtime = root.join("runtime");
    if !runtime.is_dir() || !add_inotify_dir_watch(fd, &runtime) {
        return false;
    }
    if let Ok(entries) = std::fs::read_dir(&runtime) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                let _ = add_inotify_dir_watch(fd, &path);
                if let Ok(sub_entries) = std::fs::read_dir(&path) {
                    for sub in sub_entries.flatten() {
                        let sub_path = sub.path();
                        if sub_path.is_dir() {
                            let _ = add_inotify_dir_watch(fd, &sub_path);
                        }
                    }
                }
            }
        }
    }
    true
}

/// Nudge the reload watcher whenever an entry in `dir` (the stamp's directory)
/// or `dir/runtime/<package>/` is written, created, renamed in or re-attributed.
/// Sets `runtime_covered` while `runtime/` watches are active so the reload
/// watcher can block indefinitely (0 idle wake-ups/s).
#[cfg(target_os = "linux")]
fn watch_stamp_dir(
    dir: &std::path::Path,
    wake: std::sync::mpsc::SyncSender<()>,
    runtime_covered: std::sync::Arc<std::sync::atomic::AtomicBool>,
) -> Result<(), String> {
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::sync::atomic::Ordering;

    // CLOEXEC: deploy, redeploy and xdg-open children must not inherit it.
    let raw = unsafe { libc::inotify_init1(libc::IN_CLOEXEC) };
    if raw < 0 {
        return Err(format!(
            "inotify_init1: {}",
            std::io::Error::last_os_error()
        ));
    }
    let fd = unsafe { OwnedFd::from_raw_fd(raw) };
    if !add_inotify_dir_watch(fd.as_raw_fd(), dir) {
        return Err(format!(
            "inotify_add_watch: {}",
            std::io::Error::last_os_error()
        ));
    }
    let covered = attach_runtime_watches(fd.as_raw_fd(), dir);
    runtime_covered.store(covered, Ordering::Release);
    let root = dir.to_path_buf();
    std::thread::Builder::new()
        .name("reload-stamp-watch".into())
        .spawn(move || {
            // Events are wake-ups only; names are not parsed. The buffer must
            // hold one event with a full name or read() fails with EINVAL.
            let mut events = [0u8; 4096];
            loop {
                let read =
                    unsafe { libc::read(fd.as_raw_fd(), events.as_mut_ptr().cast(), events.len()) };
                if read <= 0 {
                    let error = std::io::Error::last_os_error();
                    if read < 0 && error.kind() == std::io::ErrorKind::Interrupted {
                        continue;
                    }
                    runtime_covered.store(false, Ordering::Release);
                    tracing::warn!("reload stamp watch stopped ({error}); checking every 5 s");
                    return;
                }
                // Re-attach runtime/package watches in case a migration or package
                // switch created new directories.
                let covered = attach_runtime_watches(fd.as_raw_fd(), &root);
                runtime_covered.store(covered, Ordering::Release);
                if let Err(std::sync::mpsc::TrySendError::Disconnected(())) = wake.try_send(()) {
                    return;
                }
            }
        })
        .map(drop)
        .map_err(|e| e.to_string())
}

#[cfg(test)]
mod reload_wait_tests {
    #[test]
    fn only_a_pending_package_switch_polls_before_the_safety_net() {
        assert_eq!(
            super::reload_wait(true),
            std::time::Duration::from_millis(500)
        );
        assert_eq!(super::reload_wait(false), std::time::Duration::from_secs(5));
        assert_eq!(
            super::reload_wait_with_watch(true, true),
            Some(std::time::Duration::from_millis(500))
        );
        assert_eq!(super::reload_wait_with_watch(false, true), None);
        assert_eq!(
            super::reload_wait_with_watch(false, false),
            Some(std::time::Duration::from_secs(5))
        );
    }
}

#[cfg(target_os = "linux")]
fn remove_legacy_kde_env_file() {
    let Some(home) = std::env::var_os("HOME") else {
        return;
    };
    let env_file = std::path::Path::new(&home)
        .join(".config")
        .join("plasma-workspace")
        .join("env")
        .join("keytao.sh");
    if env_file.exists() {
        match std::fs::remove_file(&env_file) {
            Ok(()) => tracing::info!(
                "Removed legacy KDE IBus env file {} to avoid overriding KWin Virtual Keyboard routing",
                env_file.display()
            ),
            Err(e) => tracing::warn!("Cannot remove KDE env file {}: {e}", env_file.display()),
        }
    }
}

#[cfg(target_os = "linux")]
fn run_redeploy_child(root: &std::path::Path) -> Result<(), String> {
    let lock = keytao_core::linux_deploy_lock(root, std::time::Duration::from_secs(600))?
        .ok_or("another deployment is in progress")?;
    let exe = std::env::current_exe().map_err(|error| error.to_string())?;
    let mut command = std::process::Command::new(exe);
    keytao_core::deploy_child::inherit_linux_deploy_lock(&mut command, &lock);
    keytao_core::deploy_child::run_deploy_child_command_with_progress(
        &mut command,
        std::time::Duration::from_secs(600),
        |_| {},
    )
}

#[cfg(target_os = "linux")]
fn open_word_window(root: &std::path::Path, action: &keytao_core::lua_action::LuaActionRequest) {
    let staged = keytao_core::lua_action::stage_quick_add_action(root, action);
    match staged.and_then(|()| {
        std::process::Command::new("keytao-app")
            .arg("keytao://ime/quick-add")
            .spawn()
    }) {
        Ok(mut child) => {
            std::thread::spawn(move || child.wait());
        }
        Err(error) => tracing::warn!(%error, "could not open the dictionary action"),
    }
}

#[cfg(target_os = "linux")]
fn install_reload_watcher(
    engine: engine::CoreEngine,
    gate: Option<keytao_core::ReloadStampGate>,
) -> bool {
    let Some(mut gate) = gate else {
        tracing::warn!("cannot determine reload stamp path; engine reload watcher disabled");
        return false;
    };
    let (claim_tx, claim_rx) = std::sync::mpsc::sync_channel(1);
    let runtime_covered = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    // Watch before the first pass so no stamp write can fall between them.
    if let Some(dir) = gate.path().parent() {
        if let Err(error) = watch_stamp_dir(dir, claim_tx.clone(), std::sync::Arc::clone(&runtime_covered)) {
            tracing::warn!(
                "cannot watch {} ({error}); reload stamp checked every 5 s",
                dir.display()
            );
        }
    }
    // The first pass runs at once: a stamp written during startup has no event.
    let _ = claim_tx.try_send(());
    let _ = CLAIM_REQUEST.set(claim_tx);

    if let Err(e) = std::thread::Builder::new()
        .name("reload-watcher".into())
        .spawn(move || {
            let mut retry_pending = false;
            loop {
                // Block indefinitely when inotify covers both root and runtime/;
                // only a pending package switch or missing watch needs a timer.
                let covered = runtime_covered.load(std::sync::atomic::Ordering::Acquire);
                match reload_wait_with_watch(std::mem::take(&mut retry_pending), covered) {
                    Some(timeout) => {
                        let _ = claim_rx.recv_timeout(timeout);
                    }
                    None => {
                        if claim_rx.recv().is_err() {
                            return;
                        }
                    }
                }
                if let Some(root) = gate.path().parent() {
                    if let Some(action) = keytao_core::deploy_child::claim_lua_action(root) {
                        open_word_window(root, &action);
                    }
                    if keytao_core::deploy_child::claim_redeploy_request(root) {
                        tracing::info!("redeploy requested from runtime directory");
                        let _activity = hot_update::activity();
                        if let Err(error) = run_redeploy_child(root) {
                            tracing::error!("runtime redeploy failed: {error}");
                        }
                    }
                }
                let Some(requested) = gate.pending() else {
                    continue;
                };
                let enabled = gate
                    .path()
                    .parent()
                    .is_none_or(keytao_core::engine_choice::is_enabled);
                let was_enabled = reload_bus::engine_enabled();
                if !enabled && !was_enabled {
                    gate.commit(requested);
                    continue;
                }

                tracing::info!("reload stamp changed: {}", gate.path().display());
                let _activity = hot_update::activity();
                match engine.reload_without_deploy_changed() {
                    Ok(reloaded) => {
                        gate.commit(requested);
                        reload_bus::set_engine_enabled(enabled);
                        if !enabled {
                            voice::global().on_daemon_disabled();
                        }
                        if reloaded || enabled != was_enabled {
                            tracing::info!(enabled, "input engine changed after stamp change");
                            reload_bus::notify();
                        }
                        if enabled && reloaded {
                            if let Err(error) = engine.prewarm(None) {
                                tracing::warn!("cannot prewarm reloaded input sessions: {error}");
                            }
                        }
                    }
                    // The request stays pending: retry on the old 500 ms cadence.
                    Err(e) if e == keytao_core::PACKAGE_SWITCH_PENDING => retry_pending = true,
                    Err(e) => tracing::error!("input engine reload failed: {e}"),
                }
            }
        })
    {
        tracing::warn!("failed to spawn reload watcher: {e}");
        return false;
    }
    true
}

fn format_version(librime: Option<&str>) -> String {
    let librime = librime
        .map(str::trim)
        .filter(|version| !version.is_empty())
        .unwrap_or("unknown");
    format!(
        "keytao-ime {}\nlibrime {librime}",
        env!("CARGO_PKG_VERSION")
    )
}

#[cfg(target_os = "linux")]
fn runtime_librime_version() -> Option<String> {
    keytao_core::librime_runtime_version()
}

#[cfg(not(target_os = "linux"))]
fn runtime_librime_version() -> Option<String> {
    None
}

fn main() {
    #[cfg(target_os = "linux")]
    if std::env::args_os()
        .skip(1)
        .any(|arg| arg == keytao_core::deploy_child::PREVIEW_SUBCOMMAND)
    {
        keytao_core::deploy_child::exit_deploy_child(
            keytao_core::deploy_child::run_preview_child_main(),
        );
    }

    #[cfg(target_os = "linux")]
    if std::env::args_os().skip(1).any(|arg| {
        arg == keytao_core::deploy_child::DEPLOY_SUBCOMMAND
            || arg == keytao_core::deploy_child::RELOAD_SUBCOMMAND
    }) {
        keytao_core::deploy_child::exit_deploy_child(
            keytao_core::deploy_child::run_deploy_child_main_with_prepare(|root| {
                keytao_app_core::package_migration::migrate_default_if_needed(
                    root,
                    std::path::Path::new(&keytao_core::default_shared_data_dir()),
                )
                .map(|_| ())
                .map_err(|error| error.to_string())
            }),
        );
    }

    let args: Vec<String> = std::env::args().skip(1).collect();

    if args.iter().any(|a| a == "--version") {
        println!("{}", format_version(runtime_librime_version().as_deref()));
        return;
    }

    #[cfg(target_os = "linux")]
    let requested_backends = match BackendSelection::from_args(&args) {
        Ok(selection) => selection,
        Err(err) => {
            eprintln!("keytao-ime: {err}");
            std::process::exit(2);
        }
    };

    #[cfg(not(target_os = "linux"))]
    {
        eprintln!("keytao-ime: this binary only runs on Linux.");
        std::process::exit(1);
    }

    #[cfg(target_os = "linux")]
    {
        init_logging();

        if args.iter().any(|arg| arg == upgrade_deploy::SUBCOMMAND) {
            if let Err(error) = upgrade_deploy::run_child() {
                tracing::error!("librime upgrade deployment failed: {error}");
                std::process::exit(1);
            }
            return;
        }

        let startup_activity = hot_update::activity();

        // KWin launches the configured Virtual Keyboard with a private
        // WAYLAND_SOCKET. On KDE this socket advertises input-method-v1, not the
        // input-method-v2 manager used by wlroots-style compositors.
        let kwin_socket = std::env::var("WAYLAND_SOCKET")
            .ok()
            .and_then(|s| s.parse::<i32>().ok())
            .is_some();
        hot_update::start(kwin_socket);

        let Some(runtime_dir) = dirs::runtime_dir() else {
            tracing::error!("cannot publish readiness: XDG_RUNTIME_DIR is not set");
            std::process::exit(1);
        };

        let _instance_lock = if !kwin_socket {
            let lock_name = if requested_backends.ibus_engine {
                "keytao-ime-ibus.lock"
            } else {
                "keytao-ime.lock"
            };
            match acquire_single_instance_lock(&runtime_dir.join(lock_name)) {
                Ok(lock) => {
                    if !requested_backends.ibus_engine {
                        let rt = tokio::runtime::Builder::new_current_thread()
                            .enable_all()
                            .build()
                            .expect("tokio runtime");
                        match rt.block_on(claim_dbus_single_instance()) {
                            DbusInstanceOutcome::Primary => {}
                            DbusInstanceOutcome::AlreadyOwned(owner) => {
                                notify_duplicate_instance(&format!("D-Bus owner {owner}"));
                                std::process::exit(0);
                            }
                            DbusInstanceOutcome::BusUnavailable(error) => {
                                tracing::warn!(
                                    "Session D-Bus unavailable during startup ({error}); relying on flock single-instance lock"
                                );
                            }
                        }
                    }
                    Some(lock)
                }
                Err(DuplicateInstance { pid }) => {
                    let detail = pid
                        .map(|pid| format!("pid={pid}"))
                        .unwrap_or_else(|| "lock held".to_owned());
                    notify_duplicate_instance(&detail);
                    std::process::exit(0);
                }
            }
        } else {
            None
        };
        let ready_path = runtime_dir.join(if kwin_socket {
            "keytao-ime-kwin.ready"
        } else {
            "keytao-ime.ready"
        });
        if let Err(error) = std::fs::remove_file(&ready_path) {
            if error.kind() != std::io::ErrorKind::NotFound {
                tracing::error!(
                    "cannot clear readiness file {}: {error}",
                    ready_path.display()
                );
                std::process::exit(1);
            }
        }
        let stop_wake = unsafe { libc::eventfd(0, libc::EFD_CLOEXEC) };
        if stop_wake < 0 {
            tracing::warn!(
                "cannot create stop eventfd ({}); checking for stop every second",
                std::io::Error::last_os_error()
            );
        }
        STOP_WAKE_FD.store(stop_wake, std::sync::atomic::Ordering::Relaxed);
        unsafe {
            libc::signal(libc::SIGTERM, request_stop as libc::sighandler_t);
            libc::signal(libc::SIGINT, request_stop as libc::sighandler_t);
        }

        let upgrade = match upgrade_deploy::prepare() {
            Ok(upgrade) => upgrade,
            Err(error) => {
                tracing::warn!("cannot prepare librime upgrade deployment: {error}");
                None
            }
        };
        // Preserve any engine switch requested while the process initializes.
        let reload_gate = keytao_core::default_user_data_dir().as_deref().map(|root| {
            let gate = keytao_core::ReloadStampGate::new(root);
            reload_bus::set_engine_enabled(keytao_core::engine_choice::is_enabled(root));
            gate
        });
        let engine = engine::CoreEngine::new().with_ime_host();
        if let Some(provider) = keytao_app_core::prediction::HttpPredictionProvider::for_desktop() {
            engine.set_prediction_provider(Some(std::sync::Arc::new(provider)));
        }
        match engine.init_without_deploy() {
            Ok(()) => tracing::info!("input engine ready"),
            Err(e) if e == keytao_core::LIBJD_DICTIONARY_MISSING => {
                tracing::warn!("input engine starting in passthrough: {e}");
                reload_bus::set_engine_enabled(false);
            }
            Err(e) => {
                tracing::error!("input engine init failed: {e}");
                std::process::exit(1);
            }
        }
        let reload_watcher_ready = install_reload_watcher(engine.clone(), reload_gate);
        if let Some(upgrade) = upgrade {
            if reload_watcher_ready {
                upgrade.spawn();
            } else {
                tracing::warn!(
                    "librime upgrade deployment deferred until the reload watcher is available"
                );
            }
        }

        let has_wayland = kwin_socket || std::env::var_os("WAYLAND_DISPLAY").is_some();
        let has_x11 = std::env::var_os("DISPLAY").is_some();

        let desktop = std::env::var("XDG_CURRENT_DESKTOP")
            .unwrap_or_default()
            .to_lowercase();
        // Refresh compiled built-in themes and migrate retired defaults (including KDE -> GNOME).
        if let Some(theme) =
            keytao_theme::default_user_theme_path().filter(|theme| theme.is_file())
        {
            if let Err(error) = keytao_theme::theme_store::refresh_current_theme(&theme) {
                tracing::warn!("cannot refresh the theme: {error}");
            }
        }
        // Keep in sync with ibusSystemPanelDesktop in flutter_app/lib/src/app/controller.dart.
        let is_gnome = desktop
            .split(':')
            .any(|s| matches!(s, "gnome" | "unity" | "budgie" | "pantheon" | "x-cinnamon"));
        // When launched via WAYLAND_SOCKET (KWin Virtual Keyboard), do not treat
        // the process as a normal KDE autostart daemon.
        let is_kde = !kwin_socket && desktop.split(':').any(|s| s == "kde");

        // A standalone KDE daemon plus plasma-workspace IBus env overrides
        // conflicts with KWin Virtual Keyboard mode. Clean up legacy files
        // instead of reasserting them.
        if is_kde && !kwin_socket && !requested_backends.any() {
            remove_legacy_kde_env_file();
        }

        let selected = if kwin_socket {
            // Launched by KWin as its registered Virtual Keyboard. This process
            // owns KDE's private input-method-v1 socket only; the normal session
            // daemon owns XIM/IBus fallback frontends.
            tracing::info!(
                "KWin Virtual Keyboard mode: using WAYLAND_SOCKET for KDE input-method-v1 only"
            );
            BackendSelection {
                wayland: true,
                ..Default::default()
            }
        } else if requested_backends.ibus_engine {
            requested_backends
        } else if requested_backends.any() {
            requested_backends
        } else {
            BackendSelection::for_session(has_wayland, has_x11, is_gnome, is_kde)
        };

        if !selected.any() {
            eprintln!("Neither WAYLAND_DISPLAY nor DISPLAY is set.");
            std::process::exit(1);
        }

        let (frontend_tx, frontend_rx) = frontend::channel();
        let stop_poll = (!forward_stop_signal(frontend_tx.clone()))
            .then_some(std::time::Duration::from_secs(1));
        let backend_count = [
            selected.xim,
            selected.ibus,
            selected.ibus_engine,
            selected.wayland,
        ]
        .into_iter()
        .filter(|selected| *selected)
        .count();

        if selected.xim {
            let engine_xim = engine.clone();
            let frontend = frontend::Frontend::new("xim", &frontend_tx);
            std::thread::spawn(move || {
                tracing::info!("X11/XIM backend started for XWayland apps");
                x11_backend::run(engine_xim, frontend);
                tracing::warn!("X11/XIM backend exited");
            });
        }

        if selected.ibus {
            let engine_ibus = engine.clone();
            let frontend = frontend::Frontend::new("ibus", &frontend_tx);
            std::thread::spawn(move || {
                tracing::info!("IBus D-Bus backend started for Chromium/CEF apps");
                tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .expect("tokio runtime")
                    .block_on(ibus_backend::run(engine_ibus, frontend));
                tracing::warn!("IBus D-Bus backend exited");
            });
        }

        tracing::info!(
            "display server: wayland={} x11={} desktop={:?} — selected backends [{}]",
            has_wayland,
            has_x11,
            std::env::var("XDG_CURRENT_DESKTOP").unwrap_or_default(),
            selected.describe(),
        );

        if !kwin_socket {
            tray::spawn_tray();
            if is_kde && has_wayland && !requested_backends.any() {
                // Give KWin's own boot launch a moment to settle first. If the
                // KWin-native Wayland IME is already running this is a no-op;
                // otherwise it configures/wakes KWin via kwriteconfig --notify
                // so rebooting into KDE Wayland works without manual Apply.
                std::thread::Builder::new()
                    .name("kde-vk-autowake".into())
                    .spawn(|| {
                        std::thread::sleep(std::time::Duration::from_secs(3));
                        if stop_requested() {
                            return;
                        }
                        let outcome =
                            keytao_app_core::ime_status::linux::ensure_kde_wayland_virtual_keyboard();
                        tracing::info!("KDE Wayland virtual keyboard check: {outcome:?}");
                    })
                    .ok();
            }
        }

        if selected.ibus_engine {
            // Run as an IBus engine connecting to the existing ibus-daemon.
            // This is the correct path for GNOME Wayland.
            tracing::info!(
                "GNOME/IBus engine mode: connecting to existing ibus-daemon. \
                 Activate via GNOME Settings → Keyboard → Input Sources → Add (Other → Chinese → KeyTao), \
                 or via ibus-setup."
            );
            let engine_ibus = engine.clone();
            let frontend = frontend::Frontend::new("ibus-engine", &frontend_tx);
            let reconnect = !requested_backends.ibus_engine;
            std::thread::spawn(move || {
                tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .expect("tokio runtime")
                    .block_on(gnome_ibus_engine::run(engine_ibus, frontend, reconnect));
                tracing::warn!("IBus engine backend exited");
            });
        }

        if selected.wayland {
            let frontend = frontend::Frontend::new("wayland", &frontend_tx);
            std::thread::spawn(move || {
                let result = if kwin_socket {
                    wayland_backend_kde::run(engine, frontend)
                } else {
                    wayland_backend::run(engine, frontend)
                };
                if let Err(e) = result {
                    tracing::warn!("Wayland backend stopped: {e}");
                }
            });
        }
        drop(frontend_tx);
        drop(startup_activity);
        if let Err(error) =
            frontend::wait_for_frontends(ready_path, frontend_rx, backend_count, stop_poll, || {
                STOP_REQUESTED.load(std::sync::atomic::Ordering::Relaxed)
            })
        {
            tracing::error!("{error}; exiting keytao-ime");
            voice::shutdown_global();
            wait_for_backend_threads(kwin_socket);
        }
        voice::shutdown_global();
        tracing::info!("keytao-ime stopping; readiness removed");
    }
}

#[cfg(target_os = "linux")]
pub(crate) fn stop_requested() -> bool {
    STOP_REQUESTED.load(std::sync::atomic::Ordering::Relaxed)
}

#[cfg(target_os = "linux")]
fn wait_for_backend_threads(kwin_socket: bool) -> ! {
    voice::shutdown_global();
    if kwin_socket {
        // This process owns only KWin's private, single-use WAYLAND_SOCKET.
        // It cannot reconnect through WAYLAND_DISPLAY, and has no IBus/XIM
        // threads to keep alive. KWin relaunches its virtual keyboard on
        // QProcess::CrashExit only, so exit(1) would leave input broken too.
        // SIGTERM produces that status without generating a core dump.
        tracing::error!(
            "KWin Wayland backend exited; terminating so KWin can launch a fresh connection"
        );
        unsafe {
            libc::signal(libc::SIGTERM, libc::SIG_DFL);
            libc::raise(libc::SIGTERM);
        }
        std::process::exit(1);
    }
    std::process::exit(1);
}

/// Directory holding the rolling daemon log.
///
/// Everything the daemon writes is derived from what the user types, so the log
/// belongs in the per-user state directory (XDG Base Directory) and not in a
/// shared `/tmp`, where any local account could read it or squat the file name.
#[cfg(target_os = "linux")]
fn log_dir() -> Option<std::path::PathBuf> {
    let base = std::env::var_os("XDG_STATE_HOME")
        .map(std::path::PathBuf::from)
        .filter(|path| path.is_absolute())
        .or_else(|| dirs::home_dir().map(|home| home.join(".local").join("state")))?;
    let dir = base.join("keytao").join("log");
    match create_private_dir(&dir) {
        Ok(()) => Some(dir),
        Err(e) => {
            eprintln!("keytao-ime: cannot create {}: {e}", dir.display());
            None
        }
    }
}

/// Create `dir` (and its parents) so that only the owner can list it.
#[cfg(target_os = "linux")]
fn create_private_dir(dir: &std::path::Path) -> std::io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};

    if let Some(parent) = dir.parent() {
        std::fs::create_dir_all(parent)?;
    }
    match std::fs::DirBuilder::new().mode(0o700).create(dir) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
            std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
        }
        Err(e) => Err(e),
    }
}

#[cfg(target_os = "linux")]
fn init_logging() {
    use tracing_subscriber::EnvFilter;

    remove_legacy_tmp_logs();
    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
    let appender = log_dir().and_then(|dir| {
        tracing_appender::rolling::RollingFileAppender::builder()
            .rotation(tracing_appender::rolling::Rotation::DAILY)
            .filename_prefix(LOG_PREFIX)
            .latest_symlink(LOG_PREFIX)
            .max_log_files(LOG_RETENTION_DAYS)
            .build(&dir)
            .map_err(|e| eprintln!("keytao-ime: cannot open log in {}: {e}", dir.display()))
            .ok()
    });

    // A log the daemon cannot open must never keep the input method from
    // starting; stderr is picked up by the session journal.
    match appender {
        Some(appender) => tracing_subscriber::fmt()
            .with_writer(appender)
            .with_env_filter(filter)
            .init(),
        None => tracing_subscriber::fmt()
            .with_writer(std::io::stderr)
            .with_env_filter(filter)
            .init(),
    }
}

/// Drop the world-readable logs older versions left in `/tmp`.
#[cfg(target_os = "linux")]
fn remove_legacy_tmp_logs() {
    let Ok(entries) = std::fs::read_dir(LEGACY_LOG_DIR) else {
        return;
    };
    let rotated_prefix = format!("{LOG_PREFIX}.");
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if name == LOG_PREFIX || name.starts_with(&rotated_prefix) {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

#[cfg(target_os = "linux")]
struct DuplicateInstance {
    pid: Option<u32>,
}

#[cfg(target_os = "linux")]
fn notify_duplicate_instance(detail: &str) {
    tracing::warn!("Another keytao-ime daemon is already running ({detail}); skipping duplicate launch");
    eprintln!(
        "keytao-ime: KeyTao 输入法已在运行（{detail}），已跳过重复启动。"
    );
}

#[cfg(target_os = "linux")]
fn acquire_single_instance_lock(
    lock_path: &std::path::Path,
) -> Result<std::fs::File, DuplicateInstance> {
    use std::io::{Read, Seek, SeekFrom, Write};
    use std::os::fd::AsRawFd;

    let mut file = match std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(lock_path)
    {
        Ok(file) => file,
        Err(error) => {
            tracing::warn!(
                "cannot open single-instance lock {}: {error}; continuing without flock",
                lock_path.display()
            );
            // Fall back to /dev/null handle so D-Bus check still runs.
            return Ok(std::fs::File::open("/dev/null").expect("/dev/null"));
        }
    };

    let ret = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    if ret != 0 {
        let err = std::io::Error::last_os_error();
        if err.raw_os_error() == Some(libc::EWOULDBLOCK) {
            let mut buf = String::new();
            let _ = file.seek(SeekFrom::Start(0));
            let _ = file.read_to_string(&mut buf);
            let pid = buf.trim().parse::<u32>().ok().filter(|p| *p > 0);
            return Err(DuplicateInstance { pid });
        }
        tracing::warn!("flock {} failed ({err}); continuing", lock_path.display());
        return Ok(file);
    }

    let _ = file.set_len(0);
    let _ = file.seek(SeekFrom::Start(0));
    let _ = writeln!(file, "{}", std::process::id());
    let _ = file.flush();
    Ok(file)
}

#[cfg(target_os = "linux")]
enum DbusInstanceOutcome {
    Primary,
    AlreadyOwned(String),
    BusUnavailable(String),
}

#[cfg(target_os = "linux")]
async fn claim_dbus_single_instance() -> DbusInstanceOutcome {
    use zbus::fdo::DBusProxy;
    use zbus::Connection;
    let conn = match Connection::session().await {
        Ok(conn) => conn,
        Err(error) => return DbusInstanceOutcome::BusUnavailable(error.to_string()),
    };
    let dbus_proxy = match DBusProxy::new(&conn).await {
        Ok(proxy) => proxy,
        Err(error) => return DbusInstanceOutcome::BusUnavailable(error.to_string()),
    };
    let name = "org.xkinput.keytao.ime.Daemon";
    let bus_name: zbus::names::WellKnownName<'_> = match name.try_into() {
        Ok(bus_name) => bus_name,
        Err(error) => return DbusInstanceOutcome::BusUnavailable(error.to_string()),
    };

    let reply = match dbus_proxy
        .request_name(
            bus_name.clone(),
            zbus::fdo::RequestNameFlags::DoNotQueue.into(),
        )
        .await
    {
        Ok(reply) => reply,
        Err(error) => return DbusInstanceOutcome::BusUnavailable(error.to_string()),
    };

    match reply {
        zbus::fdo::RequestNameReply::PrimaryOwner => {
            Box::leak(Box::new(conn));
            tracing::info!("Claimed D-Bus name {name} successfully.");
            DbusInstanceOutcome::Primary
        }
        other => {
            let owner = dbus_proxy
                .get_name_owner(zbus::names::BusName::WellKnown(bus_name))
                .await
                .map(|owner| owner.to_string())
                .unwrap_or_else(|_| format!("{other:?}"));
            DbusInstanceOutcome::AlreadyOwned(owner)
        }
    }
}

#[cfg(test)]
mod version_tests {
    use super::format_version;

    #[test]
    fn version_output_prints_loaded_librime_or_unknown() {
        let pkg = env!("CARGO_PKG_VERSION");
        assert_eq!(
            format_version(Some("1.19.0")),
            format!("keytao-ime {pkg}\nlibrime 1.19.0")
        );
        assert_eq!(
            format_version(Some(" 1.19.0\n")),
            format!("keytao-ime {pkg}\nlibrime 1.19.0")
        );
        for missing in [None, Some(""), Some("   ")] {
            assert_eq!(
                format_version(missing),
                format!("keytao-ime {pkg}\nlibrime unknown")
            );
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn runtime_librime_version_reads_loaded_library() {
        let version = super::runtime_librime_version()
            .expect("loaded librime must report a version before setup");
        assert!(!version.trim().is_empty());
        assert_eq!(
            format_version(Some(&version)),
            format!(
                "keytao-ime {}\nlibrime {}",
                env!("CARGO_PKG_VERSION"),
                version.trim()
            )
        );
    }
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    #[test]
    fn a_stopped_non_kwin_backend_exits_nonzero() {
        use std::process::{Command, Stdio};
        use std::time::{Duration, Instant};

        const CHILD: &str = "KEYTAO_TEST_NO_FRONTEND_CHILD";
        if std::env::var_os(CHILD).is_some() {
            super::wait_for_backend_threads(false);
        }
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "tests::a_stopped_non_kwin_backend_exits_nonzero"])
            .env(CHILD, "1")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            if let Some(status) = child.try_wait().unwrap() {
                assert_eq!(status.code(), Some(1));
                break;
            }
            if Instant::now() >= deadline {
                child.kill().unwrap();
                child.wait().unwrap();
                panic!("all input backends stopped but the daemon kept running");
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    #[test]
    fn a_stopped_kwin_backend_exits_by_signal_for_compositor_recovery() {
        use std::os::unix::process::ExitStatusExt;
        use std::process::{Command, Stdio};
        use std::time::{Duration, Instant};

        const CHILD: &str = "KEYTAO_TEST_KWIN_DISCONNECT_CHILD";
        if std::env::var_os(CHILD).is_some() {
            super::wait_for_backend_threads(true);
        }
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "tests::a_stopped_kwin_backend_exits_by_signal_for_compositor_recovery",
            ])
            .env(CHILD, "1")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            if let Some(status) = child.try_wait().unwrap() {
                assert_eq!(
                    status.signal(),
                    Some(libc::SIGTERM),
                    "KWin restarts CrashExit, not a normal exit"
                );
                assert!(!status.core_dumped());
                break;
            }
            if Instant::now() >= deadline {
                child.kill().unwrap();
                child.wait().unwrap();
                panic!("KWin's input backend stopped but the process kept waiting forever");
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}
