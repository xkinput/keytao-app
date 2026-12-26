#[cfg(any(target_os = "macos", target_os = "linux"))]
use std::ffi::CStr;
#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
use std::{
    collections::HashSet,
    ffi::{c_char, c_void, CString},
    path::{Path, PathBuf},
    sync::{LazyLock, Mutex},
};
use super::*;
use librime_sys::{RimeApi, rime_get_api};

#[cfg(any(target_os = "android", target_os = "ios"))]
extern "C" {
    // Static/mobile librime builds keep plugin modules dormant until required.
    #[link_name = "_Z23rime_require_module_luav"]
    fn rime_require_module_lua();
    #[link_name = "_Z26rime_require_module_leversv"]
    fn rime_require_module_levers();
}

#[cfg(any(target_os = "android", all(target_os = "ios", keytao_ios_octagram)))]
extern "C" {
    #[link_name = "_Z28rime_require_module_octagramv"]
    fn rime_require_module_octagram();
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[cfg_attr(target_os = "linux", link(name = "dl"))]
extern "C" {
    fn dlopen(filename: *const c_char, flags: i32) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    fn dlerror() -> *const c_char;
}

#[cfg(target_os = "macos")]
extern "C" {
    fn dlopen_preflight(filename: *const c_char) -> bool;
}

#[cfg(target_os = "windows")]
#[link(name = "kernel32")]
extern "system" {
    fn LoadLibraryW(lp_lib_file_name: *const u16) -> *mut c_void;
    fn GetProcAddress(h_module: *mut c_void, lp_proc_name: *const c_char) -> *mut c_void;
    fn GetModuleHandleExW(
        dw_flags: u32,
        lp_module_name: *const u16,
        ph_module: *mut *mut c_void,
    ) -> i32;
    fn GetModuleFileNameW(h_module: *mut c_void, lp_filename: *mut u16, n_size: u32) -> u32;
}

#[cfg(any(target_os = "android", target_os = "ios"))]
pub(super) unsafe fn require_levers_module() {
    rime_require_module_levers();
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub(super) unsafe fn require_levers_module() {}

#[cfg(any(target_os = "android", target_os = "ios"))]
pub(super) unsafe fn require_lua_module() {
    rime_require_module_lua();
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
pub(super) unsafe fn require_lua_module() {
    if lua_module_registered() {
        return;
    }
    if let Err(error) = load_unix_lua_plugin() {
        eprintln!(
            "KeyTao: failed to load {} librime-lua plugin: {error}",
            std::env::consts::OS
        );
    }
}

#[cfg(target_os = "windows")]
pub(super) unsafe fn require_lua_module() {
    if lua_module_registered() {
        return;
    }
    if let Err(error) = load_windows_lua_plugin() {
        eprintln!("KeyTao: failed to load Windows librime-lua plugin: {error}");
    }
}

#[cfg(not(any(
    target_os = "android",
    target_os = "ios",
    target_os = "macos",
    target_os = "linux",
    target_os = "windows"
)))]
pub(super) unsafe fn require_lua_module() {}

pub(crate) unsafe fn lua_module_registered() -> bool {
    let api = rime_get_api();
    rime_api_member!(api, find_module)
        .is_some_and(|find_module| !find_module(c"lua".as_ptr()).is_null())
}

pub(crate) unsafe fn require_ime_lm_module() -> bool {
    #[cfg(all(target_os = "ios", keytao_ios_ime_lm))]
    {
        extern "C" {
            #[link_name = "_Z26rime_require_module_ime_lmv"]
            fn rime_require_module_ime_lm();
        }
        // Retain the registration constructor when linking the static iOS SDK.
        rime_require_module_ime_lm();
    }
    let Some(find) = rime_api_member!(rime_get_api(), find_module) else {
        return false;
    };
    if !find(c"ime_lm".as_ptr()).is_null() {
        return true;
    }
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    for lua in unix_lua_plugin_candidates() {
        #[cfg(target_os = "macos")]
        let path = lua.with_file_name("librime-ime-lm.dylib");
        #[cfg(target_os = "linux")]
        let path = lua.with_file_name("librime-ime-lm.so");
        if path.is_file() {
            if let Ok(plugin) = libloading::Library::new(path) {
                if !find(c"ime_lm".as_ptr()).is_null() {
                    // The registry holds function pointers into this library.
                    std::mem::forget(plugin);
                    return true;
                }
            }
        }
    }
    false
}

