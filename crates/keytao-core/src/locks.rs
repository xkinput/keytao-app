#[cfg(target_os = "linux")]
use std::path::Path;
use std::sync::atomic::Ordering;
use std::sync::{
    Condvar, Mutex, MutexGuard, PoisonError, RwLock, RwLockReadGuard, RwLockWriteGuard,
    TryLockError,
};
use std::time::Duration;
#[cfg(target_os = "linux")]
use std::time::Instant;

#[derive(Clone, Copy)]
pub enum DeployProcess {
    InProcess,
    PublicDeploy,
}

impl DeployProcess {
    pub(crate) fn needs_user_dictionary_cache(self) -> bool {
        matches!(self, Self::InProcess)
    }
}

/// A poisoned lock only means some other caller panicked while holding it; the
/// input method must keep working, so the data is recovered instead of
/// propagating the panic (a panic across an FFI boundary aborts the process).
pub(crate) fn lock_ignore_poison<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

pub(crate) fn try_read_ignore_poison<T>(lock: &RwLock<T>) -> Option<RwLockReadGuard<'_, T>> {
    match lock.try_read() {
        Ok(guard) => Some(guard),
        Err(TryLockError::Poisoned(error)) => Some(error.into_inner()),
        Err(TryLockError::WouldBlock) => None,
    }
}

pub(crate) fn try_lock_ignore_poison<T>(lock: &Mutex<T>) -> Option<MutexGuard<'_, T>> {
    match lock.try_lock() {
        Ok(guard) => Some(guard),
        Err(TryLockError::Poisoned(error)) => Some(error.into_inner()),
        Err(TryLockError::WouldBlock) => None,
    }
}

pub(crate) fn write_ignore_poison<T>(lock: &RwLock<T>) -> RwLockWriteGuard<'_, T> {
    lock.write().unwrap_or_else(PoisonError::into_inner)
}

pub(crate) struct EngineBuildLock {
    pub(crate) busy: Mutex<bool>,
    foreground_waiters: std::sync::atomic::AtomicUsize,
    ready: Condvar,
}

impl EngineBuildLock {
    pub(crate) const fn new() -> Self {
        Self {
            busy: Mutex::new(false),
            foreground_waiters: std::sync::atomic::AtomicUsize::new(0),
            ready: Condvar::new(),
        }
    }

    pub(crate) fn acquire(&self) -> Option<EngineBuildGuard<'_>> {
        self.acquire_with_priority(true)
    }

    pub(crate) fn acquire_background(&self) -> Option<EngineBuildGuard<'_>> {
        self.acquire_with_priority(false)
    }

    pub(crate) fn try_acquire_background(&self) -> Option<EngineBuildGuard<'_>> {
        let mut busy = try_lock_ignore_poison(&self.busy)?;
        if *busy || self.foreground_waiters.load(Ordering::Relaxed) > 0 {
            return None;
        }
        *busy = true;
        Some(EngineBuildGuard(self))
    }

    fn acquire_with_priority(&self, foreground: bool) -> Option<EngineBuildGuard<'_>> {
        let busy = lock_ignore_poison(&self.busy);
        if foreground {
            self.foreground_waiters.fetch_add(1, Ordering::Relaxed);
        }
        let unavailable = |busy: &mut bool| {
            *busy || (!foreground && self.foreground_waiters.load(Ordering::Relaxed) > 0)
        };
        let (mut busy, _) = self
            .ready
            .wait_timeout_while(busy, Duration::from_secs(20), unavailable)
            .unwrap_or_else(PoisonError::into_inner);
        if foreground {
            self.foreground_waiters.fetch_sub(1, Ordering::Relaxed);
        }
        if unavailable(&mut busy) {
            return None;
        }
        *busy = true;
        Some(EngineBuildGuard(self))
    }
}

pub(crate) struct EngineBuildGuard<'a>(&'a EngineBuildLock);

impl Drop for EngineBuildGuard<'_> {
    fn drop(&mut self) {
        *lock_ignore_poison(&self.0.busy) = false;
        self.0.ready.notify_all();
    }
}

