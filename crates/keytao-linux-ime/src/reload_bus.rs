//! Fan-out when the input engine reloads, changes enabled state, or receives a
//! cloud prediction, plus the single `inotify` + request-file channel for
//! tray-menu voice toggle clicks across every backend and process.
//!
//! `ImeRuntimeSession` rebuilds its engine lazily, so a backend that is idle
//! when the App finishes a deployment keeps showing whatever the old
//! dictionaries produced — a client-side preedit that will never be updated
//! again and a candidate list from the previous build.  Every backend
//! subscribes to this bus and tears that UI down as soon as a reload lands.
//!
//! Reload/prediction signals use `eventfd` (and `tokio::sync::watch` for async
//! D-Bus backends). Tray-menu voice clicks write only the atomic request file
//! in `$XDG_RUNTIME_DIR/keytao-voice/request`, and every backend watches its
//! own `inotify` descriptor (`AsyncFd` for async backends) so idle backends
//! sleep at 0 % CPU without timers.

use crate::voice_wiring::{
    boottime_millis, claim_voice_menu_request_in, classify_poll_revents, ensure_private_voice_dir,
    parse_inotify_voice_events, publish_voice_menu_request_in, InotifyVoiceEvents, PollFdStatus,
    VOICE_MENU_REQUEST_FILE,
};
use std::{
    os::fd::{AsFd, AsRawFd, BorrowedFd, FromRawFd, OwnedFd, RawFd},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Mutex, MutexGuard, OnceLock,
    },
};
use tokio::sync::watch;

static SUBSCRIBERS: Mutex<Vec<RawFd>> = Mutex::new(Vec::new());
static ASYNC_SUBSCRIBERS: OnceLock<watch::Sender<()>> = OnceLock::new();
static PREDICTION_SUBSCRIBERS: Mutex<Vec<RawFd>> = Mutex::new(Vec::new());
static PREDICTION_ASYNC_SUBSCRIBERS: OnceLock<watch::Sender<()>> = OnceLock::new();
static ENGINE_ENABLED: AtomicBool = AtomicBool::new(true);

#[cfg(test)]
static TEST_RUNTIME_DIR: Mutex<Option<PathBuf>> = Mutex::new(None);
#[cfg(test)]
static TEST_VOICE_MENU_LOCK: Mutex<()> = Mutex::new(());

#[cfg(test)]
pub(crate) struct TestVoiceMenuGuard {
    _lock: std::sync::MutexGuard<'static, ()>,
}

#[cfg(test)]
impl Drop for TestVoiceMenuGuard {
    fn drop(&mut self) {
        *TEST_RUNTIME_DIR
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = None;
    }
}

#[cfg(test)]
pub(crate) fn install_test_voice_menu_runtime_dir(dir: PathBuf) -> TestVoiceMenuGuard {
    let lock = TEST_VOICE_MENU_LOCK
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    *TEST_RUNTIME_DIR
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(dir);
    TestVoiceMenuGuard { _lock: lock }
}

fn effective_runtime_dir() -> Option<PathBuf> {
    #[cfg(test)]
    if let Some(dir) = TEST_RUNTIME_DIR
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone()
    {
        return Some(dir);
    }
    dirs::runtime_dir()
}

pub fn engine_enabled() -> bool {
    ENGINE_ENABLED.load(Ordering::Acquire)
}

pub fn set_engine_enabled(enabled: bool) {
    ENGINE_ENABLED.store(enabled, Ordering::Release);
}

/// IBus already runs inside Tokio and can await reloads without one fd per context.
pub fn subscribe_async() -> watch::Receiver<()> {
    ASYNC_SUBSCRIBERS
        .get_or_init(|| watch::channel(()).0)
        .subscribe()
}

pub fn subscribe_prediction_async() -> watch::Receiver<()> {
    PREDICTION_ASYNC_SUBSCRIBERS
        .get_or_init(|| watch::channel(()).0)
        .subscribe()
}

fn subscribers() -> MutexGuard<'static, Vec<RawFd>> {
    SUBSCRIBERS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

fn prediction_subscribers() -> MutexGuard<'static, Vec<RawFd>> {
    PREDICTION_SUBSCRIBERS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

#[derive(Clone, Copy)]
enum SignalKind {
    Reload,
    Prediction,
}

/// A pollable handle that becomes readable once librime has been reloaded or a
/// background cloud prediction arrives.
pub struct ReloadSignal {
    fd: OwnedFd,
    kind: SignalKind,
}

impl ReloadSignal {
    /// Poll this alongside the backend's protocol socket.
    pub fn as_raw_fd(&self) -> RawFd {
        self.fd.as_raw_fd()
    }

