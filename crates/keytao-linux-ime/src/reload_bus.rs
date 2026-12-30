//! Fan-out when the input engine reloads, changes enabled state, receives a
//! cloud prediction, or receives a tray-menu voice toggle click.
//!
//! `ImeRuntimeSession` rebuilds its engine lazily, so a backend that is idle
//! when the App finishes a deployment keeps showing whatever the old
//! dictionaries produced — a client-side preedit that will never be updated
//! again and a candidate list from the previous build.  Every backend
//! subscribes to this bus and tears that UI down as soon as a reload lands.
//!
//! Signals use `eventfd` (and `tokio::sync::watch` for async D-Bus backends)
//! plus an `inotify` fd for cross-process KWin tray clicks so idle backends
//! sleep at 0 % CPU without timers.

use crate::voice_wiring::{
    claim_voice_menu_request_in, ensure_private_voice_dir, monotonic_millis,
    publish_voice_menu_request_in, VOICE_MENU_REQUEST_FILE, VOICE_MENU_REQUEST_TTL,
};
use std::{
    os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Mutex, MutexGuard, OnceLock,
    },
};
use tokio::sync::watch;

static SUBSCRIBERS: Mutex<Vec<RawFd>> = Mutex::new(Vec::new());
static ASYNC_SUBSCRIBERS: OnceLock<watch::Sender<()>> = OnceLock::new();
static PREDICTION_SUBSCRIBERS: Mutex<Vec<RawFd>> = Mutex::new(Vec::new());
static PREDICTION_ASYNC_SUBSCRIBERS: OnceLock<watch::Sender<()>> = OnceLock::new();
static VOICE_TOGGLE_SUBSCRIBERS: Mutex<Vec<RawFd>> = Mutex::new(Vec::new());
static VOICE_TOGGLE_ASYNC_SUBSCRIBERS: OnceLock<watch::Sender<()>> = OnceLock::new();
static ENGINE_ENABLED: AtomicBool = AtomicBool::new(true);

/// Non-zero when a tray click (in-process or cross-process via inotify) may be
/// waiting to be claimed. Keeps idle focus transitions at zero syscalls.
static VOICE_HINT_GEN: AtomicU64 = AtomicU64::new(0);
static NEXT_VOICE_HINT_GEN: AtomicU64 = AtomicU64::new(1);
/// In-process fallback when `XDG_RUNTIME_DIR` is unavailable or unwritable.
static FALLBACK_VOICE_DEADLINE_MS: Mutex<Option<u64>> = Mutex::new(None);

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
        VOICE_HINT_GEN.store(0, Ordering::Release);
        *FALLBACK_VOICE_DEADLINE_MS
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = None;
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
    VOICE_HINT_GEN.store(0, Ordering::Release);
    *FALLBACK_VOICE_DEADLINE_MS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner) = None;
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