#[cfg(any(not(target_os = "ios"), keytao_ios_octagram))]
unsafe fn octagram_module_registered() -> bool {
    let api = rime_get_api();
    rime_api_member!(api, find_module)
        .is_some_and(|find_module| !find_module(c"octagram".as_ptr()).is_null())
}

#[cfg(target_os = "android")]
pub(crate) unsafe fn octagram_available() -> bool {
    // The Android runtime statically links octagram; requiring it would register it.
    true
}

#[cfg(target_os = "macos")]
pub(crate) unsafe fn octagram_available() -> bool {
    // Check architecture and dependencies without running plugin constructors.
    octagram_module_registered()
        || octagram_plugin_candidates().iter().any(|path| {
            CString::new(path.to_string_lossy().as_bytes())
                .is_ok_and(|path| dlopen_preflight(path.as_ptr()))
        })
}

#[cfg(any(target_os = "linux", target_os = "windows"))]
pub(crate) unsafe fn octagram_available() -> bool {
    // Merged plugins are already registered; file presence is a fallback only.
    octagram_module_registered()
        || octagram_plugin_candidates()
            .iter()
            .any(|path| path.is_file())
}

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
fn octagram_plugin_candidates() -> Vec<PathBuf> {
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    let candidates = unix_lua_plugin_candidates();
    #[cfg(target_os = "windows")]
    let candidates = windows_lua_plugin_candidates();
    #[cfg(target_os = "macos")]
    let filenames = ["librime-octagram.dylib"];
    #[cfg(target_os = "linux")]
    let filenames = ["librime-octagram.so"];
    #[cfg(target_os = "windows")]
    let filenames = ["librime-octagram.dll", "rime-octagram.dll"];
    candidates
        .iter()
        .filter_map(|candidate| candidate.parent())
        .flat_map(|dir| filenames.iter().map(move |filename| dir.join(filename)))
        .collect()
}

