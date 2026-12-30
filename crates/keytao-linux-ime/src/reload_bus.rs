//! Fan-out when the input engine reloads or changes enabled state, plus the
//! `inotify` + request-file channel for tray-menu voice clicks.
//!
//! `ImeRuntimeSession` rebuilds its engine lazily, so a backend that is idle
//! when the App finishes a deployment keeps showing whatever the old
//! dictionaries produced — a client-side preedit that will never be updated
//! again and a candidate list from the previous build.  Every backend
//! subscribes to this bus and tears that UI down as soon as a reload lands.
//!
//! The signal is an `eventfd` so a backend can poll it next to its protocol
//! socket instead of waking up on a timer.

use crate::voice_wiring::{
    boottime_millis, claim_voice_menu_request_in, publish_voice_menu_request_in,
    VOICE_MENU_REQUEST_DIR, VOICE_MENU_REQUEST_FILE,
};
use std::{
    os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
    path::PathBuf,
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
pub(crate) use tests::install_test_voice_menu_runtime_dir;

fn effective_runtime_dir() -> Option<PathBuf> {
    #[cfg(test)]
    if let Some(dir) = tests::test_runtime_dir() {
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

/// A pollable handle that becomes readable once librime has been reloaded
/// or a background cloud prediction arrives.
pub struct ReloadSignal {
    fd: OwnedFd,
    prediction: bool,
}

impl ReloadSignal {
    /// Poll this alongside the backend's protocol socket.
    pub fn as_raw_fd(&self) -> RawFd {
        self.fd.as_raw_fd()
    }

    /// Consume every pending notification; `true` when at least one reload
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
        if self.prediction {
            prediction_subscribers().retain(|&registered| registered != fd);
        } else {
            subscribers().retain(|&registered| registered != fd);
        }
    }
}

fn subscribe_to(prediction: bool) -> Option<ReloadSignal> {
    let fd = unsafe { libc::eventfd(0, libc::EFD_CLOEXEC | libc::EFD_NONBLOCK) };
    if fd < 0 {
        tracing::warn!(
            "reload bus: eventfd failed: {}",
            std::io::Error::last_os_error()
        );
        return None;
    }
    if prediction {
        prediction_subscribers().push(fd);
    } else {
        subscribers().push(fd);
    }
    // SAFETY: `eventfd` just handed us an owned descriptor.
    Some(ReloadSignal {
        fd: unsafe { OwnedFd::from_raw_fd(fd) },
        prediction,
    })
}

/// Register for reload notifications.  `None` when the eventfd cannot be
/// created, in which case the backend simply keeps its lazy-refresh behaviour.
pub fn subscribe() -> Option<ReloadSignal> {
    subscribe_to(false)
}

/// Register for async cloud prediction notifications.
pub fn subscribe_prediction() -> Option<ReloadSignal> {
    subscribe_to(true)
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

/// Publish `$XDG_RUNTIME_DIR/keytao-voice/request`; logs one warning on failure.
pub fn request_voice_toggle() {
    let Some(dir) = effective_runtime_dir() else {
        tracing::warn!("voice menu request: XDG_RUNTIME_DIR is unavailable");
        return;
    };
    if let Err(error) = publish_voice_menu_request_in(&dir, boottime_millis()) {
        tracing::warn!(%error, "voice menu request: failed to publish runtime token");
    }
}

/// Atomically claim the pending voice-menu request if valid (<= 3 s).
pub fn claim_voice_toggle_request() -> Option<u64> {
    claim_voice_menu_request_in(&effective_runtime_dir()?, boottime_millis())
}

/// Drain inotify events on `fd`, returning `(saw_moved_to, saw_ignored)`.
fn drain_voice_watch(fd: RawFd) -> (bool, bool) {
    let mut buf = [0u8; 4096];
    let (mut clicked, mut ignored) = (false, false);
    let hdr = std::mem::size_of::<libc::inotify_event>();
    loop {
        let n = unsafe { libc::read(fd, buf.as_mut_ptr().cast(), buf.len()) };
        if n < 0 && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        if n <= 0 {
            return (clicked, ignored);
        }
        let mut off = 0;
        while off + hdr <= n as usize {
            let ev = unsafe {
                std::ptr::read_unaligned(buf.as_ptr().add(off).cast::<libc::inotify_event>())
            };
            clicked |= ev.mask & libc::IN_MOVED_TO != 0;
            ignored |= ev.mask & libc::IN_IGNORED != 0;
            let Some(next) = off.checked_add(hdr).and_then(|v| v.checked_add(ev.len as usize)) else {
                break;
            };
            off = next;
        }
    }
}

fn open_voice_watch() -> Option<(OwnedFd, bool)> {
    use std::os::unix::ffi::OsStrExt;

    let watch_dir = effective_runtime_dir()?.join(VOICE_MENU_REQUEST_DIR);
    if let Err(error) = std::fs::create_dir_all(&watch_dir) {
        tracing::warn!(%error, "voice menu watch: cannot create runtime dir");
        return None;
    }
    let c_path = std::ffi::CString::new(watch_dir.as_os_str().as_bytes()).ok()?;
    let raw = unsafe { libc::inotify_init1(libc::IN_CLOEXEC | libc::IN_NONBLOCK) };
    if raw < 0 {
        tracing::warn!("voice menu watch: inotify_init1 failed: {}", std::io::Error::last_os_error());
        return None;
    }
    let fd = unsafe { OwnedFd::from_raw_fd(raw) };
    if unsafe { libc::inotify_add_watch(fd.as_raw_fd(), c_path.as_ptr(), libc::IN_MOVED_TO) } < 0 {
        tracing::warn!("voice menu watch: inotify_add_watch failed: {}", std::io::Error::last_os_error());
        return None;
    }
    Some((fd, watch_dir.join(VOICE_MENU_REQUEST_FILE).exists()))
}

fn rearm_once(rearmed: &mut bool) -> Option<OwnedFd> {
    if std::mem::replace(rearmed, true) {
        tracing::warn!("voice menu watch: inotify watch ignored again, disabling");
        return None;
    }
    open_voice_watch().map(|(fd, _)| fd)
}

/// Sync `poll()` watcher for tray-menu voice clicks (wlroots, KDE, X11).
pub struct VoiceSignalWatcher {
    fd: Option<OwnedFd>,
    rearmed: bool,
}

impl VoiceSignalWatcher {
    pub fn new() -> (Self, bool) {
        let (fd, existing) = open_voice_watch().map_or((None, false), |(fd, e)| (Some(fd), e));
        (Self { fd, rearmed: false }, existing)
    }

    pub fn push_pollfd(&self, pfds: &mut Vec<libc::pollfd>) -> Option<usize> {
        let fd = self.fd.as_ref()?.as_raw_fd();
        let idx = pfds.len();
        pfds.push(libc::pollfd { fd, events: libc::POLLIN, revents: 0 });
        Some(idx)
    }

    pub fn handle_revents(&mut self, revents: libc::c_short) -> bool {
        if revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL) != 0 {
            tracing::warn!(revents, "voice menu watch: descriptor error, disabling");
            self.fd = None;
            return false;
        }
        let Some(raw) = self.fd.as_ref().map(AsRawFd::as_raw_fd).filter(|_| revents & libc::POLLIN != 0) else {
            return false;
        };
        let (clicked, ignored) = drain_voice_watch(raw);
        if ignored {
            self.fd = None;
            self.fd = rearm_once(&mut self.rearmed);
        }
        clicked
    }
}

/// Async `tokio::io::unix::AsyncFd` watcher for IBus shim and GNOME IBus engine.
pub struct AsyncVoiceWatcher {
    fd: Option<tokio::io::unix::AsyncFd<OwnedFd>>,
    rearmed: bool,
}

impl AsyncVoiceWatcher {
    fn wrap(fd: OwnedFd) -> Option<tokio::io::unix::AsyncFd<OwnedFd>> {
        // SAFETY: `OwnedFd` stays owned and valid for the lifetime of `AsyncFd`.
        unsafe { tokio::io::unix::AsyncFd::register_with_interest(fd, tokio::io::Interest::READABLE) }
            .map_err(|error| tracing::warn!(%error, "voice menu watch: AsyncFd init failed"))
            .ok()
    }

    pub fn new() -> (Self, bool) {
        let (fd, existing) = open_voice_watch().map_or((None, false), |(fd, e)| (Some(fd), e));
        (Self { fd: fd.and_then(Self::wrap), rearmed: false }, existing)
    }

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
            let (clicked, ignored) = drain_voice_watch(guard.get_inner().as_raw_fd());
            guard.clear_ready();
            drop(guard);
            if ignored {
                self.fd = None;
                self.fd = rearm_once(&mut self.rearmed).and_then(Self::wrap);
            }
            if clicked {
                return;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{
        claim_voice_toggle_request, notify, request_voice_toggle, subscribe, subscribe_async,
        AsyncVoiceWatcher, VoiceSignalWatcher,
    };
    use crate::voice_wiring::VOICE_MENU_REQUEST_DIR;
    use std::{path::PathBuf, sync::Mutex, time::Duration};

    static TEST_RUNTIME_DIR: Mutex<Option<PathBuf>> = Mutex::new(None);
    static TEST_VOICE_MENU_LOCK: Mutex<()> = Mutex::new(());

    pub(crate) struct TestVoiceMenuGuard(#[allow(dead_code)] std::sync::MutexGuard<'static, ()>);

    impl Drop for TestVoiceMenuGuard {
        fn drop(&mut self) {
            *TEST_RUNTIME_DIR.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = None;
        }
    }

    pub(crate) fn install_test_voice_menu_runtime_dir(dir: PathBuf) -> TestVoiceMenuGuard {
        let lock = TEST_VOICE_MENU_LOCK.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        *TEST_RUNTIME_DIR.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(dir);
        TestVoiceMenuGuard(lock)
    }

    pub(super) fn test_runtime_dir() -> Option<PathBuf> {
        TEST_RUNTIME_DIR.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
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
        let mut pfds = Vec::new();
        assert!(sync_watcher.push_pollfd(&mut pfds).is_some());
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

        // Removing the watched dir sends IN_IGNORED -> re-arms once and receives next click.
        std::fs::remove_dir(dir.join(VOICE_MENU_REQUEST_DIR)).unwrap();
        assert!(!sync_watcher.handle_revents(libc::POLLIN));
        assert!(sync_watcher.push_pollfd(&mut pfds).is_some(), "watcher must re-arm once on IN_IGNORED");
        request_voice_toggle();
        assert!(sync_watcher.handle_revents(libc::POLLIN));
        assert!(claim_voice_toggle_request().is_some());

        // Descriptor errors drop the descriptor cleanly so poll loops never spin.
        for bad in [libc::POLLERR, libc::POLLHUP, libc::POLLNVAL] {
            let (mut w, _) = VoiceSignalWatcher::new();
            assert!(!w.handle_revents(bad));
            assert!(w.push_pollfd(&mut pfds).is_none());
        }

        let _ = std::fs::remove_dir_all(&dir);
    }
}
