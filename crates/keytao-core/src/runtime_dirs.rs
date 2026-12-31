use std::{
    collections::HashSet,
    fs,
    path::{Path, PathBuf},
    sync::{LazyLock, Mutex},
};

pub(crate) const PREVIOUS_BUILD: &str = "previous-build";
pub(crate) const BUILD_GENERATION_MARKER: &str = ".keytao-build-current";
pub(crate) const BUILD_GENERATION_PREFIX: &str = ".keytao-build-";
static LOGGED_RESOLVE_FAILURES: LazyLock<Mutex<HashSet<(PathBuf, String)>>> =
    LazyLock::new(|| Mutex::new(HashSet::new()));

pub(crate) fn read_regular_file(path: &Path) -> Option<Vec<u8>> {
    fs::symlink_metadata(path).ok()?.is_file().then_some(())?;
    fs::read(path).ok()
}

/// librime directories resolved from the frontend's unchanged control root.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RuntimeDirs {
    pub user_data_dir: PathBuf,
    pub shared_data_dir: PathBuf,
    pub staging_dir: PathBuf,
    pub prebuilt_data_dir: PathBuf,
    pub active_package_key: Option<String>,
}

impl RuntimeDirs {
    pub const SETTINGS_FILE: &str = "keytao-runtime-settings.json";
    pub const MANIFEST_FILE: &str = ".keytao-runtime.json";
    pub const UNINSTALL_PENDING: &str = ".keytao-uninstall-pending";
    pub const MIGRATION_MARKER: &str = "runtime/.keytao-migration.json";
    pub const MIGRATION_VERSION: u64 = 1;
    pub const PUBLIC_PACKAGE_FILE: &str = ".keytao-public-package";

    pub fn needs_migration(control_root: &Path) -> bool {
        match Self::raw_migration_version(control_root) {
            Some(version) => version < Self::MIGRATION_VERSION,
            None => Self::has_legacy_data(control_root),
        }
    }

    fn has_legacy_data(control_root: &Path) -> bool {
        use std::io::ErrorKind::NotFound;

        [
            "build",
            "prebuilt",
            "default.yaml",
            "default.custom.yaml",
            "default-custom.yaml",
            "user.yaml",
            "rime.lua",
            "lua",
            "custom_phrase.txt",
            crate::ACTIVE_SCHEME_MANIFEST,
            crate::SCHEMA_SWITCH_REQUEST_FILE,
        ]
        .iter()
        .any(|name| {
            fs::symlink_metadata(control_root.join(name))
                .err()
                .is_none_or(|error| error.kind() != NotFound)
        })
            || match fs::read_dir(control_root) {
                Ok(mut entries) => entries.any(|entry| {
                    entry.map_or(true, |entry| {
                        entry.file_name().to_str().is_some_and(|name| {
                            let lower = name.to_ascii_lowercase();
                            matches!(
                                lower.as_str(),
                                "build"
                                    | "prebuilt"
                                    | "default.yaml"
                                    | "default.custom.yaml"
                                    | "default-custom.yaml"
                                    | "user.yaml"
                                    | "rime.lua"
                                    | "lua"
                                    | "custom_phrase.txt"
                            ) || lower.ends_with(".schema.yaml")
                                || lower.ends_with(".custom.yaml")
                                || lower.ends_with(".userdb")
                                || lower.ends_with(".userdb.txt")
                        })
                    })
                }),
                Err(error) => error.kind() != NotFound,
            }
    }