#[cfg(any(target_os = "android", all(target_os = "ios", keytao_ios_octagram)))]
pub(super) unsafe fn require_octagram_module() -> bool {
    rime_require_module_octagram();
    octagram_module_registered()
}

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
pub(super) unsafe fn require_octagram_module() -> bool {
    if octagram_module_registered() {
        return true;
    }
    static LOADED_PLUGINS: LazyLock<Mutex<HashSet<PathBuf>>> =
        LazyLock::new(|| Mutex::new(HashSet::new()));
    let mut loaded = lock_ignore_poison(&LOADED_PLUGINS);
    for path in octagram_plugin_candidates() {
        if loaded.contains(&path) || !path.is_file() {
            continue;
        }
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        let handle = {
            let Ok(path) = CString::new(path.to_string_lossy().as_bytes()) else {
                continue;
            };
            #[cfg(target_os = "macos")]
            const RTLD_GLOBAL: i32 = 0x8;
            #[cfg(target_os = "linux")]
            const RTLD_GLOBAL: i32 = 0x100;
            dlopen(path.as_ptr(), 0x2 | RTLD_GLOBAL)
        };
        #[cfg(target_os = "windows")]
        let handle = LoadLibraryW(path_to_wide(&path).as_ptr());
        if handle.is_null() {
            continue;
        }
        loaded.insert(path);
        if octagram_module_registered() {
            return true;
        }
        for symbol in [
            c"_Z28rime_require_module_octagramv",
            c"?rime_require_module_octagram@@YAXXZ",
            c"rime_require_module_octagram",
        ] {
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            let require = dlsym(handle, symbol.as_ptr());
            #[cfg(target_os = "windows")]
            let require = GetProcAddress(handle, symbol.as_ptr());
            if !require.is_null() {
                let require: unsafe extern "C" fn() = std::mem::transmute(require);
                require();
                if octagram_module_registered() {
                    return true;
                }
            }
        }
    }
    false
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
unsafe fn load_unix_lua_plugin() -> Result<(), String> {
    const RTLD_NOW: i32 = 0x2;
    #[cfg(target_os = "macos")]
    const RTLD_GLOBAL: i32 = 0x8;
    #[cfg(target_os = "linux")]
    const RTLD_GLOBAL: i32 = 0x100;

    let candidates = unix_lua_plugin_candidates();
    let mut attempted = Vec::new();
    for path in &candidates {
        if !path.is_file() {
            continue;
        }
        let display = path.display().to_string();
        let path = CString::new(path.to_string_lossy().as_bytes())
            .map_err(|_| "plugin path contains NUL byte".to_string())?;
        let handle = dlopen(path.as_ptr(), RTLD_NOW | RTLD_GLOBAL);
        if handle.is_null() {
            attempted.push(format!("{display}: {}", dlerror_string()));
            continue;
        }
        if lua_module_registered() {
            return Ok(());
        }
        if let Some(require) = find_unix_lua_require_symbol(handle) {
            let require: unsafe extern "C" fn() = std::mem::transmute(require);
            require();
            if lua_module_registered() {
                return Ok(());
            }
        }
        attempted.push(format!(
            "{display}: Lua module did not register after loading"
        ));
    }
    lua_plugin_load_error(&candidates, &attempted)
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn find_unix_lua_require_symbol(handle: *mut c_void) -> Option<*mut c_void> {
    for symbol in lua_require_symbol_names() {
        let symbol = CString::new(*symbol).ok()?;
        let require = unsafe { dlsym(handle, symbol.as_ptr()) };
        if !require.is_null() {
            return Some(require);
        }
    }
    None
}

#[cfg(target_os = "windows")]
unsafe fn load_windows_lua_plugin() -> Result<(), String> {
    let candidates = windows_lua_plugin_candidates();
    let mut attempted = Vec::new();
    for path in &candidates {
        if !path.is_file() {
            continue;
        }
        let display = path.display().to_string();
        let path = path_to_wide(path);
        let handle = LoadLibraryW(path.as_ptr());
        if handle.is_null() {
            attempted.push(format!("{display}: {}", std::io::Error::last_os_error()));
            continue;
        }
        if lua_module_registered() {
            return Ok(());
        }
        if let Some(require) = find_windows_lua_require_symbol(handle) {
            let require: unsafe extern "C" fn() = std::mem::transmute(require);
            require();
            if lua_module_registered() {
                return Ok(());
            }
        }
        attempted.push(format!(
            "{display}: Lua module did not register after loading"
        ));
    }
    lua_plugin_load_error(&candidates, &attempted)
}

#[cfg(target_os = "windows")]
fn find_windows_lua_require_symbol(handle: *mut c_void) -> Option<*mut c_void> {
    for symbol in lua_require_symbol_names() {
        let symbol = CString::new(*symbol).ok()?;
        let require = unsafe { GetProcAddress(handle, symbol.as_ptr()) };
        if !require.is_null() {
            return Some(require);
        }
    }
    None
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn unix_lua_plugin_candidates() -> Vec<PathBuf> {
    let mut candidates = Vec::new();
    if let Ok(plugin_dir) = std::env::var("KEYTAO_RIME_PLUGIN_DIR") {
        push_lua_plugin_files(&mut candidates, Path::new(&plugin_dir));
    }
    if let Ok(lib_dir) = std::env::var("RIME_LIB_DIR") {
        let lib_dir = PathBuf::from(lib_dir);
        push_lua_plugin_files(&mut candidates, &lib_dir.join("rime-plugins"));
        push_lua_plugin_files(&mut candidates, &lib_dir);
    }
    append_platform_lua_plugin_candidates(&mut candidates);
    dedupe_paths(candidates)
}

#[cfg(target_os = "macos")]
fn append_platform_lua_plugin_candidates(candidates: &mut Vec<PathBuf>) {
    if let Ok(exe) = std::env::current_exe() {
        if let Some(contents_dir) = exe.parent().and_then(Path::parent) {
            let frameworks_dir = contents_dir.join("Frameworks");
            push_lua_plugin_files(candidates, &frameworks_dir.join("rime-plugins"));
            push_lua_plugin_files(candidates, &frameworks_dir);
        }
    }
}

#[cfg(target_os = "linux")]
fn append_platform_lua_plugin_candidates(candidates: &mut Vec<PathBuf>) {
    if let Ok(exe) = std::env::current_exe() {
        if let Some(bin_dir) = exe.parent() {
            for lib_dir in [
                bin_dir.join("runtime/lib"),
                bin_dir.join("runtime/lib64"),
                bin_dir.join("resources/runtime/lib"),
                bin_dir.join("resources/runtime/lib64"),
                bin_dir.join("../runtime/lib"),
                bin_dir.join("../runtime/lib64"),
                bin_dir.join("../lib"),
                bin_dir.join("../lib/keytao-app/runtime/lib"),
                bin_dir.join("../lib/keytao-app/runtime/lib64"),
                bin_dir.join("../lib/keytao-app/resources/runtime/lib"),
                bin_dir.join("../lib/keytao-app/resources/runtime/lib64"),
            ] {
                push_lua_plugin_files(candidates, &lib_dir.join("rime-plugins"));
                push_lua_plugin_files(candidates, &lib_dir);
            }
        }
    }

    for lib_dir in linux_system_library_dirs() {
        push_lua_plugin_files(candidates, &lib_dir.join("rime-plugins"));
        push_lua_plugin_files(candidates, &lib_dir);
    }
}

#[cfg(target_os = "linux")]
fn linux_system_library_dirs() -> Vec<PathBuf> {
    let mut dirs = vec![PathBuf::from("/usr/lib"), PathBuf::from("/usr/local/lib")];
    if let Ok(entries) = std::fs::read_dir("/usr/lib") {
        for entry in entries.flatten() {
            let path = entry.path();
            let Some(name) = path.file_name().and_then(|value| value.to_str()) else {
                continue;
            };
            if path.is_dir() && name.ends_with("-linux-gnu") {
                dirs.push(path);
            }
        }
    }
    dirs.push(PathBuf::from("/usr/lib64"));
    dedupe_paths(dirs)
}

#[cfg(target_os = "windows")]
fn windows_lua_plugin_candidates() -> Vec<PathBuf> {
    let mut candidates = Vec::new();
    if let Ok(plugin_dir) = std::env::var("KEYTAO_RIME_PLUGIN_DIR") {
        push_lua_plugin_files(&mut candidates, Path::new(&plugin_dir));
    }
    if let Ok(lib_dir) = std::env::var("RIME_LIB_DIR") {
        let lib_dir = PathBuf::from(lib_dir);
        if let Some(prefix) = lib_dir.parent() {
            push_lua_plugin_files(&mut candidates, &prefix.join("bin"));
            push_lua_plugin_files(&mut candidates, &prefix.join("bin/rime-plugins"));
        }
        push_lua_plugin_files(&mut candidates, &lib_dir);
        push_lua_plugin_files(&mut candidates, &lib_dir.join("rime-plugins"));
    }
    if let Some(module_dir) = current_windows_module_dir() {
        append_windows_runtime_lua_plugin_candidates(&mut candidates, &module_dir);
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            append_windows_runtime_lua_plugin_candidates(&mut candidates, dir);
        }
    }
    dedupe_paths(candidates)
}

#[cfg(target_os = "windows")]
fn append_windows_runtime_lua_plugin_candidates(candidates: &mut Vec<PathBuf>, dir: &Path) {
    for plugin_dir in [
        dir.to_path_buf(),
        dir.join("rime-plugins"),
        dir.join("bin"),
        dir.join("bin/rime-plugins"),
        dir.join("lib"),
        dir.join("lib/rime-plugins"),
        dir.join("keytao-windows-ime-runtime/current"),
        dir.join("keytao-windows-ime-runtime/current/rime-plugins"),
        dir.join("resources/keytao-windows-ime-runtime/current"),
        dir.join("resources/keytao-windows-ime-runtime/current/rime-plugins"),
    ] {
        push_lua_plugin_files(candidates, &plugin_dir);
    }
}

#[cfg(target_os = "windows")]
fn current_windows_module_dir() -> Option<PathBuf> {
    const GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT: u32 = 0x0000_0002;
    const GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS: u32 = 0x0000_0004;

    let mut module = std::ptr::null_mut();
    let address = current_windows_module_dir as *const () as usize as *const u16;
    let ok = unsafe {
        GetModuleHandleExW(
            GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS
                | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            address,
            &mut module,
        )
    };
    if ok == 0 || module.is_null() {
        return None;
    }

    let mut buffer = vec![0u16; 32768];
    let len = unsafe { GetModuleFileNameW(module, buffer.as_mut_ptr(), buffer.len() as u32) }
        as usize;
    if len == 0 || len >= buffer.len() {
        return None;
    }
    buffer.truncate(len);
    PathBuf::from(String::from_utf16_lossy(&buffer))
        .parent()
        .map(Path::to_path_buf)
}

#[cfg(target_os = "macos")]
fn lua_plugin_filenames() -> &'static [&'static str] {
    &["librime-lua.dylib"]
}

#[cfg(target_os = "linux")]
fn lua_plugin_filenames() -> &'static [&'static str] {
    &["librime-lua.so"]
}