pub fn subscribe_voice_toggle_async() -> watch::Receiver<()> {
    VOICE_TOGGLE_ASYNC_SUBSCRIBERS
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

fn voice_toggle_subscribers() -> MutexGuard<'static, Vec<RawFd>> {
    VOICE_TOGGLE_SUBSCRIBERS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

#[derive(Clone, Copy)]
enum SignalKind {
    Reload,
    Prediction,
    VoiceToggle,
}

/// A pollable handle that becomes readable once librime has been reloaded,
/// a background cloud prediction arrives, or the tray voice entry is clicked.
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
            SignalKind::VoiceToggle => {
                voice_toggle_subscribers().retain(|&registered| registered != fd);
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
        SignalKind::VoiceToggle => voice_toggle_subscribers().push(fd),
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

/// Register for tray-menu voice toggle notifications.
pub fn subscribe_voice_toggle() -> Option<ReloadSignal> {
    subscribe_to(SignalKind::VoiceToggle)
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

fn bump_voice_hint() {
    let gen = NEXT_VOICE_HINT_GEN.fetch_add(1, Ordering::Relaxed).max(1);
    VOICE_HINT_GEN.store(gen, Ordering::Release);
}

fn notify_voice_toggle() {
    if let Some(sender) = VOICE_TOGGLE_ASYNC_SUBSCRIBERS.get() {
        sender.send_replace(());
    }
    wake_fds(&voice_toggle_subscribers());
}

/// Record a tray-menu voice toggle request (valid for 3 s, claimable by
/// exactly one backend across all threads and KWin's sibling process) and wake
/// sleeping backends immediately.
pub fn request_voice_toggle() {
    let now_ms = monotonic_millis();
    let published_to_file = effective_runtime_dir().is_some_and(|dir| {
        match publish_voice_menu_request_in(&dir, now_ms) {
            Ok(_) => true,
            Err(error) => {
                tracing::warn!(%error, "voice menu request: failed to publish runtime token");
                false
            }
        }
    });
    if !published_to_file {
        let deadline = now_ms.saturating_add(VOICE_MENU_REQUEST_TTL.as_millis() as u64);
        *FALLBACK_VOICE_DEADLINE_MS
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(deadline);
    }
    bump_voice_hint();
    notify_voice_toggle();
}

/// Note that an external process (the tray daemon) published a voice toggle
/// request into `XDG_RUNTIME_DIR/keytao-voice`.
pub fn note_cross_process_voice_toggle() {
    bump_voice_hint();
}

/// Atomically claim a pending tray-menu voice toggle request if one is active
/// and within its 3-second window. Returns `true` for at most one backend
/// across all threads and processes.
pub fn claim_voice_toggle_request() -> bool {
    let seen = VOICE_HINT_GEN.load(Ordering::Acquire);
    if seen == 0 {
        return false;
    }
    let now_ms = monotonic_millis();
    let claimed = if let Some(deadline) = FALLBACK_VOICE_DEADLINE_MS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take()
    {
        now_ms <= deadline
    } else if let Some(dir) = effective_runtime_dir() {
        claim_voice_menu_request_in(&dir, now_ms)
    } else {
        false
    };
    let _ = VOICE_HINT_GEN.compare_exchange(seen, 0, Ordering::AcqRel, Ordering::Acquire);
    claimed
}

/// Pollable `inotify` descriptor watching `XDG_RUNTIME_DIR/keytao-voice` for
/// cross-process tray clicks (used by KWin's separate `WAYLAND_SOCKET` process).
pub struct CrossProcessVoiceSignal {
    fd: OwnedFd,
}

impl CrossProcessVoiceSignal {
    pub fn as_raw_fd(&self) -> RawFd {
        self.fd.as_raw_fd()
    }

    /// Drain queued `inotify` events; returns `true` when at least one request
    /// arrived since the last call.
    pub fn take(&self) -> bool {
        let mut buf = [0u8; 4096];
        let mut saw_event = false;
        loop {
            let read = unsafe {
                libc::read(
                    self.fd.as_raw_fd(),
                    buf.as_mut_ptr().cast(),
                    buf.len(),
                )
            };
            if read > 0 {
                saw_event = true;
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
        if saw_event {
            note_cross_process_voice_toggle();
        }
        saw_event
    }
}

pub fn subscribe_voice_toggle_cross_process() -> Option<CrossProcessVoiceSignal> {
    let dir = effective_runtime_dir()?;
    subscribe_voice_toggle_cross_process_in(&dir)
}

fn subscribe_voice_toggle_cross_process_in(base_dir: &Path) -> Option<CrossProcessVoiceSignal> {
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
    // Only watch IN_MOVED_TO: publish renames into `keytao-voice/request`,
    // whereas claim renames out of the directory (IN_MOVED_FROM), avoiding
    // spurious wakeups when a sibling claims the request.
    if unsafe { libc::inotify_add_watch(fd.as_raw_fd(), c_path.as_ptr(), libc::IN_MOVED_TO) } < 0 {
        tracing::warn!(
            "voice menu watch: inotify_add_watch failed: {}",
            std::io::Error::last_os_error()
        );
        return None;
    }
    if watch_dir.join(VOICE_MENU_REQUEST_FILE).exists() {
        note_cross_process_voice_toggle();
    }
    Some(CrossProcessVoiceSignal { fd })
}

#[cfg(test)]
mod tests {
    use super::{
        claim_voice_toggle_request, install_test_voice_menu_runtime_dir, notify,
        request_voice_toggle, subscribe, subscribe_async, subscribe_voice_toggle,
        subscribe_voice_toggle_async, subscribe_voice_toggle_cross_process,
    };
    use std::time::Duration;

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
    async fn voice_toggle_request_wakes_in_process_and_cross_process_and_claims_once() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-reload-bus-voice-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let _guard = install_test_voice_menu_runtime_dir(dir.clone());

        let polling = subscribe_voice_toggle().expect("voice eventfd");
        let mut dbus = subscribe_voice_toggle_async();
        let cross = subscribe_voice_toggle_cross_process().expect("voice inotify");
        assert!(!polling.take());
        assert!(!dbus.has_changed().unwrap());
        assert!(!cross.take());
        assert!(!claim_voice_toggle_request());

        request_voice_toggle();
        assert!(polling.take());
        assert!(!polling.take());
        tokio::time::timeout(Duration::from_secs(1), dbus.changed())
            .await
            .expect("voice toggle notification")
            .expect("open voice toggle bus");
        assert!(cross.take(), "cross-process inotify must wake on publish");
        assert!(!cross.take());

        // Exactly one backend claims the click.
        assert!(claim_voice_toggle_request());
        assert!(!claim_voice_toggle_request());
        // Claiming moves the file out (IN_MOVED_FROM), never re-waking IN_MOVED_TO.
        assert!(!cross.take());

        let _ = std::fs::remove_dir_all(&dir);
    }
}