    pub fn resolve(control_root: &Path, shared: &Path) -> Result<Self, String> {
        if Self::needs_migration(control_root) {
            return Ok(Self::flat(control_root, shared));
        }
        if let Some(key) = Self::active_package_key(control_root) {
            return Self::resolve_package(control_root, shared, &key).map_err(|reason| {
                let error = format!(
                    "cannot resolve isolated runtime for active package {key:?}: {reason}"
                );
                if crate::lock_ignore_poison(&LOGGED_RESOLVE_FAILURES)
                    .insert((control_root.to_path_buf(), key.clone()))
                {
                    crate::rt_log!(
                        crate::Level::Info,
                        "error",
                        "runtime_resolve_failed",
                        root = control_root.to_string_lossy(),
                        error = &error
                    );
                    eprintln!("KeyTao {}: {error}", control_root.display());
                }
                error
            });
        }
        let runtime = control_root.join("runtime");
        let unselected = runtime.join(".unselected");
        if [&runtime, &unselected]
            .into_iter()
            .any(|path| fs::symlink_metadata(path).is_ok_and(|meta| !meta.is_dir()))
        {
            return Err("invalid unselected runtime directory".into());
        }
        let shared = if control_root == shared {
            &unselected
        } else {
            shared
        };
        Ok(Self::flat(&unselected, shared))
    }

    pub fn active_package_key(control_root: &Path) -> Option<String> {
        let migration = Self::migration_marker(control_root);
        let version = migration.as_ref().and_then(|marker| marker["version"].as_u64());
        Self::package_stores(control_root)
            .find_map(|store| manifest_package_key(&store, version))
            .or_else(|| {
                let marker = migration?;
                marker["runtime_package"].as_str().map(|key| Some(key.to_owned()))
            })
            .flatten()
    }

    pub(crate) fn migration_version(control_root: &Path) -> Option<u64> {
        Self::migration_marker(control_root)?["version"].as_u64()
    }

    pub fn migration_complete(control_root: &Path) -> bool {
        Self::migration_version(control_root).is_some()
    }

    fn raw_migration_version(control_root: &Path) -> Option<u64> {
        let path = control_root.join(Self::MIGRATION_MARKER);
        fs::symlink_metadata(path.parent()?).ok()?.is_dir().then_some(())?;
        let marker: serde_json::Value = serde_json::from_slice(&read_regular_file(&path)?).ok()?;
        marker["version"].as_u64()
    }

    fn migration_marker(control_root: &Path) -> Option<serde_json::Value> {
        let path = control_root.join(Self::MIGRATION_MARKER);
        fs::symlink_metadata(path.parent()?).ok()?.is_dir().then_some(())?;
        let marker: serde_json::Value = serde_json::from_slice(&read_regular_file(&path)?).ok()?;
        (marker["version"].as_u64()? == Self::MIGRATION_VERSION).then_some(marker)
    }

    pub(crate) fn flat_active_package_key(control_root: &Path) -> Option<String> {
        let local = control_root.join(crate::ACTIVE_SCHEME_MANIFEST);
        Self::package_stores(control_root)
            .map(|store| store.join("active-manifest.json"))
            .chain([local])
            .find_map(|path| {
                let manifest: serde_json::Value =
                    serde_json::from_slice(&read_regular_file(&path)?).ok()?;
                ["scheme_key", "key", "active_package"]
                    .iter()
                    .filter_map(|field| manifest[*field].as_str())
                    .find(|key| !key.is_empty())
                    .map(str::to_owned)
            })
    }

    pub fn for_package(control_root: &Path, shared: &Path, key: &str) -> Option<Self> {
        Self::resolve_for_package(control_root, shared, key).ok()
    }

    pub fn resolve_for_package(
        control_root: &Path,
        shared: &Path,
        key: &str,
    ) -> Result<Self, String> {
        Self::resolve_package(control_root, shared, key)
    }

    fn resolve_package(control_root: &Path, shared: &Path, key: &str) -> Result<Self, String> {
        if key.starts_with("builtin/") {
            return Self::isolated(control_root, shared, None, key);
        }
        Self::isolated_user_data_dir(control_root, key)
            .ok_or("invalid package key or runtime directory")?;
        let mut stores = Self::package_stores(control_root);
        let first = stores.next().ok_or("missing package store")?;
        let result = Self::isolated(control_root, shared, Some(&first), key);
        if result.is_err() && !package_exists(&first, key) {
            for store in stores {
                if package_exists(&store, key) {
                    return Self::isolated(control_root, shared, Some(&store), key);
                }
            }
        }
        result
    }