#[cfg(target_os = "windows")]
fn lua_plugin_filenames() -> &'static [&'static str] {
    &["librime-lua.dll", "rime-lua.dll"]
}

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
fn lua_require_symbol_names() -> &'static [&'static str] {
    &[
        "_Z23rime_require_module_luav",
        "?rime_require_module_lua@@YAXXZ",
        "rime_require_module_lua",
    ]
}

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
fn push_lua_plugin_files(candidates: &mut Vec<PathBuf>, dir: &Path) {
    for filename in lua_plugin_filenames() {
        candidates.push(dir.join(filename));
    }
    if let Ok(entries) = std::fs::read_dir(dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            let Some(name) = path.file_name().and_then(|value| value.to_str()) else {
                continue;
            };
            if path.is_file() && is_lua_plugin_filename(name) {
                candidates.push(path);
            }
        }
    }
}

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
fn is_lua_plugin_filename(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    name.contains("rime") && name.contains("lua") && lua_plugin_extension_matches(&name)
}

#[cfg(target_os = "macos")]
fn lua_plugin_extension_matches(name: &str) -> bool {
    name.ends_with(".dylib")
}

#[cfg(target_os = "linux")]
fn lua_plugin_extension_matches(name: &str) -> bool {
    name.contains(".so")
}