// ── Public types ──────────────────────────────────────────────────────────────

pub const WINDOWS_IME_ENGINE_INIT_MUTEX_NAME: &str = "Local\\KeyTao.WindowsIme.EngineInit";

#[cfg(target_os = "linux")]
pub const LINUX_UPGRADE_DEPLOY_SUBCOMMAND: &str = "--deploy-librime-upgrade";

/// Serialize Linux App deployments and upgrade children across processes.
#[cfg(target_os = "linux")]
pub fn linux_deploy_lock(
    user_dir: &Path,
    timeout: Duration,
) -> Result<Option<std::fs::File>, String> {
    use std::fs::{OpenOptions, TryLockError};
    use std::os::unix::fs::OpenOptionsExt;

    // Linux UAPI O_NOFOLLOW, including the ARM, PowerPC and m68k overrides.
    #[cfg(any(
        target_arch = "arm",
        target_arch = "aarch64",
        target_arch = "m68k",
        target_arch = "powerpc",
        target_arch = "powerpc64"
    ))]
    const O_NOFOLLOW: i32 = 0x8000;
    #[cfg(not(any(
        target_arch = "arm",
        target_arch = "aarch64",
        target_arch = "m68k",
        target_arch = "powerpc",
        target_arch = "powerpc64"
    )))]
    const O_NOFOLLOW: i32 = 0x20000;

    std::fs::create_dir_all(user_dir)
        .map_err(|error| format!("cannot create {}: {error}", user_dir.display()))?;
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(O_NOFOLLOW)
        .open(user_dir.join("keytao-librime-upgrade.lock"))
        .map_err(|error| format!("cannot open librime deployment lock: {error}"))?;
    let started = Instant::now();
    loop {
        match lock.try_lock() {
            Ok(()) => return Ok(Some(lock)),
            Err(TryLockError::WouldBlock) => {
                let remaining = timeout.saturating_sub(started.elapsed());
                if remaining.is_zero() {
                    return Ok(None);
                }
                std::thread::sleep(remaining.min(Duration::from_millis(100)));
            }
            Err(TryLockError::Error(error)) if error.kind() == std::io::ErrorKind::Interrupted => {
                if started.elapsed() >= timeout {
                    return Ok(None);
                }
            }
            Err(TryLockError::Error(error)) => {
                return Err(format!("cannot lock librime deployment: {error}"));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    #[cfg(target_os = "linux")]
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn waiting_foreground_build_precedes_the_next_background_build() {
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::time::{Duration, Instant};

        let lock = super::EngineBuildLock::new();
        let first = lock.acquire_background().unwrap();
        let ran = AtomicBool::new(false);
        std::thread::scope(|scope| {
            scope.spawn(|| {
                let _foreground = lock.acquire().unwrap();
                ran.store(true, Ordering::Release);
            });
            let deadline = Instant::now() + Duration::from_secs(5);
            while lock.foreground_waiters.load(Ordering::Relaxed) == 0 {
                assert!(
                    Instant::now() < deadline,
                    "foreground did not wait for the build gate"
                );
                std::thread::yield_now();
            }
            drop(first);
            let _second = lock.acquire_background().unwrap();
            assert!(ran.load(Ordering::Acquire));
        });
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn linux_deploy_lock_handles_free_held_and_released_lock() {
        use std::time::{Duration, Instant};

        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-deploy-lock-{suffix}"));
        let lock = super::linux_deploy_lock(&dir, Duration::ZERO)
            .unwrap()
            .expect("a free lock must be acquired");
        assert!(super::linux_deploy_lock(&dir, Duration::ZERO)
            .unwrap()
            .is_none());
        let timeout = Duration::from_millis(20);
        let started = Instant::now();
        assert!(super::linux_deploy_lock(&dir, timeout).unwrap().is_none());
        assert!(started.elapsed() >= timeout);
        drop(lock);
        let lock = super::linux_deploy_lock(&dir, Duration::ZERO)
            .unwrap()
            .expect("a released lock must be acquired");
        drop(lock);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