    pub fn for_package_in_store(
        control_root: &Path,
        shared: &Path,
        data_root: &Path,
        key: &str,
    ) -> Option<Self> {
        Self::resolve_for_package_in_store(control_root, shared, data_root, key).ok()
    }

    pub fn resolve_for_package_in_store(
        control_root: &Path,
        shared: &Path,
        data_root: &Path,
        key: &str,
    ) -> Result<Self, String> {
        let store = crate::package_store::root(data_root);
        match fs::symlink_metadata(&store) {
            Ok(meta) if meta.is_dir() => Self::isolated(control_root, shared, Some(&store), key),
            Ok(_) => Err(format!(
                "package store is not a directory: {}",
                store.display()
            )),
            Err(error) => Err(format!(
                "missing package store {}: {error}",
                store.display()
            )),
        }
    }

    pub(crate) fn app_data_root(control_root: &Path) -> Option<PathBuf> {
        (crate::default_user_data_dir().as_deref() == Some(control_root))
            .then(|| dirs::data_local_dir().map(|root| root.join("ink.rea.keytao-app")))
            .flatten()
    }

    pub(crate) fn package_stores(control_root: &Path) -> impl Iterator<Item = PathBuf> {
        std::iter::once(crate::package_store::root(control_root))
            .chain(Self::app_data_root(control_root).map(|root| crate::package_store::root(&root)))
            .filter(|store| fs::symlink_metadata(store).is_ok_and(|entry| entry.is_dir()))
    }

    pub(crate) fn package_shared(&self) -> Option<&Path> {
        self.active_package_key
            .as_ref()
            .map(|_| self.shared_data_dir.as_path())
    }

    pub fn isolated_user_data_dir(control_root: &Path, key: &str) -> Option<PathBuf> {
        let name = key.strip_prefix("builtin/").unwrap_or(key);
        if name.is_empty()
            || !name.bytes().all(|byte| {
                byte.is_ascii_lowercase() || byte.is_ascii_digit() || matches!(byte, b'-' | b'_')
            })
        {
            return None;
        }
        let mut path = control_root.to_path_buf();
        for part in std::iter::once("runtime").chain(key.split('/')) {
            path.push(part);
            if fs::symlink_metadata(&path).is_ok_and(|entry| !entry.is_dir()) {
                return None;
            }
        }
        Some(path)
    }