#[cfg(target_os = "windows")]
fn lua_plugin_extension_matches(name: &str) -> bool {
    name.ends_with(".dll")
}

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
fn dedupe_paths(paths: Vec<PathBuf>) -> Vec<PathBuf> {
    let mut deduped = Vec::new();
    for path in paths {
        if !deduped.iter().any(|existing| existing == &path) {
            deduped.push(path);
        }
    }
    deduped
}

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
fn lua_plugin_load_error(candidates: &[PathBuf], attempted: &[String]) -> Result<(), String> {
    if attempted.is_empty() {
        Err(format!(
            "{} not found; checked: {}",
            lua_plugin_filenames().join(" or "),
            format_paths(candidates)
        ))
    } else {
        Err(format!(
            "could not load Lua plugin: {}",
            attempted.join("; ")
        ))
    }
}

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
fn format_paths(paths: &[PathBuf]) -> String {
    if paths.is_empty() {
        return "(no candidate paths)".to_string();
    }
    paths
        .iter()
        .map(|path| path.display().to_string())
        .collect::<Vec<_>>()
        .join(", ")
}

#[cfg(target_os = "windows")]
fn path_to_wide(path: &Path) -> Vec<u16> {
    use std::os::windows::ffi::OsStrExt;
    path.as_os_str().encode_wide().chain(Some(0)).collect()
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
unsafe fn dlerror_string() -> String {
    let error = dlerror();
    if error.is_null() {
        return "unknown error".to_string();
    }
    CStr::from_ptr(error).to_string_lossy().into_owned()
}

#[cfg(all(test, any(target_os = "macos", target_os = "linux")))]
mod unix_lua_plugin_tests {
    use super::*;

    #[test]
    fn loads_lua_plugin_from_configured_rime_lib_dir() {
        if std::env::var("RIME_LIB_DIR").is_err() {
            return;
        }
        let _rime = rime_api_lock();
        unsafe {
            if !lua_module_registered() {
                load_unix_lua_plugin().expect("load librime-lua plugin");
            }
        }
        assert!(crate::librime_lua_available());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn detects_octagram_plugin_from_configured_rime_lib_dir() {
        let Ok(lib_dir) = std::env::var("RIME_LIB_DIR") else {
            return;
        };
        if Path::new(&lib_dir)
            .join("rime-plugins/librime-octagram.dylib")
            .is_file()
        {
            let _rime = rime_api_lock();
            let registered = unsafe { octagram_module_registered() };
            assert!(crate::octagram_available());
            assert_eq!(unsafe { octagram_module_registered() }, registered);
        }
    }
}