    /// Consume every pending notification; `true` when at least one signal
    /// happened since the last call.
    pub fn take(&self) -> bool {
        let mut counter = 0u64;
        let read = unsafe {
            libc::read(
                self.fd.as_raw_fd(),
                std::ptr::addr_of_mut!(counter).cast(),
                std::mem::size_of::<u64>(),
            )
        };
        read == std::mem::size_of::<u64>() as isize && counter > 0
    }
}

impl Drop for ReloadSignal {
    fn drop(&mut self) {
        // Deregister before the descriptor closes, otherwise a later `notify`
        // could write into whatever reused the number.
        let fd = self.fd.as_raw_fd();
        match self.kind {
            SignalKind::Reload => subscribers().retain(|&registered| registered != fd),
            SignalKind::Prediction => {
                prediction_subscribers().retain(|&registered| registered != fd);
            }
        }
    }
}

fn subscribe_to(kind: SignalKind) -> Option<ReloadSignal> {
    let fd = unsafe { libc::eventfd(0, libc::EFD_CLOEXEC | libc::EFD_NONBLOCK) };
    if fd < 0 {
        tracing::warn!(
            "reload bus: eventfd failed: {}",
            std::io::Error::last_os_error()
        );
        return None;
    }
    match kind {
        SignalKind::Reload => subscribers().push(fd),
        SignalKind::Prediction => prediction_subscribers().push(fd),
    }
    // SAFETY: `eventfd` just handed us an owned descriptor.
    Some(ReloadSignal {
        fd: unsafe { OwnedFd::from_raw_fd(fd) },
        kind,
    })
}

/// Register for reload notifications.  `None` when the eventfd cannot be
/// created, in which case the backend simply keeps its lazy-refresh behaviour.
pub fn subscribe() -> Option<ReloadSignal> {
    subscribe_to(SignalKind::Reload)
}

/// Register for async cloud prediction notifications.
pub fn subscribe_prediction() -> Option<ReloadSignal> {
    subscribe_to(SignalKind::Prediction)
}

fn wake_fds(fds: &[RawFd]) {
    let value: u64 = 1;
    for fd in fds.iter() {
        let written = unsafe {
            libc::write(
                *fd,
                std::ptr::addr_of!(value).cast(),
                std::mem::size_of::<u64>(),
            )
        };
        if written != std::mem::size_of::<u64>() as isize {
            tracing::warn!(
                "reload bus: failed to notify subscriber: {}",
                std::io::Error::last_os_error()
            );
        }
    }
}

/// Wake every subscriber.  Called from the reload watcher thread.
pub fn notify() {
    if let Some(sender) = ASYNC_SUBSCRIBERS.get() {
        sender.send_replace(());
    }
    wake_fds(&subscribers());
}

/// Wake every prediction subscriber when cloud candidates arrive asynchronously.
pub fn notify_prediction() {
    if let Some(sender) = PREDICTION_ASYNC_SUBSCRIBERS.get() {
        sender.send_replace(());
    }
    wake_fds(&prediction_subscribers());
}

/// Publish a tray-menu voice toggle request file (`$XDG_RUNTIME_DIR/keytao-voice/request`).
/// When the file cannot be written, logs one warning and does nothing else.
pub fn request_voice_toggle() {
    let Some(dir) = effective_runtime_dir() else {
        tracing::warn!("voice menu request: XDG_RUNTIME_DIR is unavailable");
        return;
    };
    if let Err(error) = publish_voice_menu_request_in(&dir, boottime_millis()) {
        tracing::warn!(%error, "voice menu request: failed to publish runtime token");
    }
}

/// Atomically claim the pending tray-menu voice toggle request if one exists
/// and its `CLOCK_BOOTTIME` click timestamp is valid. Returns `Some(clicked_at_ms)`
/// for at most one backend across all threads and processes.
pub fn claim_voice_toggle_request() -> Option<u64> {
    let dir = effective_runtime_dir()?;
    claim_voice_menu_request_in(&dir, boottime_millis())
}

/// Pollable `inotify` descriptor watching `XDG_RUNTIME_DIR/keytao-voice` for
/// tray-menu voice clicks across every backend and process.
pub struct VoiceSignal {
    fd: OwnedFd,
}

impl AsRawFd for VoiceSignal {
    fn as_raw_fd(&self) -> RawFd {
        self.fd.as_raw_fd()
    }
}

impl AsFd for VoiceSignal {
    fn as_fd(&self) -> BorrowedFd<'_> {
        self.fd.as_fd()
    }
}