    fn isolated(
        control_root: &Path,
        shared: &Path,
        store: Option<&Path>,
        key: &str,
    ) -> Result<Self, String> {
        let user_data_dir = Self::isolated_user_data_dir(control_root, key)
            .ok_or("invalid package key or runtime directory")?;
        match fs::symlink_metadata(user_data_dir.join(Self::UNINSTALL_PENDING)) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            _ => return Err("package runtime is pending uninstall".into()),
        }
        let staging_dir = runtime_build_dir(&user_data_dir)?;
        let runtime_prebuilt = user_data_dir.join("prebuilt");
        if [&staging_dir, &runtime_prebuilt]
            .into_iter()
            .any(|path| fs::symlink_metadata(path).is_ok_and(|entry| !entry.is_dir()))
        {
            return Err("runtime build or prebuilt directory is invalid".into());
        }
        let shared_data_dir = if key.starts_with("builtin/") {
            // An uncommitted migration still has legacy files at the control root.
            if shared == control_root || shared.as_os_str().is_empty() {
                let bundled = control_root.join("rime-data");
                if bundled.join("default.yaml").is_file() {
                    bundled
                } else {
                    PathBuf::from(crate::default_shared_data_dir())
                }
            } else {
                shared.to_path_buf()
            }
        } else {
            package_files_dir(store.ok_or("missing package store")?, key)?
        };
        let package_build = shared_data_dir.join("build");
        let prebuilt_data_dir = if package_build.is_dir() {
            package_build
        } else {
            runtime_prebuilt
        };
        Ok(Self {
            staging_dir,
            user_data_dir,
            shared_data_dir,
            prebuilt_data_dir,
            active_package_key: Some(key.to_owned()),
        })
    }

    pub fn flat(control_root: &Path, shared: &Path) -> Self {
        Self {
            user_data_dir: control_root.to_path_buf(),
            shared_data_dir: shared.to_path_buf(),
            staging_dir: control_root.join("build"),
            prebuilt_data_dir: shared.join(if control_root == shared {
                "prebuilt"
            } else {
                "build"
            }),
            active_package_key: None,
        }
    }

    pub fn build_dir(user_dir: &Path) -> Result<PathBuf, String> {
        runtime_build_dir(user_dir)
    }

    #[cfg(any(
        target_os = "linux",
        target_os = "windows",
        target_os = "macos",
        target_os = "android",
        target_os = "ios"
    ))]
    pub(crate) fn with_rime_traits<T>(
        &self,
        log_dir: &Path,
        action: impl FnOnce(librime_sys::RimeTraits) -> T,
    ) -> Result<T, String> {
        let user = librime_cstring(&self.user_data_dir, "user data")?;
        let shared = librime_cstring(&self.shared_data_dir, "shared data")?;
        let staging = librime_cstring(&self.staging_dir, "staging")?;
        let prebuilt = librime_cstring(&self.prebuilt_data_dir, "prebuilt data")?;
        let log = librime_cstring(log_dir, "log")?;
        librime_sys::rime_struct!(traits: librime_sys::RimeTraits);
        traits.user_data_dir = user.as_ptr();
        traits.shared_data_dir = shared.as_ptr();
        traits.staging_dir = staging.as_ptr();
        traits.prebuilt_data_dir = prebuilt.as_ptr();
        traits.log_dir = log.as_ptr();
        // Keep directory strings alive until librime has consumed the traits.
        Ok(action(traits))
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) fn librime_cstring(path: &Path, role: &str) -> Result<std::ffi::CString, String> {
    let compatible = librime_compatible_path(path, role)?;
    std::ffi::CString::new(compatible.to_string_lossy().as_bytes())
        .map_err(|_| format!("librime {role} path contains a NUL byte: {}", path.display()))
}

#[cfg(any(
    target_os = "linux",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) fn librime_compatible_path(path: &Path, _role: &str) -> Result<PathBuf, String> {
    Ok(path.to_path_buf())
}

#[cfg(windows)]
pub(crate) fn librime_compatible_path(path: &Path, role: &str) -> Result<PathBuf, String> {
    resolve_librime_path_with(path, role, path_fits_windows_acp, |candidate| {
        short_path_via_existing_ancestor(candidate, Path::exists, windows_short_path)
    })
}

/// librime 1.19 and librime-lua pass `std::filesystem::path::string()` (the Windows ANSI
/// code page) to YAML, leveldb, Lua init, and `RimeGet*Dir*`, throwing C++ exceptions
/// across FFI when a path contains characters outside CP_ACP. Keep representable paths
/// unchanged; otherwise substitute the 8.3 short path, or refuse before calling librime.
#[cfg(any(windows, test))]
fn resolve_librime_path_with(
    path: &Path,
    role: &str,
    fits_ansi: impl Fn(&Path) -> bool,
    short_path: impl Fn(&Path) -> Result<PathBuf, String>,
) -> Result<PathBuf, String> {
    if fits_ansi(path) {
        return Ok(path.to_path_buf());
    }
    let shortened = short_path(path).map_err(|reason| {
        format!(
            "librime {role} path '{}' contains characters outside the Windows ANSI code page and cannot be converted to an 8.3 short path: {reason}",
            path.display()
        )
    })?;
    if fits_ansi(&shortened) {
        return Ok(shortened);
    }
    Err(format!(
        "librime {role} path '{}' contains characters outside the Windows ANSI code page and has no usable 8.3 short path (8.3 short names may be disabled on this volume)",
        path.display()
    ))
}

