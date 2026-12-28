//! Global DLL state: HMODULE handle + reference counters.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::OnceLock;
use windows::{
    core::PCWSTR,
    Win32::{
        Foundation::HMODULE,
        System::LibraryLoader::{
            GetModuleFileNameW, GetModuleHandleExW, GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
            GET_MODULE_HANDLE_EX_FLAG_PIN,
        },
    },
};

#[cfg(target_os = "windows")]
pub static DLL_INSTANCE: OnceLock<isize> = OnceLock::new();

pub(crate) fn dll_related_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();

    if let Some(hmodule) = DLL_INSTANCE.get().copied() {
        let mut buf = vec![0u16; 32768];
        let len = unsafe { GetModuleFileNameW(HMODULE(hmodule as _), &mut buf) } as usize;
        if len > 0 {
            if let Some(parent) = PathBuf::from(String::from_utf16_lossy(&buf[..len])).parent() {
                dirs.push(parent.to_path_buf());
            }
        }
    }

    if let Some(parent) = std::env::current_exe()
        .ok()
        .and_then(|path| path.parent().map(Path::to_path_buf))
    {
        dirs.push(parent);
    }

    dirs
}

/// Counts live COM objects and worker activities executing code from this DLL.
static DLL_OBJ_COUNT: AtomicI32 = AtomicI32::new(0);

/// Counts LockServer(TRUE) calls.
static DLL_LOCK_COUNT: AtomicI32 = AtomicI32::new(0);
static DLL_PINNED: OnceLock<()> = OnceLock::new();

/// Keep this in-process TIP loaded until its host process exits.
pub fn pin_module() -> windows::core::Result<()> {
    if DLL_PINNED.get().is_some() {
        return Ok(());
    }

    let mut module = HMODULE::default();
    let address = pin_module as *const () as *const u16;
    unsafe {
        GetModuleHandleExW(
            GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN,
            PCWSTR(address),
            &mut module,
        )?;
    }
    let _ = DLL_PINNED.set(());
    Ok(())
}

#[cfg(test)]
pub fn is_module_pinned() -> bool {
    DLL_PINNED.get().is_some()
}

pub fn obj_add() {
    DLL_OBJ_COUNT.fetch_add(1, Ordering::SeqCst);
}

pub fn obj_release() {
    let previous = DLL_OBJ_COUNT.fetch_sub(1, Ordering::SeqCst);
    debug_assert!(previous > 0, "KeyTao DLL object count underflow");
}

/// Keeps the DLL loaded for the lifetime of a COM object or background task.
pub struct DllActivityGuard;

impl DllActivityGuard {
    pub fn new() -> Self {
        obj_add();
        Self
    }
}

impl Drop for DllActivityGuard {
    fn drop(&mut self) {
        obj_release();
    }
}

pub fn lock_server(lock: bool) {
    if lock {
        DLL_LOCK_COUNT.fetch_add(1, Ordering::SeqCst);
    } else {
        let previous = DLL_LOCK_COUNT.fetch_sub(1, Ordering::SeqCst);
        debug_assert!(previous > 0, "KeyTao DLL lock count underflow");
    }
}

/// Returns true when the DLL can be safely unloaded.
pub fn can_unload() -> bool {
    DLL_OBJ_COUNT.load(Ordering::SeqCst) == 0 && DLL_LOCK_COUNT.load(Ordering::SeqCst) == 0
}

#[cfg(test)]
mod tests {
    use super::{can_unload, DllActivityGuard};

    #[test]
    fn activity_guard_prevents_unload() {
        // Other tests create COM objects in parallel. Check both zero-count
        // transitions in an isolated process so their guards cannot race us.
        const CHILD_ENV: &str = "KEYTAO_TEST_ACTIVITY_GUARD_CHILD";
        if std::env::var_os(CHILD_ENV).is_none() {
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "globals::tests::activity_guard_prevents_unload"])
                .env(CHILD_ENV, "1")
                .status()
                .unwrap();
            assert!(status.success(), "isolated activity guard test failed");
            return;
        }
        assert!(can_unload());
        let guard = DllActivityGuard::new();
        assert!(!can_unload());
        drop(guard);
        assert!(can_unload());
    }
}