impl VoiceSignal {
    /// Drain queued `inotify` events: only `IN_MOVED_TO` counts as a click;
    /// `IN_IGNORED` signals that the watched directory was removed.
    pub fn take(&self) -> InotifyVoiceEvents {
        let mut buf = [0u8; 4096];
        let mut out = InotifyVoiceEvents::default();
        loop {
            let read = unsafe {
                libc::read(
                    self.fd.as_raw_fd(),
                    buf.as_mut_ptr().cast(),
                    buf.len(),
                )
            };
            if read > 0 {
                let ev = parse_inotify_voice_events(&buf[..read as usize]);
                out.clicked |= ev.clicked;
                out.ignored |= ev.ignored;
                continue;
            }
            if read < 0 {
                let err = std::io::Error::last_os_error();
                if err.kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
            }
            break;
        }
        out
    }
}

fn subscribe_voice_signal() -> Option<(VoiceSignal, bool)> {
    let dir = effective_runtime_dir()?;
    subscribe_voice_signal_in(&dir)
}

fn subscribe_voice_signal_in(base_dir: &Path) -> Option<(VoiceSignal, bool)> {
    use std::os::unix::ffi::OsStrExt;

    let watch_dir = match ensure_private_voice_dir(base_dir) {
        Ok(dir) => dir,
        Err(error) => {
            tracing::warn!(%error, "voice menu watch: cannot prepare private runtime dir");
            return None;
        }
    };
    let c_path = std::ffi::CString::new(watch_dir.as_os_str().as_bytes()).ok()?;
    let raw = unsafe { libc::inotify_init1(libc::IN_CLOEXEC | libc::IN_NONBLOCK) };
    if raw < 0 {
        tracing::warn!(
            "voice menu watch: inotify_init1 failed: {}",
            std::io::Error::last_os_error()
        );
        return None;
    }
    let fd = unsafe { OwnedFd::from_raw_fd(raw) };
    // Watch IN_MOVED_TO only: publish renames into `keytao-voice/request`,
    // whereas claim renames out (IN_MOVED_FROM), avoiding spurious wakeups.
    if unsafe { libc::inotify_add_watch(fd.as_raw_fd(), c_path.as_ptr(), libc::IN_MOVED_TO) } < 0 {
        tracing::warn!(
            "voice menu watch: inotify_add_watch failed: {}",
            std::io::Error::last_os_error()
        );
        return None;
    }
    let existing = watch_dir.join(VOICE_MENU_REQUEST_FILE).exists();
    Some((VoiceSignal { fd }, existing))
}

fn rearm_voice_signal_once(rearmed: &mut bool) -> Option<VoiceSignal> {
    if std::mem::replace(rearmed, true) {
        tracing::warn!("voice menu watch: inotify watch ignored again, disabling");
        return None;
    }
    subscribe_voice_signal().map(|(sig, _)| sig)
}

/// Sync `poll()` watcher for tray-menu voice clicks (wlroots, KDE, X11).
pub struct VoiceSignalWatcher {
    signal: Option<VoiceSignal>,
    rearmed: bool,
}

impl VoiceSignalWatcher {
    /// Subscribe to voice clicks. Returns `(watcher, request_already_present)`.
    pub fn new() -> (Self, bool) {
        let (signal, existing) = subscribe_voice_signal()
            .map_or((None, false), |(sig, existing)| (Some(sig), existing));
        (Self { signal, rearmed: false }, existing)
    }

    pub fn fd(&self) -> Option<RawFd> {
        self.signal.as_ref().map(AsRawFd::as_raw_fd)
    }

    /// Handle `pollfd.revents`: read only when `POLLIN` is set; on
    /// `POLLERR | POLLHUP | POLLNVAL` log once and drop the descriptor; on
    /// `IN_IGNORED` drop and subscribe again once.
    pub fn handle_revents(&mut self, revents: libc::c_short) -> bool {
        match classify_poll_revents(revents) {
            PollFdStatus::Idle => false,
            PollFdStatus::Error => {
                tracing::warn!(revents, "voice menu watch: descriptor error, disabling");
                self.signal = None;
                false
            }
            PollFdStatus::Readable => {
                let Some(sig) = &self.signal else {
                    return false;
                };
                let ev = sig.take();
                if ev.ignored {
                    self.signal = None;
                    self.signal = rearm_voice_signal_once(&mut self.rearmed);
                }
                ev.clicked
            }
        }
    }
}

/// Async `tokio::io::unix::AsyncFd` watcher for tray-menu voice clicks
/// (IBus shim and GNOME IBus engine, including standalone `--ibus-engine`).
pub struct AsyncVoiceWatcher {
    fd: Option<tokio::io::unix::AsyncFd<VoiceSignal>>,
    rearmed: bool,
}

impl AsyncVoiceWatcher {
    fn wrap(sig: VoiceSignal) -> Option<tokio::io::unix::AsyncFd<VoiceSignal>> {
        // SAFETY: `VoiceSignal` owns its `OwnedFd` exclusively and keeps it valid
        // until the `AsyncFd<VoiceSignal>` itself is dropped.
        unsafe {
            tokio::io::unix::AsyncFd::register_with_interest(sig, tokio::io::Interest::READABLE)
        }
        .map_err(|error| tracing::warn!(%error, "voice menu watch: AsyncFd init failed"))
        .ok()
    }