#[cfg(any(windows, test))]
fn short_path_via_existing_ancestor(
    path: &Path,
    exists: impl Fn(&Path) -> bool,
    get_short: impl Fn(&Path) -> Result<PathBuf, String>,
) -> Result<PathBuf, String> {
    let mut current = path;
    let mut tail = Vec::new();
    while !exists(current) {
        let Some(name) = current.file_name() else {
            return Err(format!("path does not exist: {}", path.display()));
        };
        tail.push(name.to_os_string());
        let Some(parent) = current.parent() else {
            return Err(format!("path does not exist: {}", path.display()));
        };
        current = parent;
    }
    let mut resolved = get_short(current)?;
    for component in tail.into_iter().rev() {
        resolved.push(component);
    }
    Ok(resolved)
}

#[cfg(windows)]
fn path_fits_windows_acp(path: &Path) -> bool {
    use std::os::windows::ffi::OsStrExt;
    use windows::core::PCSTR;
    use windows::Win32::Foundation::BOOL;
    use windows::Win32::Globalization::{
        CP_ACP, GetACP, WC_NO_BEST_FIT_CHARS, WideCharToMultiByte,
    };

    const CP_UTF8_ID: u32 = 65001;
    if unsafe { GetACP() } == CP_UTF8_ID {
        return true;
    }
    let wide: Vec<u16> = path.as_os_str().encode_wide().collect();
    if wide.is_empty() {
        return true;
    }
    let mut used_default = BOOL(0);
    let required = unsafe {
        WideCharToMultiByte(
            CP_ACP,
            WC_NO_BEST_FIT_CHARS,
            &wide,
            None,
            PCSTR::null(),
            Some(&mut used_default),
        )
    };
    if required <= 0 || used_default.as_bool() {
        return false;
    }
    let mut buffer = vec![0u8; required as usize];
    let written = unsafe {
        WideCharToMultiByte(
            CP_ACP,
            WC_NO_BEST_FIT_CHARS,
            &wide,
            Some(&mut buffer),
            PCSTR::null(),
            Some(&mut used_default),
        )
    };
    written > 0 && !used_default.as_bool()
}

#[cfg(windows)]
fn windows_short_path(path: &Path) -> Result<PathBuf, String> {
    use std::ffi::OsString;
    use std::os::windows::ffi::{OsStrExt, OsStringExt};
    use windows::core::PCWSTR;
    use windows::Win32::Storage::FileSystem::GetShortPathNameW;

    let wide: Vec<u16> = path
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();
    let mut cap = unsafe { GetShortPathNameW(PCWSTR(wide.as_ptr()), None) };
    if cap == 0 {
        return Err(std::io::Error::last_os_error().to_string());
    }
    loop {
        let mut buffer = vec![0u16; cap as usize];
        let written = unsafe { GetShortPathNameW(PCWSTR(wide.as_ptr()), Some(&mut buffer)) };
        if written == 0 {
            return Err(std::io::Error::last_os_error().to_string());
        }
        if written < cap {
            return Ok(PathBuf::from(OsString::from_wide(
                &buffer[..written as usize],
            )));
        }
        cap = written;
    }
}

pub(crate) fn package_files_dir(store: &Path, key: &str) -> Result<PathBuf, String> {
    let primary = if key.starts_with("local-") {
        "local"
    } else {
        "cloud"
    };
    let invalid = |path: &Path| {
        format!(
            "package files directory is missing, inaccessible or symlinked: {}",
            path.display()
        )
    };
    'namespace: for namespace in [primary, "addons"] {
        let mut package = store.to_path_buf();
        for part in [namespace, key] {
            package.push(part);
            match fs::symlink_metadata(&package) {
                Ok(metadata) if metadata.is_dir() => {}
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue 'namespace,
                _ => return Err(invalid(&package)),
            }
        }
        // Match materialization's preference for the primary package if it exists.
        let files = package.join("files");
        return if fs::symlink_metadata(&files).is_ok_and(|metadata| metadata.is_dir()) {
            Ok(files)
        } else {
            Err(invalid(&files))
        };
    }
    Err(invalid(&store.join(primary).join(key).join("files")))
}

