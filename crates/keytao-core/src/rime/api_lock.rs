use super::*;
use librime_sys::RimeApi;
use std::cell::Cell;
use std::path::PathBuf;
use std::sync::atomic::AtomicBool;
use std::sync::{Mutex, MutexGuard};

/// librime makes no thread-safety promise: `Service` keeps its session map,
/// `ConfigComponent` its config cache and `DictionaryComponent` its table and
/// prism caches in plain unsynchronised globals. Every call into rime_api
/// therefore runs under this process-wide lock.
///
/// The lock is reentrant so that a composite operation (create session,
/// process key + read state, deploy) can hold it across the smaller helpers
/// that also take it. Runtime UI entry points take it without waiting,
/// across engine rebuilding and shared input-state restoration as well.
static RIME_API_LOCK: Mutex<()> = Mutex::new(());
pub(super) static USER_CONFIG_NEEDS_FLUSH: AtomicBool = AtomicBool::new(false);

pub(crate) fn user_config_needs_flush() -> bool {
    USER_CONFIG_NEEDS_FLUSH.load(std::sync::atomic::Ordering::Relaxed)
}
thread_local! {
    static RIME_API_LOCK_DEPTH: Cell<u32> = const { Cell::new(0) };
}

/// Whether librime is currently initialized. `reinitialize_rime` finalizes
/// and initializes again so that a redeploy is not served from the caches
/// above.
pub(super) static RIME_INITIALIZED: Mutex<bool> = Mutex::new(false);
pub(super) static RIME_USER_DATA_DIR: Mutex<Option<(PathBuf, Vec<u8>)>> = Mutex::new(None);
pub(super) static RIME_RUNTIME_DIRS: Mutex<Option<RuntimeDirs>> = Mutex::new(None);
#[cfg(windows)]
pub(super) static RIME_BUILD_READER: Mutex<Option<isolated_deploy::VersionedBuildReader>> =
    Mutex::new(None);
pub(super) static RIME_DEPLOYMENT_SIGNATURE: Mutex<Option<String>> = Mutex::new(None);
pub(super) static RIME_LUA_SIGNATURE: Mutex<Option<String>> = Mutex::new(None);
/// `RimeSetup` configures process-wide librime logging and modules. In
/// particular, calling it again reaches glog's one-time initializer and
/// aborts the process. Finalizing the Rime service does not undo setup, so
/// reloads must call `initialize` without repeating `setup`.
pub(super) static RIME_SETUP_COMPLETE: Mutex<bool> = Mutex::new(false);
/// glog keeps the first setup's directory even when librime is finalized
/// and initialized for another user root. Older librime versions iterate
/// this directory without catching filesystem exceptions during deployment.
pub(super) static RIME_SETUP_LOG_DIR: Mutex<Option<PathBuf>> = Mutex::new(None);
pub(super) static DEPLOY_RESULT: Mutex<Option<bool>> = Mutex::new(None);

/// Deployments serialize against each other — they rename dictionaries
/// around, share `DEPLOY_RESULT` and must not interleave — but they must
/// not serialize against key handling, so the librime lock is only taken
/// for the rime_api calls themselves and never across the path walking,
/// YAML parsing and result validation around them.
pub(super) static DEPLOY_LOCK: Mutex<()> = Mutex::new(());

pub(crate) struct RimeApiGuard {
    guard: Option<MutexGuard<'static, ()>>,
}

impl Drop for RimeApiGuard {
    fn drop(&mut self) {
        self.guard.take();
        RIME_API_LOCK_DEPTH.with(|depth| depth.set(depth.get().saturating_sub(1)));
    }
}

/// Serialize the current thread against every other librime caller.
pub(crate) fn rime_api_lock() -> RimeApiGuard {
    let already_held = RIME_API_LOCK_DEPTH.with(|depth| {
        let current = depth.get();
        depth.set(current.saturating_add(1));
        current > 0
    });
    if already_held {
        return RimeApiGuard { guard: None };
    }
    RimeApiGuard {
        guard: Some(lock_ignore_poison(&RIME_API_LOCK)),
    }
}

/// UI callbacks must not wait for another session's native rebuild.
pub(crate) fn try_rime_api_lock() -> Option<RimeApiGuard> {
    let guard = if RIME_API_LOCK_DEPTH.with(|depth| depth.get() > 0) {
        None
    } else {
        Some(try_lock_ignore_poison(&RIME_API_LOCK)?)
    };
    RIME_API_LOCK_DEPTH.with(|depth| depth.set(depth.get().saturating_add(1)));
    Some(RimeApiGuard { guard })
}

/// librime's `RIME_STRUCT_HAS_MEMBER` for `RimeApi`.
///
/// The bindings are generated from the header that was on the build
/// machine, but the library loaded at run time can be older — a system
/// librime on Linux, a user-supplied one on Windows. Every member past
/// `data_size` is then memory librime never wrote, so reading the function
/// pointer at all is undefined behaviour, not just a null check.
pub(super) fn api_has_member(api: *const RimeApi, member_offset: usize) -> bool {
    if api.is_null() {
        return false;
    }
    // SAFETY: `data_size` is the first member of every rime struct, so it
    // is present in every ABI this crate can be loaded against.
    let data_size = unsafe { (*api).data_size };
    if data_size <= 0 {
        return false;
    }
    member_offset < std::mem::size_of::<std::ffi::c_int>() + data_size as usize
}

/// The `member` entry point of `api`, or `None` when the loaded librime is
/// older than the member — see [`api_has_member`].
///
/// Only valid inside an `unsafe` block that holds the librime lock.
macro_rules! rime_api_member {
    ($api:expr, $member:ident) => {{
        let api: *const RimeApi = $api;
        if api_has_member(api, std::mem::offset_of!(RimeApi, $member)) {
            (*api).$member
        } else {
            None
        }
    }};
}

#[cfg(test)]
mod tests {
    use super::api_has_member;
    use librime_sys::RimeApi;
    use std::ffi::c_int;
    use std::mem::{offset_of, size_of};

    #[test]
    fn members_past_data_size_are_reported_as_missing() {
        librime_sys::rime_struct!(api: RimeApi);
        assert!(api_has_member(&api, offset_of!(RimeApi, setup)));
        assert!(api_has_member(&api, offset_of!(RimeApi, change_page)));

        // An ABI that ends right after `setup`, the way a librime older
        // than these bindings looks.
        let after_setup = offset_of!(RimeApi, setup) + size_of::<usize>();
        api.data_size = (after_setup - size_of::<c_int>()) as c_int;
        assert!(api_has_member(&api, offset_of!(RimeApi, setup)));
        assert!(!api_has_member(&api, offset_of!(RimeApi, change_page)));

        assert!(!api_has_member(std::ptr::null(), 0));
    }
}