    pub fn new() -> (Self, bool) {
        let (signal, existing) = subscribe_voice_signal()
            .map_or((None, false), |(sig, existing)| (Some(sig), existing));
        (
            Self {
                fd: signal.and_then(Self::wrap),
                rearmed: false,
            },
            existing,
        )
    }

    /// Wait for the next `IN_MOVED_TO` click event. If the descriptor is absent
    /// or encounters an error, drops it and sleeps forever at 0 % CPU.
    pub async fn next_click(&mut self) {
        loop {
            let Some(async_fd) = &self.fd else {
                std::future::pending::<()>().await;
                unreachable!();
            };
            let Ok(mut guard) = async_fd.readable().await else {
                tracing::warn!("voice menu async watch: descriptor error, disabling");
                self.fd = None;
                continue;
            };
            let ready = guard.ready();
            if ready.is_error() || ready.is_read_closed() {
                tracing::warn!(?ready, "voice menu async watch: descriptor error, disabling");
                drop(guard);
                self.fd = None;
                continue;
            }
            let ev = guard.get_inner().take();
            guard.clear_ready();
            drop(guard);
            if ev.ignored {
                self.fd = None;
                self.fd = rearm_voice_signal_once(&mut self.rearmed).and_then(Self::wrap);
            }
            if ev.clicked {
                return;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{
        claim_voice_toggle_request, install_test_voice_menu_runtime_dir, notify,
        request_voice_toggle, subscribe, subscribe_async, AsyncVoiceWatcher, VoiceSignalWatcher,
    };
    use crate::voice_wiring::{INOTIFY_IGNORED, INOTIFY_MOVED_TO, VOICE_MENU_REQUEST_DIR};
    use std::time::Duration;

    #[test]
    fn inotify_abi_constants_match_linux_libc() {
        assert_eq!(std::mem::size_of::<libc::inotify_event>(), 16);
        assert_eq!(INOTIFY_MOVED_TO, libc::IN_MOVED_TO);
        assert_eq!(INOTIFY_IGNORED, libc::IN_IGNORED);
    }

    #[tokio::test]
    async fn reload_wakes_polling_and_dbus_frontends() {
        let polling = subscribe().expect("eventfd");
        let mut dbus = subscribe_async();
        assert!(!polling.take());
        assert!(!dbus.has_changed().unwrap());

        notify();
        assert!(polling.take());
        assert!(!polling.take());
        tokio::time::timeout(Duration::from_secs(1), dbus.changed())
            .await
            .expect("reload notification")
            .expect("open reload bus");
        assert!(!dbus.has_changed().unwrap());
    }

    #[tokio::test]
    async fn single_inotify_channel_wakes_sync_and_async_backends_and_claims_once() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-reload-bus-voice-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let _guard = install_test_voice_menu_runtime_dir(dir.clone());

        let (mut sync_watcher, existing_sync) = VoiceSignalWatcher::new();
        let (mut async_watcher, existing_async) = AsyncVoiceWatcher::new();
        assert!(!existing_sync);
        assert!(!existing_async);
        assert!(sync_watcher.fd().is_some());
        assert!(claim_voice_toggle_request().is_none());

        request_voice_toggle();
        assert!(sync_watcher.handle_revents(libc::POLLIN));
        assert!(!sync_watcher.handle_revents(0));
        tokio::time::timeout(Duration::from_secs(1), async_watcher.next_click())
            .await
            .expect("async inotify watcher must wake on publish");

        // Exactly one backend claims the click.
        assert!(claim_voice_toggle_request().is_some());
        assert!(claim_voice_toggle_request().is_none());
        // Claiming moves the file out (IN_MOVED_FROM), never re-waking IN_MOVED_TO.
        assert!(!sync_watcher.handle_revents(libc::POLLIN));

        // S3: removing the watched dir sends IN_IGNORED -> re-arms once and receives next click.
        std::fs::remove_dir(dir.join(VOICE_MENU_REQUEST_DIR)).unwrap();
        assert!(!sync_watcher.handle_revents(libc::POLLIN));
        assert!(sync_watcher.fd().is_some(), "watcher must re-arm once on IN_IGNORED");
        request_voice_toggle();
        assert!(sync_watcher.handle_revents(libc::POLLIN));
        assert!(claim_voice_toggle_request().is_some());

        // L6: POLLERR / POLLNVAL drops the descriptor cleanly.
        assert!(!sync_watcher.handle_revents(libc::POLLERR));
        assert!(sync_watcher.fd().is_none());

        let _ = std::fs::remove_dir_all(&dir);
    }
}