fn manifest_package_key(store: &Path, migration_version: Option<u64>) -> Option<Option<String>> {
    let bytes = read_regular_file(&store.join("active-manifest.json"))?;
    let manifest: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
    if migration_version.is_some() && manifest["runtime_migration_version"].as_u64() != migration_version {
        return None;
    }
    match manifest.get("active_package")? {
        serde_json::Value::Null => Some(None),
        serde_json::Value::String(key) => Some(Some(key.clone())),
        _ => None,
    }
}

fn package_exists(store: &Path, key: &str) -> bool {
    [if key.starts_with("local-") { "local" } else { "cloud" }, "addons"]
        .into_iter()
        .any(|namespace| {
            let path = store.join(namespace);
            match fs::symlink_metadata(&path) {
                Ok(metadata) if metadata.is_dir() => fs::symlink_metadata(path.join(key))
                    .err()
                    .is_none_or(|error| error.kind() != std::io::ErrorKind::NotFound),
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => false,
                _ => true,
            }
        })
}

pub(crate) fn runtime_build_dir(user_dir: &Path) -> Result<PathBuf, String> {
    let marker = user_dir.join(BUILD_GENERATION_MARKER);
    match fs::symlink_metadata(&marker) {
        Ok(metadata) if metadata.is_file() => {
            let name = fs::read_to_string(&marker).map_err(|error| error.to_string())?;
            let valid = name.strip_prefix(BUILD_GENERATION_PREFIX).is_some_and(|suffix| {
                !suffix.is_empty()
                    && suffix.bytes().all(|byte| byte.is_ascii_digit() || byte == b'-')
            });
            let path = user_dir.join(&name);
            if !valid || !fs::symlink_metadata(&path).is_ok_and(|entry| entry.is_dir()) {
                return Err("invalid package build generation".into());
            }
            return Ok(path);
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        _ => return Err("invalid package build pointer".into()),
    }
    let build = user_dir.join("build");
    let previous = user_dir.join(PREVIOUS_BUILD);
    // Two renames may leave only the preserved build if the deployer exits between them.
    if fs::symlink_metadata(&build).is_err_and(|error| error.kind() == std::io::ErrorKind::NotFound)
        && fs::symlink_metadata(&previous).is_ok_and(|entry| entry.is_dir())
    {
        return Ok(previous);
    }
    Ok(build)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_isolation_waits_for_legacy_migration() {
        let (fixture, files) = active_package_fixture("default-isolation");
        let root = fixture.as_path();
        let manifest = crate::package_store::active_manifest(root);
        fs::remove_file(&manifest).unwrap();
        fs::write(root.join("installation.yaml"), "sync_dir: sync\n").unwrap();
        assert_eq!(
            RuntimeDirs::resolve(root, root).unwrap().staging_dir,
            root.join("runtime/.unselected/build"),
        );
        fs::write(&manifest, br#"{"active_package":"package"}"#).unwrap();
        fs::create_dir(files).unwrap();
        assert!(!RuntimeDirs::needs_migration(root));
        assert_eq!(
            RuntimeDirs::resolve(root, root).unwrap().user_data_dir,
            root.join("runtime/package"),
        );

        // A legacy package without a build must still wait for a committed migration.
        let legacy_schema = root.join("legacy.schema.yaml");
        fs::write(&legacy_schema, "").unwrap();
        assert!(RuntimeDirs::needs_migration(root));
        assert_eq!(
            RuntimeDirs::resolve(root, root).unwrap(),
            RuntimeDirs::flat(root, root),
        );
        fs::remove_file(legacy_schema).unwrap();
        fs::create_dir(root.join("build")).unwrap();
        assert!(RuntimeDirs::needs_migration(root));

        fs::create_dir(root.join("runtime")).unwrap();
        let stamp = crate::ReloadStamp::write_package(root, "package").unwrap();
        let gate = crate::ReloadStampGate::new(root);
        let mut cache = crate::ReloadStampCache::default();
        let legacy_signature = cache.signature_at(&stamp).unwrap();
        fs::write(
            root.join(RuntimeDirs::MIGRATION_MARKER),
            br#"{"version":1,"runtime_package":"package"}"#,
        )
        .unwrap();
        assert!(!RuntimeDirs::needs_migration(root));
        assert!(gate.pending().is_some());
        assert_ne!(cache.signature_at(&stamp).unwrap(), legacy_signature);
        assert_eq!(
            RuntimeDirs::resolve(root, root).unwrap().user_data_dir,
            root.join("runtime/package"),
        );

        fs::write(
            manifest,
            br#"{"active_package":null,"runtime_migration_version":1}"#,
        )
        .unwrap();
        assert_eq!(RuntimeDirs::active_package_key(root), None);
        assert_ne!(RuntimeDirs::resolve(root, root).unwrap().user_data_dir, root);
        fs::remove_dir_all(fixture).unwrap();
    }

    #[test]
    fn flat_layout_matches_platform_golden_paths() {
        #[cfg(target_os = "macos")]
        let (root, shared) = ("/sample/Library/keytao", "/sample/Resources/rime-data");
        #[cfg(target_os = "windows")]
        let (root, shared) = ("C:/sample/keytao", "C:/sample/rime-data");
        #[cfg(target_os = "linux")]
        let (root, shared) = ("/sample/.local/share/keytao", "/sample/share/rime-data");
        #[cfg(target_os = "android")]
        let (root, shared) = (
            "/sample/android/files/keytao",
            "/sample/android/files/rime-data",
        );
        #[cfg(target_os = "ios")]
        let (root, shared) = ("/sample/ios/group/keytao", "/sample/ios/rime-data");
        #[cfg(not(any(
            target_os = "macos",
            target_os = "windows",
            target_os = "linux",
            target_os = "android",
            target_os = "ios"
        )))]
        let (root, shared) = ("sample/keytao", "sample/rime-data");
        let root = Path::new(root);
        for shared in [Path::new(shared), root] {
            assert_eq!(
                RuntimeDirs::flat(root, shared),
                RuntimeDirs {
                    user_data_dir: root.into(),
                    shared_data_dir: shared.into(),
                    staging_dir: root.join("build"),
                    prebuilt_data_dir: if root == shared {
                        root.join("prebuilt")
                    } else {
                        shared.join("build")
                    },
                    active_package_key: None,
                }
            );
        }
    }

    #[test]
    fn shared_control_root_keeps_separate_prebuilt_directory() {
        let root = Path::new("sample/keytao");
        let dirs = RuntimeDirs::flat(root, root);
        assert_eq!(dirs.user_data_dir, root);
        assert_eq!(dirs.shared_data_dir, root);
        assert_eq!(dirs.staging_dir, Path::new("sample/keytao/build"));
        assert_eq!(dirs.prebuilt_data_dir, Path::new("sample/keytao/prebuilt"));
        assert_eq!(dirs.active_package_key, None);
    }

    fn active_package_fixture(label: &str) -> (PathBuf, PathBuf) {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!(
            "keytao-runtime-{label}-{}-{now}",
            std::process::id()
        ));
        let store = crate::package_store::root(&root);
        let package = store.join("cloud/package");
        fs::create_dir_all(&package).unwrap();
        fs::write(
            store.join("active-manifest.json"),
            br#"{"active_package":"package"}"#,
        )
        .unwrap();
        (root, package.join("files"))
    }

    #[test]
    fn isolated_active_package_rejects_missing_files_directory() {
        let (root, files) = active_package_fixture("missing-files");
        let addon_files = crate::package_store::root(&root).join("addons/package/files");
        fs::create_dir_all(&addon_files).unwrap();
        let missing = RuntimeDirs::resolve(&root, &root);
        fs::create_dir(&files).unwrap();
        let present = RuntimeDirs::resolve(&root, &root);
        fs::remove_dir_all(files.parent().unwrap()).unwrap();
        let addon = RuntimeDirs::resolve(&root, &root);
        fs::remove_dir_all(root).unwrap();

        let error = missing.unwrap_err();
        assert!(error.contains("active package \"package\""));
        assert!(error.contains("package files directory"));
        assert_eq!(present.unwrap().shared_data_dir, files);
        assert_eq!(addon.unwrap().shared_data_dir, addon_files);
    }

    #[cfg(unix)]
    #[test]
    fn isolated_active_package_rejects_symlinked_files_directory() {
        let (root, files) = active_package_fixture("symlink-files");
        let target = root.join("external-files");
        fs::create_dir(&target).unwrap();
        std::os::unix::fs::symlink(target, files).unwrap();
        let resolved = RuntimeDirs::resolve(&root, &root);
        fs::remove_dir_all(root).unwrap();

        let error = resolved.unwrap_err();
        assert!(error.contains("active package \"package\""));
        assert!(error.contains("symlinked"));
    }

    #[test]
    fn librime_path_keeps_ansi_paths_and_uses_short_name_or_errors_otherwise() {
        let ascii_only = |p: &Path| p.to_string_lossy().is_ascii();

        // Representable path stays byte-for-byte unchanged without invoking short-path lookup.
        let plain = Path::new("/tmp/keytao/plain");
        let kept = resolve_librime_path_with(plain, "user data", ascii_only, |_| {
            panic!("short_path must not be called for representable paths")
        })
        .unwrap();
        assert_eq!(kept, plain);

        // Non-representable path resolves through 8.3 short name when available.
        let unicode = Path::new("/tmp/用户 𠮷/runtime");
        let short = Path::new("/tmp/5C9D~1/runtime");
        let converted = resolve_librime_path_with(unicode, "user data", ascii_only, |p| {
            assert_eq!(p, unicode);
            Ok(short.to_path_buf())
        })
        .unwrap();
        assert_eq!(converted, short);

        // When 8.3 short names are disabled on the volume, GetShortPathNameW returns the
        // unchanged long path; we must return an explicit error rather than calling librime.
        let no_short =
            resolve_librime_path_with(unicode, "staging", ascii_only, |p| Ok(p.to_path_buf()))
                .unwrap_err();
        assert!(no_short.contains("staging"), "{no_short}");
        assert!(no_short.contains("8.3 short path"), "{no_short}");

        // OS failure during short-path resolution surfaces the underlying reason.
        let failed = resolve_librime_path_with(unicode, "log", ascii_only, |_| {
            Err("access denied".into())
        })
        .unwrap_err();
        assert!(failed.contains("log"), "{failed}");
        assert!(failed.contains("access denied"), "{failed}");

        // Non-existent ASCII tail (such as `prebuilt`) shortens its existing ancestor.
        let prebuilt = Path::new("/tmp/用户 𠮷/runtime/prebuilt");
        let existing = Path::new("/tmp/用户 𠮷/runtime");
        let via_ancestor = resolve_librime_path_with(prebuilt, "prebuilt data", ascii_only, |p| {
            short_path_via_existing_ancestor(
                p,
                |candidate| candidate == existing,
                |ancestor| {
                    assert_eq!(ancestor, existing);
                    Ok(short.to_path_buf())
                },
            )
        })
        .unwrap();
        assert_eq!(via_ancestor, short.join("prebuilt"));

        // Non-existent non-ANSI tail still fails after ancestor shortening.
        let missing_unicode = Path::new("/tmp/用户 𠮷/runtime/不存在");
        let err = resolve_librime_path_with(missing_unicode, "user data", ascii_only, |p| {
            short_path_via_existing_ancestor(
                p,
                |candidate| candidate == existing,
                |_| Ok(short.to_path_buf()),
            )
        })
        .unwrap_err();
        assert!(err.contains("8.3 short path"), "{err}");
    }
}
