use crate::{
    rime,
    runtime_dirs::{
        BUILD_GENERATION_MARKER, BUILD_GENERATION_PREFIX, PREVIOUS_BUILD, runtime_build_dir,
    },
    DeployProgress, DeployStep, RuntimeDirs,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    fs, io,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

pub const PACKAGE_TARGETS_ENV: &str = "KEYTAO_DEPLOY_PACKAGES";
const STAGE: &str = ".keytao-deploy-stage";
pub const STAGED_INPUTS_PREFIX: &str = ".keytao-inputs-";
pub const STAGED_INPUTS_MANIFEST: &str = ".edits.json";
const RECEIPT: &str = ".keytao-desktop-inputs.json";
const INPUT_CACHE: &str = ".keytao-package-input-cache.json";
const INPUT_FILES_CACHE: &str = ".keytao-package-input-files.json";
const INPUT_CACHE_VERSION: u32 = 2;
const SCHEMA_RECEIPT: &str = ".keytao-schema-inputs.json";

#[doc(hidden)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct InputCheckCounters {
    pub files_hashed: u64,
    pub bytes_hashed: u64,
    pub dict_files_hashed: u64,
    pub full_checks: u64,
}

thread_local! {
    static FILES_HASHED: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    static BYTES_HASHED: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    static DICT_FILES_HASHED: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    static FULL_CHECKS_LOCAL: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    static FORCE_NO_CTIME: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    static TEST_LIBRIME_VERSION: std::cell::RefCell<Option<String>> = const { std::cell::RefCell::new(None) };
}

#[doc(hidden)]
pub fn set_force_no_ctime_for_test(force: bool) {
    FORCE_NO_CTIME.with(|c| c.set(force));
}

#[doc(hidden)]
pub fn set_librime_version_override_for_test(version: Option<String>) {
    TEST_LIBRIME_VERSION.with(|v| *v.borrow_mut() = version);
}

pub fn current_librime_version() -> Option<String> {
    if let Some(overridden) = TEST_LIBRIME_VERSION.with(|v| v.borrow().clone()) {
        return Some(overridden);
    }
    crate::librime_runtime_version()
}

#[allow(dead_code)]
fn apple_fs_keeps_ctime(fs_type: &str) -> bool {
    fs_type.eq_ignore_ascii_case("apfs") || fs_type.eq_ignore_ascii_case("hfs")
}

#[allow(dead_code)]
fn linux_fs_keeps_ctime(f_type: u64) -> bool {
    matches!(
        f_type,
        0xEF53        // ext2/ext3/ext4
        | 0x5846_5342 // xfs
        | 0x9123_683E // btrfs
        | 0xF2F5_2010 // f2fs
        | 0x0102_1994 // tmpfs
        | 0x2FC1_2FC1 // zfs
        | 0xCA45_1A4E // bcachefs
    )
}

#[allow(dead_code)]
fn windows_fs_keeps_ctime(fs_name: &str) -> bool {
    fs_name.eq_ignore_ascii_case("NTFS") || fs_name.eq_ignore_ascii_case("ReFS")
}

/// Decide by filesystem type (without writing probe files or caching across calls) whether
/// `dir` keeps `ctime` independently of `mtime`.
pub fn dir_keeps_ctime(dir: &Path) -> bool {
    if FORCE_NO_CTIME.with(std::cell::Cell::get) || !fs::metadata(dir).is_ok_and(|m| m.is_dir()) {
        return false;
    }
    #[cfg(any(target_os = "macos", target_os = "ios"))]
    {
        use std::{ffi::{CStr, CString}, os::unix::ffi::OsStrExt};
        let Ok(cpath) = CString::new(dir.as_os_str().as_bytes()) else {
            return false;
        };
        let mut st: libc::statfs = unsafe { std::mem::zeroed() };
        if unsafe { libc::statfs(cpath.as_ptr(), &mut st) } != 0 {
            return false;
        }
        let name = unsafe { CStr::from_ptr(st.f_fstypename.as_ptr()) }.to_string_lossy();
        apple_fs_keeps_ctime(&name)
    }
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        use std::{ffi::CString, os::unix::ffi::OsStrExt};
        let Ok(cpath) = CString::new(dir.as_os_str().as_bytes()) else {
            return false;
        };
        let mut st: libc::statfs = unsafe { std::mem::zeroed() };
        if unsafe { libc::statfs(cpath.as_ptr(), &mut st) } != 0 {
            return false;
        }
        #[cfg(target_pointer_width = "32")]
        let f_type = u64::from(st.f_type as u32);
        #[cfg(not(target_pointer_width = "32"))]
        let f_type = st.f_type as u64;
        linux_fs_keeps_ctime(f_type)
    }
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::{fs::OpenOptionsExt, io::AsRawHandle};
        use windows::Win32::{
            Foundation::HANDLE,
            Storage::FileSystem::{
                FILE_FLAG_BACKUP_SEMANTICS, FILE_READ_ATTRIBUTES, FILE_SHARE_DELETE,
                FILE_SHARE_READ, FILE_SHARE_WRITE, GetVolumeInformationByHandleW,
            },
        };
        let Ok(file) = fs::File::options()
            .access_mode(FILE_READ_ATTRIBUTES.0)
            .share_mode(FILE_SHARE_READ.0 | FILE_SHARE_WRITE.0 | FILE_SHARE_DELETE.0)
            .custom_flags(FILE_FLAG_BACKUP_SEMANTICS.0)
            .open(dir)
        else {
            return false;
        };
        let mut fs_name = [0u16; 64];
        if unsafe {
            GetVolumeInformationByHandleW(
                HANDLE(file.as_raw_handle()),
                None,
                None,
                None,
                None,
                Some(&mut fs_name),
            )
        }
        .is_err()
        {
            return false;
        }
        let len = fs_name.iter().position(|&c| c == 0).unwrap_or(fs_name.len());
        windows_fs_keeps_ctime(&String::from_utf16_lossy(&fs_name[..len]))
    }
    #[cfg(not(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "linux",
        target_os = "android",
        target_os = "windows"
    )))]
    {
        false
    }
}

#[doc(hidden)]
pub fn reset_input_check_counters() {
    FILES_HASHED.with(|c| c.set(0));
    BYTES_HASHED.with(|c| c.set(0));
    DICT_FILES_HASHED.with(|c| c.set(0));
    FULL_CHECKS_LOCAL.with(|c| c.set(0));
}

#[doc(hidden)]
pub fn input_check_counters() -> InputCheckCounters {
    InputCheckCounters {
        files_hashed: FILES_HASHED.with(|c| c.get()),
        bytes_hashed: BYTES_HASHED.with(|c| c.get()),
        dict_files_hashed: DICT_FILES_HASHED.with(|c| c.get()),
        full_checks: FULL_CHECKS_LOCAL.with(|c| c.get()),
    }
}

fn is_dict_path(path: &Path) -> bool {
    path.file_name()
        .and_then(|name| name.to_str())
        .is_some_and(|name| {
            let lower = name.to_ascii_lowercase();
            lower.ends_with(".dict.yaml") || lower.ends_with(".dict.yml")
        })
}
const DEPLOY_LOCK: &str = ".keytao-package-deploy.lock";
const MIGRATION_LOCK: &str = ".keytao-migration.lock";
const MATERIALIZE_LOCK: &str = ".keytao-materialize.lock";
pub const LEARNED_RESTORE_PREFIX: &str = ".learned-restore-";

// Lua scripts update these files while typing and learning phrases.
// shortcut: keep the paths explicit until scheme packages can declare mutable data.
pub const LUA_RUNTIME_STATE: &[&str] = &[
    "JD6_userdata/JD6_overrides.tsv",
    "JD6_userdata/JD6_usage.tsv",
    "JD6_userdata/JD6_usage_events.tsv",
    "lua/kc_count.txt",
    "lua/TJ/direct_pending.txt",
    "lua/TJ/stats.txt",
    "lua/TJ/stats.txt.tmp",
    "white_replace/whitkey_created.txt",
    "white_replace/whitkey_otj_stats.txt",
    "white_replace/whitkey_pinned.txt",
];

fn is_runtime_model_file(relative: &Path) -> bool {
    relative
        .file_name()
        .and_then(|name| name.to_str())
        .is_some_and(|name| {
            let lower = name.to_ascii_lowercase();
            lower.ends_with(".gram")
                || matches!(
                    name,
                    crate::MANAGED_SENTENCE_MODEL_FILE | crate::MANAGED_SENTENCE_25M_MODEL_FILE
                )
        })
}

pub fn is_learned_db_name(name: &str) -> bool {
    let l = name.to_ascii_lowercase();
    l.ends_with(".userdb")
        || l.ends_with(".userdb.txt")
        || l.ends_with(".userdb.kct")
        || l.ends_with(".leveldb")
}

/// Single classifier for learned and user-dictionary entries below a package runtime.
pub fn dictionary_data(relative: &str) -> bool {
    let lower = relative
        .replace('\\', "/")
        .trim_matches('/')
        .to_ascii_lowercase();
    if lower.is_empty() {
        return false;
    }
    match lower.split_once('/') {
        None => {
            is_learned_db_name(&lower)
                || matches!(
                    lower.as_str(),
                    "sync"
                        | ".keytao-dictionary"
                        | "custom_phrase.txt"
                        | "user_dict.txt"
                        | "keytao.user.remove.txt"
                        | "user.yaml"
                        | "installation.yaml"
                )
                || lower.ends_with("_user.txt")
                || lower.ends_with(".user.dict.yaml")
                || lower.ends_with(".user.dict.yml")
        }
        Some((first, rest)) => {
            first == "sync"
                || first == ".keytao-dictionary"
                || is_learned_db_name(first)
                || (first == "lua" && rest.split('/').any(is_learned_db_name))
        }
    }
}

pub fn dir_may_hold_learned(rel: &str) -> bool {
    let lower = rel.to_ascii_lowercase();
    lower == "lua"
        || lower.starts_with("lua/")
        || LUA_RUNTIME_STATE
            .iter()
            .any(|s| s.to_ascii_lowercase().starts_with(&format!("{lower}/")))
}

pub fn is_learned_runtime_path(rel: &str) -> bool {
    dictionary_data(rel)
        || LUA_RUNTIME_STATE
            .iter()
            .any(|s| rel.eq_ignore_ascii_case(s))
}

fn collect_learned_under(
    root: &Path,
    dir: &Path,
    prefix: Option<&str>,
    out: &mut Vec<PathBuf>,
) -> io::Result<()> {
    let entries = match fs::read_dir(dir) {
        Ok(e) => e,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e),
    };
    for entry in entries {
        let path = entry?.path();
        let meta = fs::symlink_metadata(&path)?;
        if meta.file_type().is_symlink() {
            continue;
        }
        let rel = path.strip_prefix(root).unwrap().to_path_buf();
        let rel_str = rel.to_string_lossy().replace('\\', "/");
        let full = match prefix {
            Some(p) => format!("{p}/{rel_str}"),
            None => rel_str,
        };
        if dictionary_data(&full)
            || (prefix.is_none()
                && LUA_RUNTIME_STATE
                    .iter()
                    .any(|s| full.eq_ignore_ascii_case(s)))
        {
            out.push(rel);
        } else if meta.is_dir() && (prefix.is_some() || dir_may_hold_learned(&full)) {
            collect_learned_under(root, &path, prefix, out)?;
        }
    }
    Ok(())
}

fn collect_learned_sorted(root: &Path, prefix: Option<&str>) -> io::Result<Vec<PathBuf>> {
    let mut out = Vec::new();
    collect_learned_under(root, root, prefix, &mut out)?;
    out.sort();
    Ok(out)
}
pub fn collect_learned_runtime_entries(runtime: &Path) -> io::Result<Vec<PathBuf>> {
    collect_learned_sorted(runtime, None)
}
pub fn collect_learned_lua_entries(lua_dir: &Path) -> io::Result<Vec<PathBuf>> {
    collect_learned_sorted(lua_dir, Some("lua"))
}

/// User-writable runtime inputs that package materialization should preserve.
/// Callers separately validate paths and filter reserved files.
pub fn preserves_runtime_data(relative: &Path) -> bool {
    let Some(name) = relative.file_name() else {
        return false;
    };
    let name = name.to_string_lossy().to_ascii_lowercase();
    let is_yaml = name.ends_with(".yaml") || name.ends_with(".yml");
    !is_yaml
        || matches!(name.as_str(), "user.dict.yaml" | "user.dict.yml")
        || name.ends_with(".user.dict.yaml")
        || name.ends_with(".user.dict.yml")
        || relative
            .iter()
            .next()
            .is_some_and(|part| part.eq_ignore_ascii_case("lua"))
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct PackageDeployTarget {
    pub package_key: String,
    pub package_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub materialize_error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub staged_inputs: Option<String>,
}

#[derive(Serialize, Deserialize)]
pub struct StagedInput {
    pub previous_sha256: Option<String>,
    pub replace: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum CompileMode {
    Full,
    ValidateOnly,
}

pub fn deploy_packages(
    control_root: &Path,
    shared: &Path,
    package_data_root: Option<&Path>,
    targets: &[PackageDeployTarget],
    mut progress: impl FnMut(DeployProgress),
) -> Result<(), String> {
    let _deploy = deploy_lock(control_root, true)?;
    if try_skip_all_packages(control_root, shared, package_data_root, targets, &mut progress)? {
        return Ok(());
    }
    crate::with_rime_finalized(|| {
        deploy_packages_with_mode(
            control_root,
            shared,
            package_data_root,
            targets,
            progress,
            true,
            |dirs, mode, steps| match mode {
                CompileMode::Full => rime::deploy_resolved_runtime(control_root, dirs, steps),
                CompileMode::ValidateOnly => {
                    rime::deploy_validate_only_resolved_runtime(control_root, dirs, steps)
                }
            },
        )
    })
}

pub fn all_targets_up_to_date(
    control_root: &Path,
    shared: &Path,
    package_data_root: Option<&Path>,
    targets: &[PackageDeployTarget],
) -> bool {
    let Ok(_deploy) = deploy_lock(control_root, false) else {
        return false;
    };
    targets_all_ready_locked(control_root, shared, package_data_root, targets)
}

/// Check (non-blocking deploy lock) if all targets are up to date; if so, emit the
/// expected `Materialize` + `Skip` progress events in active-first order and return `Ok(true)`.
pub fn try_skip_all_targets(
    control_root: &Path,
    shared: &Path,
    package_data_root: Option<&Path>,
    targets: &[PackageDeployTarget],
    progress: &mut impl FnMut(DeployProgress),
) -> Result<bool, String> {
    let Ok(_deploy) = deploy_lock(control_root, false) else {
        return Ok(false);
    };
    try_skip_all_packages(control_root, shared, package_data_root, targets, progress)
}

fn targets_all_ready_locked(
    control_root: &Path,
    shared: &Path,
    package_data_root: Option<&Path>,
    targets: &[PackageDeployTarget],
) -> bool {
    if targets.is_empty() || cfg!(target_os = "ios") {
        return false;
    }
    for target in targets {
        if target.materialize_error.is_some() || target.staged_inputs.is_some() {
            return false;
        }
        let Some(dirs) = package_data_root
            .and_then(|root| {
                RuntimeDirs::for_package_in_store(control_root, shared, root, &target.package_key)
            })
            .or_else(|| RuntimeDirs::for_package(control_root, shared, &target.package_key))
        else {
            return false;
        };
        let Ok(_mat) = lock(&dirs.user_data_dir.join(MATERIALIZE_LOCK), true) else {
            return false;
        };
        let versioned_build =
            use_versioned_build(cfg!(target_os = "windows"), dirs.active_package_key.as_deref());
        let build = if versioned_build {
            match runtime_build_dir(&dirs.user_data_dir) {
                Ok(b) => b,
                Err(_) => return false,
            }
        } else {
            let b = dirs.user_data_dir.join("build");
            if recover_build(&b).is_err() {
                return false;
            }
            b
        };
        if !has_published_package_build(&dirs) {
            return false;
        }
        match check_package_receipt(control_root, &dirs, &build) {
            Ok((_, true)) => {
                if versioned_build {
                    prune_versioned_builds(&dirs.user_data_dir);
                }
            }
            _ => return false,
        }
    }
    true
}

fn try_skip_all_packages(
    control_root: &Path,
    shared: &Path,
    package_data_root: Option<&Path>,
    targets: &[PackageDeployTarget],
    progress: &mut impl FnMut(DeployProgress),
) -> Result<bool, String> {
    let unique: HashSet<_> = targets.iter().map(|target| &target.package_key).collect();
    if targets.is_empty() || unique.len() != targets.len() {
        return Ok(false);
    }
    if !targets_all_ready_locked(control_root, shared, package_data_root, targets) {
        return Ok(false);
    }
    let active = RuntimeDirs::active_package_key(control_root)
        .or_else(|| package_data_root.and_then(RuntimeDirs::active_package_key));
    let mut ordered: Vec<_> = targets.iter().collect();
    ordered.sort_by_key(|target| active.as_deref() != Some(&target.package_key));
    let total = u32::try_from(ordered.len()).map_err(|error| error.to_string())?;
    for (offset, target) in ordered.iter().enumerate() {
        let queued = (offset == 0)
            .then(|| ordered[1..].iter().map(|t| t.package_key.clone()).collect())
            .unwrap_or_default();
        for (step, queued_package_keys) in
            [(DeployStep::Materialize, queued), (DeployStep::Skip, Vec::new())]
        {
            progress(DeployProgress {
                package_key: target.package_key.clone(),
                package_name: target.package_name.clone(),
                index: offset as u32 + 1,
                total,
                step,
                error: None,
                legacy_message: None,
                queued_package_keys,
            });
        }
    }
    Ok(true)
}

fn deploy_packages_with_mode(
    control_root: &Path,
    shared: &Path,
    package_data_root: Option<&Path>,
    targets: &[PackageDeployTarget],
    mut progress: impl FnMut(DeployProgress),
    allow_build_seeding: bool,
    mut compile: impl FnMut(&RuntimeDirs, CompileMode, &mut dyn FnMut(DeployStep)) -> Result<(), String>,
) -> Result<(), String> {
    let unique: HashSet<_> = targets.iter().map(|target| &target.package_key).collect();
    if targets.is_empty() || unique.len() != targets.len() {
        return Err("invalid package deployment targets".into());
    }
    let _hint = ProgressHint(control_root);
    let active = RuntimeDirs::active_package_key(control_root)
        .or_else(|| package_data_root.and_then(RuntimeDirs::active_package_key));
    let mut ordered: Vec<_> = targets.iter().collect();
    ordered.sort_by_key(|target| active.as_deref() != Some(&target.package_key));
    let total = u32::try_from(ordered.len()).map_err(|error| error.to_string())?;
    let mut failures = Vec::new();
    for (offset, target) in ordered.iter().enumerate() {
        let mut emit = |step, error| {
            let event = DeployProgress {
                package_key: target.package_key.clone(),
                package_name: target.package_name.clone(),
                index: offset as u32 + 1,
                total,
                step,
                error,
                legacy_message: None,
                queued_package_keys: if offset == 0 && step == DeployStep::Materialize {
                    ordered[1..]
                        .iter()
                        .map(|target| target.package_key.clone())
                        .collect()
                } else {
                    Vec::new()
                },
            };
            if matches!(
                step,
                DeployStep::Materialize
                    | DeployStep::Compile
                    | DeployStep::Validate
                    | DeployStep::Prune
            ) {
                let _ = crate::deployment_state::write_deploy_progress(control_root, &event);
            } else {
                crate::deployment_state::clear_deploy_progress(control_root);
            }
            progress(event);
        };
        emit(DeployStep::Materialize, None);
        let result = (|| {
            if let Some(error) = &target.materialize_error {
                return Err(error.clone());
            }
            let dirs = match package_data_root {
                Some(root) => RuntimeDirs::resolve_for_package_in_store(
                    control_root,
                    shared,
                    root,
                    &target.package_key,
                )
                .or_else(|store_err| {
                    RuntimeDirs::resolve_for_package(control_root, shared, &target.package_key)
                        .map_err(|fallback_err| format!("{store_err}; {fallback_err}"))
                }),
                None => RuntimeDirs::resolve_for_package(control_root, shared, &target.package_key),
            }
            .map_err(|reason| {
                format!("cannot resolve runtime for {}: {reason}", target.package_key)
            })?;
            deploy_package_with_mode(
                control_root,
                &dirs,
                target.staged_inputs.as_deref(),
                allow_build_seeding,
                |stage, mode| compile(stage, mode, &mut |step| emit(step, None)),
            )
        })();
        match result {
            Ok(step) => emit(step, None),
            Err(error) => {
                let message = if total == 1 {
                    &error
                } else {
                    // Detailed errors are sent separately to keep the batch reply short.
                    error.lines().next().unwrap_or("deployment failed")
                };
                failures.push(format!("{}: {message}", target.package_name));
                emit(DeployStep::Failed, Some(error));
            }
        }
    }
    if failures.is_empty() {
        Ok(())
    } else {
        Err(failures.join("\n"))
    }
}

struct ProgressHint<'a>(&'a Path);

impl Drop for ProgressHint<'_> {
    fn drop(&mut self) {
        crate::deployment_state::clear_deploy_progress(self.0);
    }
}

pub(crate) fn lock(path: &Path, wait: bool) -> Result<fs::File, String> {
    if fs::symlink_metadata(path).is_ok_and(|metadata| !metadata.is_file()) {
        return Err(format!("invalid deployment lock: {}", path.display()));
    }
    let file = fs::File::options()
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)
        .map_err(|error| format!("open deployment lock: {error}"))?;
    crate::lock_file(&file, wait).map_err(|error| format!("lock deployment: {error}"))?;
    Ok(file)
}

pub fn with_isolated_package_lock<T>(
    control_root: &Path,
    action: impl FnOnce() -> Result<T, String>,
) -> Result<T, String> {
    let _deploy = deploy_lock(control_root, true)?;
    action()
}

pub fn with_migration_lock<T>(
    control_root: &Path,
    action: impl FnOnce() -> Result<T, String>,
) -> Result<T, String> {
    let _migration = lock(&runtime_lock_directory(control_root)?.join(MIGRATION_LOCK), true)?;
    action()
}

fn deploy_lock(control_root: &Path, wait: bool) -> Result<fs::File, String> {
    lock(&runtime_lock_directory(control_root)?.join(DEPLOY_LOCK), wait)
}

fn runtime_lock_directory(control_root: &Path) -> Result<PathBuf, String> {
    let runtime = control_root.join("runtime");
    match fs::create_dir(&runtime) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
        Err(error) => return Err(error.to_string()),
    }
    if !fs::symlink_metadata(&runtime).is_ok_and(|metadata| metadata.is_dir()) {
        return Err("invalid isolated runtime directory".into());
    }
    Ok(runtime)
}

pub fn rime_build_cache_files(
    control_root: &Path,
    key: &str,
) -> Result<Option<Vec<PathBuf>>, String> {
    let Some(user) = RuntimeDirs::isolated_user_data_dir(control_root, key) else {
        return Ok(None);
    };
    let Ok(published) = runtime_build_dir(&user) else {
        return Ok(None);
    };
    let directories = std::collections::BTreeSet::from([
        published,
        user.join("build"),
        user.join(PREVIOUS_BUILD),
    ]);
    let files = (|| -> io::Result<Option<Vec<_>>> {
        let mut files = Vec::new();
        for directory in directories {
            match fs::symlink_metadata(&directory) {
                Ok(metadata) if metadata.is_dir() => {}
                Ok(_) => return Ok(None),
                Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
                Err(error) => return Err(error),
            }
            for entry in fs::read_dir(&directory)? {
                let entry = entry?;
                let name = entry.file_name();
                let Some(name) = name.to_str() else { return Ok(None) };
                let compiled = crate::build_prune::output_id(name).is_some_and(|id| {
                    let id = id.to_ascii_lowercase();
                    id != "user.dict" && !id.contains("userdb") && !id.contains(".user.dict")
                });
                let generated = compiled || matches!(name, RECEIPT | SCHEMA_RECEIPT | "default.yaml"
                    | crate::DEPLOYED_FILE | crate::DEPLOYING_FILE | crate::SKIPPED_SCHEMAS_FILE
                    | ".keytao-deploy-failed" | crate::build_cache::ARTIFACT_INDEX_FILE);
                if !generated || !entry.file_type()?.is_file() {
                    return Ok(None);
                }
                files.push(entry.path());
            }
        }
        files.sort_unstable_by_key(|path| {
            !matches!(path.file_name().and_then(|name| name.to_str()), Some(RECEIPT | crate::DEPLOYED_FILE))
        });
        Ok(Some(files))
    })();
    files.map_err(|error| format!("read Rime build cache: {error}"))
}

pub fn release_rime_build_cache(control_root: &Path, key: &str) -> Result<(), String> {
    let files = rime_build_cache_files(control_root, key)?
        .ok_or("编译目录含无法确认可重建的内容")?;
    let mut flat_builds = std::collections::BTreeSet::new();
    for file in files {
        if let Some(parent) = file.parent() {
            if matches!(
                parent.file_name().and_then(|name| name.to_str()),
                Some("build" | PREVIOUS_BUILD)
            ) {
                flat_builds.insert(parent.to_owned());
            }
        }
        crate::remove_rime_build_artifact(&file)?;
    }
    for directory in flat_builds {
        match fs::remove_dir(&directory) {
            Ok(()) => {}
            Err(error) if matches!(error.kind(), io::ErrorKind::NotFound | io::ErrorKind::DirectoryNotEmpty) => {}
            Err(error) => return Err(format!("remove {}: {error}", directory.display())),
        }
    }
    Ok(())
}

pub fn package_build_ready(control_root: &Path, dirs: &RuntimeDirs) -> bool {
    package_build_ready_in_store(control_root, None, dirs)
}

fn package_build_ready_in_store(
    control_root: &Path,
    data_root: Option<&Path>,
    dirs: &RuntimeDirs,
) -> bool {
    if crate::runtime_libjd::package_libjd_ready_in_store(
        control_root,
        data_root,
        dirs.active_package_key.as_deref(),
    ) {
        return true;
    }
    rime_package_build_ready(control_root, dirs)
}

pub fn rime_package_build_ready(control_root: &Path, dirs: &RuntimeDirs) -> bool {
    has_published_package_build(dirs) && package_receipt_matches(control_root, dirs)
}

pub(crate) fn has_published_package_build(dirs: &RuntimeDirs) -> bool {
    dirs.active_package_key.is_some()
        && dirs.staging_dir.join(RECEIPT).is_file()
        && crate::resolved_schema_install_state(dirs).deployed
}

/// The IME can select a committed build. Only the app can prepare an unready package.
pub fn switch_ready_package(control_root: &Path, shared: &Path, key: &str) -> Result<(), String> {
    switch_package(control_root, shared, None, key, None, true, false)
}

pub fn switch_ready_package_with_schema(
    control_root: &Path,
    shared: &Path,
    key: &str,
    schema_id: Option<&str>,
) -> Result<(), String> {
    switch_package(control_root, shared, None, key, schema_id, true, false)
}

pub fn switch_ready_package_in_store(
    control_root: &Path,
    shared: &Path,
    data_root: Option<&Path>,
    key: &str,
    schema_id: Option<&str>,
) -> Result<(), String> {
    switch_package(control_root, shared, data_root, key, schema_id, true, false)
}

pub(crate) fn try_switch_ready_package_with_schema(
    control_root: &Path,
    shared: &Path,
    key: &str,
    schema_id: Option<&str>,
    libjd_only: bool,
) -> Result<(), String> {
    switch_package(control_root, shared, None, key, schema_id, false, libjd_only)
}

fn switch_package(
    control_root: &Path,
    shared: &Path,
    data_root: Option<&Path>,
    key: &str,
    schema_id: Option<&str>,
    wait: bool,
    libjd_only: bool,
) -> Result<(), String> {
    let not_ready = || "请在键道 App 部署此方案包".to_owned();
    if RuntimeDirs::needs_migration(control_root) {
        return Err(not_ready());
    }
    let resolve = || {
        data_root
            .and_then(|data| RuntimeDirs::for_package_in_store(control_root, shared, data, key))
            .or_else(|| RuntimeDirs::for_package(control_root, shared, key))
            .ok_or_else(not_ready)
    };
    let _deploy = deploy_lock(control_root, wait)?;
    let libjd_ready =
        crate::runtime_libjd::package_libjd_ready_in_store(control_root, data_root, Some(key));
    if libjd_only && !libjd_ready {
        return Err("请在键道 App 转换此方案的词库".into());
    }
    let dirs = resolve()?;
    if !dirs.user_data_dir.is_dir() {
        if libjd_ready {
            fs::create_dir_all(&dirs.user_data_dir).map_err(|error| error.to_string())?;
        } else {
            return Err(not_ready());
        }
    }
    let _materialize = lock(&dirs.user_data_dir.join(MATERIALIZE_LOCK), wait)?;
    let dirs = resolve()?;
    if !package_build_ready_in_store(control_root, data_root, &dirs) {
        return Err(not_ready());
    }
    #[cfg(any(
        target_os = "macos",
        target_os = "linux",
        target_os = "windows",
        target_os = "android",
        target_os = "ios"
    ))]
    if libjd_only {
        use crate::jd_backend::{JdBackend, DEFAULT_PAGE_SIZE};

        let (dictionary, schema) =
            crate::runtime_libjd::imported_dictionary(control_root, data_root, Some(key))
                .ok_or("请在键道 App 转换此方案的词库")?;
        let library = crate::libjd::bundled_engine_library().ok_or("找不到内置 ime-jd 引擎")?;
        // Validation opens no context, so the current engine can keep serving keys.
        unsafe { JdBackend::prepare_dictionary(&library, &dictionary, DEFAULT_PAGE_SIZE, schema) }?;
    }
    if !libjd_ready {
        if let Some(schema_id) = schema_id.filter(|id| !id.is_empty()) {
            crate::persist_selected_schema_in_dirs(&dirs, schema_id)?;
        }
    }

    let path = crate::package_store::active_manifest(control_root);
    let parent = path.parent().unwrap();
    if !parent.exists() {
        fs::create_dir(parent).or_else(|error| {
            if error.kind() == io::ErrorKind::AlreadyExists { Ok(()) } else { Err(error) }
        }).map_err(|error| error.to_string())?;
    }
    if !fs::symlink_metadata(parent).is_ok_and(|metadata| metadata.is_dir()) {
        return Err("invalid active package store".into());
    }
    let previous = optional_file(&path)?;
    let mut manifest: serde_json::Map<String, serde_json::Value> = previous.as_deref()
        .map(serde_json::from_slice)
        .transpose()
        .map_err(|error| format!("read active package manifest: {error}"))?
        .unwrap_or_default();
    manifest.insert("active_package".into(), key.into());
    if let Some(version) = RuntimeDirs::migration_version(control_root) {
        manifest.insert("runtime_migration_version".into(), version.into());
    }
    // Reload readers retry if they observe the manifest before the stamp.
    crate::write_file_atomic(&path, &serde_json::to_vec(&manifest).map_err(|error| error.to_string())?)
        .map_err(|error| format!("write active package manifest: {error}"))?;
    if let Err(error) = crate::ReloadStamp::write_package(control_root, key) {
        let rollback = match previous {
            Some(bytes) => crate::write_file_atomic(&path, &bytes),
            None => fs::remove_file(&path),
        };
        return Err(match rollback {
            Ok(()) => error,
            Err(rollback) => format!("{error}; restore active package manifest: {rollback}"),
        });
    }
    let selected = if libjd_ready {
        crate::runtime_libjd::package_libjd_schema_in_store(control_root, data_root, Some(key)).map(|schema| schema.id)
    } else {
        schema_id.map(str::to_owned).or_else(|| crate::resolved_deployed_schema_id(&dirs))
    };
    if let Some(id) = selected {
        crate::library_usage::activated(control_root, key, &id, !libjd_ready);
    }
    Ok(())
}

#[cfg(any(test, debug_assertions))]
thread_local! {
    static FAIL_SIBLING_RENAME: std::cell::Cell<(Option<usize>, usize)> = const { std::cell::Cell::new((None, 0)) };
}

#[cfg(any(test, debug_assertions))]
#[doc(hidden)]
pub fn set_fail_sibling_rename_step_for_test(step: Option<usize>) {
    FAIL_SIBLING_RENAME.with(|c| c.set((step, 0)));
}

pub fn sibling_key_for(key: &str) -> Option<&'static str> {
    match key {
        "keytao" => Some("builtin/keytao"),
        "builtin/keytao" => Some("keytao"),
        _ => None,
    }
}

/// Probe whether another process holds LevelDB's `LOCK` file.
/// POSIX `close()` drops all same-process `fcntl` locks on the inode, so callers
/// must only invoke this when this process holds zero open LevelDB instances.
#[cfg(unix)]
fn leveldb_lock_held(dir: &Path) -> io::Result<bool> {
    use std::os::fd::AsRawFd;
    let file = match fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(dir.join("LOCK"))
    {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e),
    };
    let mut fl: libc::flock = unsafe { std::mem::zeroed() };
    fl.l_type = libc::F_WRLCK as libc::c_short;
    fl.l_whence = libc::SEEK_SET as libc::c_short;
    if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETLK, &mut fl) } == -1 {
        return Err(io::Error::last_os_error());
    }
    Ok(fl.l_type != libc::F_UNLCK as libc::c_short)
}

fn is_real_dir(p: &Path) -> bool {
    fs::symlink_metadata(p).is_ok_and(|m| m.is_dir() && !m.file_type().is_symlink())
}

fn collect_missing_moves(
    sibling_dir: &Path,
    target_dir: &Path,
) -> io::Result<Vec<(PathBuf, PathBuf)>> {
    fn sync_moves(
        src_dir: &Path,
        dst_dir: &Path,
        out: &mut Vec<(PathBuf, PathBuf)>,
    ) -> io::Result<()> {
        for entry in fs::read_dir(src_dir)? {
            let entry = entry?;
            let (src, dst) = (entry.path(), dst_dir.join(entry.file_name()));
            let meta = fs::symlink_metadata(&src)?;
            if meta.file_type().is_symlink() {
                continue;
            }
            match fs::symlink_metadata(&dst) {
                Err(e) if e.kind() == io::ErrorKind::NotFound => out.push((src, dst)),
                Ok(dm) if meta.is_dir() && dm.is_dir() && !dm.file_type().is_symlink() => {
                    sync_moves(&src, &dst, out)?
                }
                Ok(_) => {}
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }
    let mut entries = collect_learned_runtime_entries(sibling_dir)?;
    entries.sort_by_key(|r| {
        (
            !r.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(is_learned_db_name),
            r.clone(),
        )
    });
    let mut out = Vec::new();
    for rel in entries {
        let (src, dst) = (sibling_dir.join(&rel), target_dir.join(&rel));
        if rel.to_string_lossy().eq_ignore_ascii_case("sync")
            && is_real_dir(&src)
            && is_real_dir(&dst)
        {
            sync_moves(&src, &dst, &mut out)?;
        } else if matches!(fs::symlink_metadata(&dst), Err(e) if e.kind() == io::ErrorKind::NotFound)
        {
            out.push((src, dst));
        }
    }
    Ok(out)
}

/// Move missing learned stores from the inactive sibling (`builtin/keytao` <-> `keytao`)
/// into the active package after librime is finalized and before it is initialized again.
pub(crate) fn reconcile_sibling_learned_data(
    control_root: &Path,
    runtime: &RuntimeDirs,
) -> Result<(), String> {
    debug_assert!(
        !rime::is_initialized(),
        "reconcile_sibling_learned_data requires librime finalized"
    );
    let Some(target_key) = runtime.active_package_key.as_deref() else {
        return Ok(());
    };
    let Some(sibling_key) = sibling_key_for(target_key) else {
        return Ok(());
    };
    let target_dir = &runtime.user_data_dir;
    let Some(sibling_dir) = RuntimeDirs::isolated_user_data_dir(control_root, sibling_key) else {
        return Ok(());
    };
    if !is_real_dir(target_dir)
        || !is_real_dir(&sibling_dir)
        || collect_missing_moves(&sibling_dir, target_dir)
            .map_err(|e| format!("scan sibling learned data: {e}"))?
            .is_empty()
    {
        return Ok(());
    }
    let (a, b) = if target_key < sibling_key {
        (target_dir.as_path(), sibling_dir.as_path())
    } else {
        (sibling_dir.as_path(), target_dir.as_path())
    };
    let (_l1, _l2) = (
        lock(&a.join(MATERIALIZE_LOCK), false)?,
        lock(&b.join(MATERIALIZE_LOCK), false)?,
    );
    let mut moved: Vec<(PathBuf, PathBuf)> = Vec::new();
    for (src, dst) in collect_missing_moves(&sibling_dir, target_dir)
        .map_err(|e| format!("scan sibling learned data: {e}"))?
    {
        let res = (|| -> io::Result<()> {
            #[cfg(any(test, debug_assertions))]
            if FAIL_SIBLING_RENAME.with(|c| {
                let (t, n) = c.get();
                c.set((t, n + 1));
                t == Some(n + 1)
            }) {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "injected sibling rename failure",
                ));
            }
            #[cfg(unix)]
            if is_real_dir(&src)
                && src
                    .file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(is_learned_db_name)
                && leveldb_lock_held(&src)?
            {
                return Err(io::Error::new(
                    io::ErrorKind::WouldBlock,
                    "sibling learned database is open",
                ));
            }
            if let Some(p) = dst.parent() {
                fs::create_dir_all(p)?;
            }
            fs::rename(&src, &dst)?;
            moved.push((dst.clone(), src.clone()));
            Ok(())
        })();
        if let Err(error) = res {
            for (d, s) in moved.into_iter().rev() {
                if let Some(p) = s.parent() {
                    let _ = fs::create_dir_all(p);
                }
                let _ = fs::rename(&d, &s);
            }
            return Err(format!(
                "move sibling learned data {}: {error}",
                src.display()
            ));
        }
    }
    Ok(())
}

/// Whether the inactive sibling still holds a learned database that the active
/// package does not have. Unreadable folders count as pending.
pub(crate) fn sibling_learned_db_pending(control_root: &Path, runtime: &RuntimeDirs) -> bool {
    let sibling = runtime
        .active_package_key
        .as_deref()
        .and_then(sibling_key_for)
        .and_then(|key| RuntimeDirs::isolated_user_data_dir(control_root, key))
        .filter(|dir| is_real_dir(dir));
    let is_db = |path: &Path| {
        path.file_name()
            .and_then(|name| name.to_str())
            .is_some_and(is_learned_db_name)
    };
    sibling.is_some_and(|dir| {
        collect_missing_moves(&dir, &runtime.user_data_dir)
            .map_or(true, |moves| moves.iter().any(|(source, _)| is_db(source)))
    })
}

/// Run `validate` on a staged copy of the package inputs, with the finished
/// build of `dirs`.
pub(crate) fn with_validation_stage(
    dirs: &RuntimeDirs,
    validate: impl FnOnce(&RuntimeDirs) -> Result<(), String>,
) -> Result<(), String> {
    let _lock = lock(&dirs.user_data_dir.join(MATERIALIZE_LOCK), true)?;
    let (_stage, staged) = prepare_stage_dir(&dirs.user_data_dir, dirs, &[])?;
    validate(&RuntimeDirs {
        staging_dir: dirs.staging_dir.clone(),
        ..staged
    })
}

fn prepare_stage_dir(
    user: &Path,
    dirs: &RuntimeDirs,
    edits: &[InputEdit],
) -> Result<(Stage, RuntimeDirs), String> {
    let stage = Stage::create(user.join(STAGE))?;
    walk_files(user, false, &mut |relative, path| {
        let copy = stage.0.join(relative);
        fs::create_dir_all(copy.parent().unwrap())?;
        // A compiler or Lua script can write its copy while the live IME is typing.
        // Grammar models (.gram) are large read-only files mapped by librime-octagram.
        if (!is_runtime_model_file(relative) && preserves_runtime_data(relative))
            || fs::hard_link(path, &copy).is_err()
        {
            crate::build_cache::clone_or_copy_isolated(path, &copy)?;
        }
        Ok(())
    })
    .map_err(|error| format!("stage deployment inputs: {error}"))?;
    let staged_dirs = RuntimeDirs {
        user_data_dir: stage.0.clone(),
        staging_dir: stage.0.join("build"),
        ..dirs.clone()
    };
    for edit in edits {
        edit.apply_staged(&stage.0, true)?;
    }
    Ok((stage, staged_dirs))
}

fn deploy_package_with_mode(
    control_root: &Path,
    dirs: &RuntimeDirs,
    staged_inputs: Option<&str>,
    allow_build_seeding: bool,
    mut compile: impl FnMut(&RuntimeDirs, CompileMode) -> Result<(), String>,
) -> Result<DeployStep, String> {
    let user = &dirs.user_data_dir;
    let _lock = lock(&user.join(MATERIALIZE_LOCK), true)?;
    let versioned_build =
        use_versioned_build(cfg!(target_os = "windows"), dirs.active_package_key.as_deref());
    let build = if versioned_build {
        runtime_build_dir(user)?
    } else {
        let build = user.join("build");
        recover_build(&build)?;
        build
    };
    let edits = staged_inputs
        .map(|name| read_input_edits(user, name))
        .transpose()?
        .unwrap_or_default();
    if edits.is_empty() && !cfg!(target_os = "ios") {
        let (_, matches) = check_package_receipt(control_root, dirs, &build)?;
        if matches {
            if versioned_build {
                prune_versioned_builds(user);
            }
            return Ok(DeployStep::Skip);
        }
    }
    let ctime_ok = dirs_keep_ctime(control_root, dirs);
    let live_runtime_stats = ctime_ok
        .then(|| input_stat_signature_runtime(control_root, dirs).ok())
        .flatten();
    let cutoff = ctime_ok.then(|| input_stat_cutoff().ok()).flatten();
    let mut file_hashes = load_cached_file_hashes(control_root, dirs);
    let mut hash_file = |path: &Path| {
        let before = cutoff.and_then(|cutoff| cacheable_input_stat(path, cutoff).ok());
        if let Some((stat, hash)) = file_hashes.get(path) {
            if before.as_ref() == Some(stat) {
                return Ok(*hash);
            }
        }
        let hash = file_hash(path)?;
        if let Some(stat) = before.filter(|stat| input_stat(path).is_ok_and(|after| &after == stat))
        {
            file_hashes.insert(path.to_path_buf(), (stat, hash));
        }
        Ok(hash)
    };
    if edits.is_empty() && cfg!(target_os = "ios") {
        let _ = input_signature(control_root, dirs, &mut hash_file)?;
    }
    let live_runtime_inputs = input_signature_runtime(control_root, dirs, &mut hash_file)?;

    let (mut stage, mut staged_dirs) = prepare_stage_dir(user, dirs, &edits)?;
    let inputs = if edits.is_empty() {
        live_runtime_inputs
    } else {
        input_signature_runtime(control_root, &staged_dirs, &mut hash_file)?
    };
    let compile_inputs = compile_signature_runtime(control_root, &staged_dirs, &mut hash_file)?;
    let user_words_current_before =
        staged_user_words_matches_control(control_root, dirs, &staged_dirs)?;
    let skip = !edits.is_empty()
        && !cfg!(target_os = "ios")
        && user_words_current_before
        && receipt_matches(&build, &inputs);
    let mut publish_receipt = true;
    if !skip {
        let prev_receipt = read_regular_bytes(&build.join(RECEIPT))
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Receipt>(&bytes).ok());
        let can_validate_only = allow_build_seeding
            && !cfg!(target_os = "ios")
            && build.is_dir()
            && previous_compile_inputs_match(&build, &compile_inputs);
        let validated_only = if can_validate_only {
            let attempt = crate::build_cache::seed_all_for_validate_only(
                &build,
                &staged_dirs.staging_dir,
            )
            .and_then(|()| compile(&staged_dirs, CompileMode::ValidateOnly));
            match attempt {
                Ok(()) => true,
                Err(_) => {
                    // Wipe the failed stage completely and rebuild cleanly from scratch.
                    drop(stage);
                    let (fresh_stage, fresh_dirs) = prepare_stage_dir(user, dirs, &edits)?;
                    stage = fresh_stage;
                    staged_dirs = fresh_dirs;
                    false
                }
            }
        } else {
            false
        };
        if !validated_only {
            if !can_validate_only
                && allow_build_seeding
                && !cfg!(target_os = "ios")
                && build.is_dir()
            {
                if let Some(ref prev) = prev_receipt {
                    crate::build_cache::seed_stage_build(
                        &staged_dirs,
                        &build,
                        &prev.outputs,
                        &mut hash_file,
                    );
                }
            }
            compile(&staged_dirs, CompileMode::Full)?;
        }
        let _ = crate::build_cache::record_stage_artifact_index(&staged_dirs, &mut hash_file);
        // Verify that the user dictionary compiled into this build is still the
        // current one before publishing a ready receipt.
        if !staged_user_words_matches_control(control_root, dirs, &staged_dirs)? {
            publish_receipt = false;
            let _ = fs::remove_file(staged_dirs.staging_dir.join(RECEIPT));
        }
    }
    let unchanged = live_runtime_stats.is_some_and(|before| {
        input_stat_signature_runtime(control_root, dirs).is_ok_and(|after| after == before)
    });
    if !unchanged
        && input_signature_runtime(control_root, dirs, &mut hash_file)? != live_runtime_inputs
    {
        return Err("package inputs changed during deployment".into());
    }
    for edit in &edits {
        if optional_file_sha256(&edit_path(user, &edit.relative)?)? != edit.previous_sha256 {
            return Err(format!(
                "package input changed during deployment: {}",
                edit.relative.display()
            ));
        }
    }
    let mut applied = 0;
    let publish: Result<_, String> = (|| {
        if !skip {
            // Flush compiled files in the private stage and the stage build folder before receipt.
            crate::build_cache::sync_stage_build_dir(&staged_dirs.staging_dir)
                .map_err(|error| format!("sync build outputs: {error}"))?;
            if publish_receipt {
                write_receipt_with_compile(
                    &staged_dirs.staging_dir,
                    inputs,
                    Some(compile_inputs),
                )?;
            }
        }
        let mut applied_dirs = std::collections::BTreeSet::new();
        if !skip && publish_receipt {
            applied_dirs.insert(staged_dirs.staging_dir.clone());
        }
        for edit in &edits {
            edit.apply_staged(user, false)?;
            applied += 1;
            let path = edit_path(user, &edit.relative)?;
            crate::build_cache::push_ancestor_dirs(&mut applied_dirs, user, &path);
        }
        if !skip || !edits.is_empty() {
            crate::build_cache::flush_and_commit_note(
                applied_dirs,
                user,
                |error| format!("sync runtime dir: {error}"),
                || {
                    if !skip {
                        if versioned_build {
                            promote_versioned_build(&staged_dirs.staging_dir, user)?;
                        } else {
                            promote_build(&staged_dirs.staging_dir, &build)?;
                        }
                        if !publish_receipt {
                            let _ = fs::remove_file(user.join(INPUT_CACHE));
                        }
                    }
                    Ok(())
                },
            )?;
        }
        Ok(if skip {
            DeployStep::Skip
        } else {
            DeployStep::Done
        })
    })();
    let _keep_stage_alive_until_publish_finishes = stage;
    if let Err(mut failure) = publish {
        for edit in edits[..applied].iter().rev() {
            if let Err(error) = edit.write_bytes(user, edit.previous.as_deref()) {
                failure.push_str(&format!(
                    "; restoring package input {}: {error}",
                    edit.relative.display()
                ));
            }
        }
        return Err(failure);
    }
    if skip && versioned_build {
        prune_versioned_builds(user);
    }
    for edit in &edits {
        if edit.staged_source.is_none()
            && edit.previous_sha256.is_some()
            && (edit.relative == Path::new("essay.txt") || edit.relative.starts_with("opencc"))
        {
            crate::rt_log!(
                crate::runtime_log::Level::Info,
                "app",
                "runtime_common_file_removed",
                path = user.join(&edit.relative).display().to_string()
            );
        }
    }
    if publish.is_ok() && !skip && publish_receipt {
        persist_deploy_input_cache(control_root, dirs, &file_hashes);
    }
    publish
}

struct InputEdit {
    relative: PathBuf,
    previous_sha256: Option<String>,
    previous: Option<Vec<u8>>,
    staged_source: Option<PathBuf>,
}

impl InputEdit {
    fn apply_staged(&self, root: &Path, compiling: bool) -> Result<(), String> {
        let path = edit_path(root, &self.relative)?;
        let result = if let Some(source) = &self.staged_source {
            if compiling
                && !is_runtime_model_file(&self.relative)
                && preserves_runtime_data(&self.relative)
            {
                fs::create_dir_all(path.parent().unwrap())
                    .and_then(|()| crate::build_cache::clone_or_copy_isolated(source, &path))
                    .map(|_| ())
            } else {
                link_or_copy_atomic(source, &path)
            }
        } else if path.exists() {
            fs::remove_file(&path)
        } else {
            Ok(())
        };
        result.map_err(|error| format!("write package input {}: {error}", path.display()))
    }

    fn write_bytes(&self, root: &Path, bytes: Option<&[u8]>) -> Result<(), String> {
        let path = edit_path(root, &self.relative)?;
        let result = if let Some(bytes) = bytes {
            fs::create_dir_all(path.parent().unwrap())
                .and_then(|()| crate::write_file_atomic(&path, bytes))
        } else if path.exists() {
            fs::remove_file(&path)
        } else {
            Ok(())
        };
        result.map_err(|error| format!("write package input {}: {error}", path.display()))
    }
}

fn link_or_copy_atomic(source: &Path, destination: &Path) -> io::Result<()> {
    let parent = destination.parent().unwrap();
    fs::create_dir_all(parent)?;
    let nonce = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let temp = parent.join(format!(
        ".keytao-link-{}-{nonce}",
        std::process::id()
    ));
    let _ = fs::remove_file(&temp);
    if fs::hard_link(source, &temp).is_ok() {
        if let Err(error) = fs::rename(&temp, destination) {
            let _ = fs::remove_file(&temp);
            return Err(error);
        }
        return Ok(());
    }
    let copy_result = (|| -> io::Result<()> {
        let mut input = io::BufReader::new(fs::File::open(source)?);
        let mut output = fs::File::create(&temp)?;
        io::copy(&mut input, &mut output)?;
        crate::build_cache::sync_open_file(&output)?;
        Ok(())
    })();
    if let Err(error) = copy_result {
        let _ = fs::remove_file(&temp);
        return Err(error);
    }
    if let Err(error) = fs::rename(&temp, destination) {
        let _ = fs::remove_file(&temp);
        return Err(error);
    }
    Ok(())
}

fn optional_file_sha256(path: &Path) -> Result<Option<String>, String> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_file() => file_hash(path)
            .map(|bytes| {
                let mut hex = String::with_capacity(64);
                for byte in bytes {
                    use std::fmt::Write;
                    let _ = write!(&mut hex, "{byte:02x}");
                }
                Some(hex)
            })
            .map_err(|error| error.to_string()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        _ => Err(format!("invalid package input: {}", path.display())),
    }
}

fn optional_file(path: &Path) -> Result<Option<Vec<u8>>, String> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_file() => {
            fs::read(path).map(Some).map_err(|error| error.to_string())
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        _ => Err(format!("invalid package input: {}", path.display())),
    }
}

fn read_input_edits(runtime: &Path, name: &str) -> Result<Vec<InputEdit>, String> {
    if !name
        .strip_prefix(STAGED_INPUTS_PREFIX)
        .is_some_and(|suffix| {
            !suffix.is_empty() && suffix.bytes().all(|byte| byte.is_ascii_alphanumeric())
        })
    {
        return Err("invalid package input stage name".into());
    }
    let stage = runtime.join(name);
    if !fs::symlink_metadata(&stage).is_ok_and(|metadata| metadata.is_dir()) {
        return Err(format!("invalid package input stage: {}", stage.display()));
    }
    let plan: BTreeMap<PathBuf, StagedInput> = serde_json::from_reader(
        regular_file(&stage.join(STAGED_INPUTS_MANIFEST)).map_err(|error| error.to_string())?,
    )
    .map_err(|error| error.to_string())?;
    let mut edits: Vec<_> = plan
        .into_iter()
        .map(|(relative, edit)| {
            let existing_path = edit_path(runtime, &relative)?;
            let actual_sha256 = optional_file_sha256(&existing_path)?;
            if actual_sha256 != edit.previous_sha256 {
                return Err(format!(
                    "package input changed before deployment: {}",
                    relative.display()
                ));
            }
            let previous = if actual_sha256.is_some() {
                optional_file(&existing_path)?
            } else {
                None
            };
            let staged_source = if edit.replace {
                let staged = edit_path(&stage, &relative)?;
                if !fs::symlink_metadata(&staged).is_ok_and(|meta| meta.is_file()) {
                    return Err(format!("missing staged package input: {}", relative.display()));
                }
                Some(staged)
            } else {
                None
            };
            Ok(InputEdit {
                relative,
                previous_sha256: edit.previous_sha256,
                previous,
                staged_source,
            })
        })
        .collect::<Result<_, String>>()?;
    edits.sort_by_key(|edit| is_materialization_metadata(&edit.relative));
    Ok(edits)
}

fn is_materialization_metadata(path: &Path) -> bool {
    path == Path::new(RuntimeDirs::MANIFEST_FILE)
        || path == Path::new(".keytao-runtime.pending.json")
}

fn edit_path(root: &Path, relative: &Path) -> Result<PathBuf, String> {
    use std::path::Component;

    let invalid = || format!("invalid package input path: {}", relative.display());
    let metadata = is_materialization_metadata(relative);
    let mut path = root.to_path_buf();
    let mut parts = relative.components().enumerate().peekable();
    if parts.peek().is_none() {
        return Err(invalid());
    }
    while let Some((index, part)) = parts.next() {
        let Component::Normal(part) = part else {
            return Err(invalid());
        };
        let part = part.to_str().ok_or_else(invalid)?;
        if part.contains(['\\', ':']) || part.ends_with(['.', ' ']) {
            return Err(invalid());
        }
        if !metadata {
            // Windows and default macOS volumes also resolve case variants of reserved paths.
            let is_nomedia = part == ".nomedia" && parts.peek().is_none();
            if !is_nomedia && excluded_input(&part.to_ascii_lowercase(), false, index == 0) {
                return Err(invalid());
            }
        }
        path.push(part);
        if fs::symlink_metadata(&path).is_ok_and(|metadata| {
            if parts.peek().is_some() {
                !metadata.is_dir()
            } else {
                !metadata.is_file()
            }
        }) {
            return Err(invalid());
        }
    }
    Ok(path)
}

struct Stage(PathBuf);

impl Stage {
    fn create(path: PathBuf) -> Result<Self, String> {
        remove_directory(&path).map_err(|error| format!("clear deployment stage: {error}"))?;
        fs::create_dir(&path).map_err(|error| format!("create deployment stage: {error}"))?;
        Ok(Self(path))
    }
}

impl Drop for Stage {
    fn drop(&mut self) {
        let _ = remove_directory(&self.0);
    }
}

fn remove_directory(path: &Path) -> io::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_dir() => fs::remove_dir_all(path),
        Ok(_) => Err(io::Error::other(format!(
            "not a directory: {}",
            path.display()
        ))),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

fn recover_build(build: &Path) -> Result<(), String> {
    let previous = build.with_file_name(PREVIOUS_BUILD);
    if fs::symlink_metadata(&previous).is_ok_and(|metadata| metadata.is_dir()) && !build.exists() {
        fs::rename(previous, build).map_err(|error| format!("restore previous build: {error}"))?;
    }
    Ok(())
}

fn use_versioned_build(windows: bool, package_key: Option<&str>) -> bool {
    windows && package_key.is_some()
}

fn promote_versioned_build(staged: &Path, user: &Path) -> Result<(), String> {
    use std::time::{SystemTime, UNIX_EPOCH};

    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|error| error.to_string())?
        .as_nanos();
    let name = format!("{BUILD_GENERATION_PREFIX}{}-{nonce}", std::process::id());
    let generation = user.join(&name);
    if generation.exists() {
        return Err("package build generation already exists".into());
    }
    fs::rename(staged, &generation).map_err(|error| format!("install build: {error}"))?;
    if let Err(error) =
        crate::write_file_atomic(&user.join(BUILD_GENERATION_MARKER), name.as_bytes())
    {
        let _ = remove_directory(&generation);
        return Err(format!("publish build: {error}"));
    }
    prune_versioned_builds(user);
    Ok(())
}

#[cfg(any(windows, test))]
pub(crate) struct VersionedBuildReader {
    build: PathBuf,
    receipt: Option<fs::File>,
}

#[cfg(any(windows, test))]
impl VersionedBuildReader {
    pub(crate) fn acquire(dirs: &RuntimeDirs) -> Result<Option<Self>, String> {
        let build = &dirs.staging_dir;
        if dirs.active_package_key.is_none() || !generated_build_name(build) {
            return Ok(None);
        }
        let receipt = regular_file(&build.join(RECEIPT)).map_err(|error| error.to_string())?;
        receipt
            .try_lock_shared()
            .map_err(|error| error.to_string())?;
        // The publisher may have switched generations while the reader was opening the receipt.
        // The build can belong to another folder than the learned words (sibling fallback).
        let owner = build.parent().ok_or("package build has no owner")?;
        if runtime_build_dir(owner)? != *build {
            return Err("package build changed while opening it".into());
        }
        Ok(Some(Self {
            build: build.clone(),
            receipt: Some(receipt),
        }))
    }
}

#[cfg(any(windows, test))]
impl Drop for VersionedBuildReader {
    fn drop(&mut self) {
        drop(self.receipt.take());
        if let Some(user) = self.build.parent() {
            let _ = remove_retired_build(user, &self.build);
        }
    }
}

fn generated_build_name(build: &Path) -> bool {
    build
        .file_name()
        .and_then(|name| name.to_str())
        .and_then(|name| name.strip_prefix(BUILD_GENERATION_PREFIX))
        .and_then(|name| name.split_once('-'))
        .is_some_and(|(pid, time)| {
            [pid, time]
                .into_iter()
                .all(|part| !part.is_empty() && part.bytes().all(|byte| byte.is_ascii_digit()))
        })
}

fn prune_versioned_builds(user: &Path) {
    if let Ok(entries) = fs::read_dir(user) {
        for entry in entries.flatten() {
            let build = entry.path();
            if generated_build_name(&build) {
                let _ = remove_retired_build(user, &build);
            }
        }
    }
}

/// Prune stale KeyTao-owned staging dirs and temp files older than a day under `runtime/`,
/// plus retired versioned builds, while respecting deploy and materialize locks.
pub fn prune_stale_deploy_artifacts(control_root: &Path) {
    prune_stale_deploy_artifacts_at(
        control_root,
        std::time::SystemTime::now(),
        std::time::Duration::from_secs(24 * 60 * 60),
    );
}

pub fn prune_stale_deploy_artifacts_at(
    control_root: &Path,
    now: std::time::SystemTime,
    max_age: std::time::Duration,
) {
    let Ok(meta) = fs::symlink_metadata(control_root) else {
        return;
    };
    if !meta.is_dir() || meta.file_type().is_symlink() {
        return;
    }
    let deploy_lock_path = control_root.join(DEPLOY_LOCK);
    let deploy_lock = match fs::symlink_metadata(&deploy_lock_path) {
        Ok(m) if m.is_file() && !m.file_type().is_symlink() => {
            match fs::File::options()
                .read(true)
                .write(true)
                .open(&deploy_lock_path)
            {
                Ok(file) if crate::lock_file(&file, false).is_ok() => Some(file),
                _ => return,
            }
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        _ => return,
    };
    if deploy_lock.is_some() {
        if let Ok(entries) = fs::read_dir(control_root) {
            for entry in entries.flatten() {
                let name = entry.file_name();
                if name.to_string_lossy().starts_with(".keytao-ctime-probe-")
                    && fs::symlink_metadata(entry.path()).is_ok_and(|m| m.is_file())
                {
                    let _ = fs::remove_file(entry.path());
                }
            }
        }
    }
    let runtime_root = control_root.join("runtime");
    let Ok(meta) = fs::symlink_metadata(&runtime_root) else {
        return;
    };
    if !meta.is_dir() || meta.file_type().is_symlink() {
        return;
    }
    let mut dirs = Vec::new();
    if let Ok(entries) = fs::read_dir(&runtime_root) {
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(meta) = fs::symlink_metadata(&path) else {
                continue;
            };
            if !meta.is_dir() || meta.file_type().is_symlink() {
                continue;
            }
            if entry.file_name() == "builtin" {
                if let Ok(sub) = fs::read_dir(&path) {
                    for sub_entry in sub.flatten() {
                        let sub_path = sub_entry.path();
                        if fs::symlink_metadata(&sub_path)
                            .is_ok_and(|m| m.is_dir() && !m.file_type().is_symlink())
                        {
                            dirs.push(sub_path);
                        }
                    }
                }
            } else {
                dirs.push(path);
            }
        }
    }
    for dir in dirs {
        let mat_lock_path = dir.join(MATERIALIZE_LOCK);
        let mat_lock = match fs::symlink_metadata(&mat_lock_path) {
            Ok(m) if m.is_file() && !m.file_type().is_symlink() => {
                match fs::File::options()
                    .read(true)
                    .write(true)
                    .open(&mat_lock_path)
                {
                    Ok(file) if crate::lock_file(&file, false).is_ok() => Some(file),
                    _ => continue,
                }
            }
            Ok(_) => continue,
            Err(e) if e.kind() == io::ErrorKind::NotFound => None,
            Err(_) => continue,
        };
        if deploy_lock.is_some() {
            prune_versioned_builds(&dir);
        }
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let name = name.to_string_lossy();
            let path = entry.path();
            let Ok(meta) = fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.file_type().is_symlink() {
                continue;
            }
            let old_enough = meta
                .modified()
                .ok()
                .and_then(|modified| now.duration_since(modified).ok())
                .is_some_and(|age| age >= max_age);
            if !old_enough {
                continue;
            }
            let is_materialize_dir = meta.is_dir()
                && (name.starts_with(STAGED_INPUTS_PREFIX)
                    || name.starts_with(".keytao-materialize-")
                    || name.starts_with(LEARNED_RESTORE_PREFIX));
            let is_deploy_stage_dir = meta.is_dir() && name == STAGE;
            let is_stale_temp_file = meta.is_file()
                && (name.starts_with(".keytao-link-") || name.starts_with(".keytao-ctime-probe-"));
            if (is_deploy_stage_dir && deploy_lock.is_some())
                || (is_materialize_dir && mat_lock.is_some())
            {
                let _ = fs::remove_dir_all(&path);
            } else if is_stale_temp_file && deploy_lock.is_some() {
                let _ = fs::remove_file(&path);
            }
        }
    }
}

fn remove_retired_build(user: &Path, build: &Path) -> io::Result<()> {
    if !fs::symlink_metadata(user)?.is_dir()
        || !retired_build(user, build)
        || !fs::symlink_metadata(build)?.is_dir()
    {
        return Ok(());
    }
    let receipt_path = build.join(RECEIPT);
    match fs::symlink_metadata(&receipt_path) {
        Ok(metadata) if metadata.is_file() => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => return fs::remove_dir(build),
        Ok(_) => return Ok(()),
        Err(error) => return Err(error),
    }
    let mut receipt_file = fs::File::options()
        .read(true)
        .write(true)
        .open(&receipt_path)?;
    crate::lock_file(&receipt_file, false)?;
    if !retired_build(user, build) {
        return Ok(());
    }
    let receipt: Receipt = serde_json::from_reader(&mut receipt_file)?;
    let mut files = Vec::new();
    for entry in fs::read_dir(build)? {
        let entry = entry?;
        let name = entry.file_name();
        let metadata = fs::symlink_metadata(entry.path())?;
        if !metadata.is_file()
            || (name != RECEIPT
                && name != SCHEMA_RECEIPT
                && receipt.outputs.get(Path::new(&name)) != Some(&metadata.len()))
        {
            return Ok(());
        }
        if name != RECEIPT {
            files.push(entry.path());
        }
    }
    for file in files {
        fs::remove_file(file)?;
    }
    // Keep the receipt until all generated files are gone so a busy file can be retried.
    drop(receipt_file);
    fs::remove_file(receipt_path)?;
    fs::remove_dir(build)
}

fn retired_build(user: &Path, build: &Path) -> bool {
    runtime_build_dir(user).is_ok_and(|current| generated_build_name(&current) && current != build)
}

fn promote_build(staged: &Path, build: &Path) -> Result<(), String> {
    if !build.exists() {
        return fs::rename(staged, build).map_err(|error| format!("install build: {error}"));
    }
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    {
        use std::{ffi::CString, os::unix::ffi::OsStrExt};
        let staged = CString::new(staged.as_os_str().as_bytes()).map_err(|e| e.to_string())?;
        let build = CString::new(build.as_os_str().as_bytes()).map_err(|e| e.to_string())?;
        #[cfg(target_os = "macos")]
        unsafe extern "C" {
            fn renamex_np(
                from: *const std::ffi::c_char,
                to: *const std::ffi::c_char,
                flags: u32,
            ) -> std::ffi::c_int;
        }
        #[cfg(target_os = "macos")]
        let status = {
            const RENAME_SWAP: u32 = 2;
            unsafe { renamex_np(staged.as_ptr(), build.as_ptr(), RENAME_SWAP) }
        };
        #[cfg(target_os = "linux")]
        let status = unsafe {
            libc::syscall(
                libc::SYS_renameat2,
                libc::AT_FDCWD,
                staged.as_ptr(),
                libc::AT_FDCWD,
                build.as_ptr(),
                libc::RENAME_EXCHANGE,
            )
        };
        if status == 0 {
            return Ok(());
        }
        return Err(format!("replace build: {}", io::Error::last_os_error()));
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let previous = build.with_file_name(PREVIOUS_BUILD);
        remove_directory(&previous).map_err(|error| format!("clear previous build: {error}"))?;
        fs::rename(build, &previous)
            .map_err(|error| format!("preserve previous build: {error}"))?;
        if let Err(error) = fs::rename(staged, build) {
            recover_build(build)
                .map_err(|recovery| format!("install build: {error}; {recovery}"))?;
            return Err(format!("install build: {error}"));
        }
        let _ = remove_directory(&previous);
        Ok(())
    }
}

#[derive(Deserialize, Serialize)]
struct Receipt {
    package_inputs: [u8; 32],
    #[serde(default, skip_serializing_if = "Option::is_none")]
    compile_inputs: Option<[u8; 32]>,
    schema_receipt: [u8; 32],
    outputs: BTreeMap<PathBuf, u64>,
}

fn regular_file(path: &Path) -> io::Result<fs::File> {
    if !fs::symlink_metadata(path)?.is_file() {
        return Err(io::Error::other(format!(
            "not a regular file: {}",
            path.display()
        )));
    }
    fs::File::open(path)
}

pub(crate) fn package_receipt_matches(control_root: &Path, dirs: &RuntimeDirs) -> bool {
    check_package_receipt(control_root, dirs, &dirs.staging_dir).is_ok_and(|(_, matches)| matches)
}

fn read_regular_bytes(path: &Path) -> io::Result<Vec<u8>> {
    if !fs::symlink_metadata(path)?.is_file() {
        return Err(io::Error::other(format!(
            "not a regular file: {}",
            path.display()
        )));
    }
    fs::read(path)
}

/// Mark the active isolated package as having undeployed source edits while keeping
/// `build/.keytao-deployed` intact so the IME keeps using the last committed build
/// until the containing app deploys on its next open.
pub fn invalidate_package_receipt(control_root: &Path) {
    if let Ok(dirs) = RuntimeDirs::resolve(control_root, control_root) {
        if dirs.active_package_key.is_some() {
            let _ = fs::remove_file(dirs.staging_dir.join(RECEIPT));
            let _ = fs::remove_file(dirs.user_data_dir.join(INPUT_CACHE));
        }
    }
}

fn current_unix_secs() -> Option<i64> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|now| i64::try_from(now.as_secs()).ok())
}

fn cache_clock_valid(recorded_at: i64) -> bool {
    recorded_at > 0 && current_unix_secs().is_some_and(|now| now >= recorded_at)
}

fn dirs_keep_ctime(control_root: &Path, dirs: &RuntimeDirs) -> bool {
    dir_keeps_ctime(&dirs.user_data_dir)
        && dir_keeps_ctime(&dirs.shared_data_dir)
        && dir_keeps_ctime(control_root)
        && (dirs.prebuilt_data_dir == dirs.shared_data_dir.join("build")
            || !dirs.prebuilt_data_dir.is_dir()
            || dir_keeps_ctime(&dirs.prebuilt_data_dir))
}

fn load_input_cache(control_root: &Path, dirs: &RuntimeDirs) -> Option<InputCache> {
    if !dirs_keep_ctime(control_root, dirs) {
        return None;
    }
    let bytes = read_regular_bytes(&dirs.user_data_dir.join(INPUT_CACHE)).ok()?;
    let cache: InputCache = serde_json::from_slice(&bytes).ok()?;
    (cache.version == INPUT_CACHE_VERSION && cache_clock_valid(cache.recorded_at)).then_some(cache)
}

fn load_input_files_cache(control_root: &Path, dirs: &RuntimeDirs) -> Option<InputFilesCache> {
    if !dirs_keep_ctime(control_root, dirs) {
        return None;
    }
    read_valid_input_files_cache(&dirs.user_data_dir)
}

fn check_package_receipt(
    control_root: &Path, dirs: &RuntimeDirs, build: &Path,
) -> Result<([u8; 32], bool), String> {
    if !dirs_keep_ctime(control_root, dirs) {
        let inputs = input_signature(control_root, dirs, file_hash)?;
        return Ok((inputs, receipt_matches(build, &inputs)));
    }
    let existing_cache = load_input_cache(control_root, dirs);
    let cutoff = input_stat_cutoff().ok();
    let walked = walk_input_stats(control_root, dirs, cutoff);
    if let (Ok(ref walked), Some(cache)) = (&walked, &existing_cache) {
        if walked.aggregate_stats == Some(cache.stats) && receipt_matches(build, &cache.inputs) {
            return Ok((cache.inputs, true));
        }
    }
    let cached_files_map = load_input_files_cache(control_root, dirs).map(|fc| fc.files);
    let mut next_files = BTreeMap::<String, CachedFile>::new();
    let inputs = match walked {
        Ok(ref walked) => {
            record_full_input_check();
            compute_signature_from_walked(control_root, walked, cached_files_map.as_ref(), &mut next_files)?
        }
        Err(_) => input_signature(control_root, dirs, file_hash)?,
    };
    let matched = receipt_matches(build, &inputs);
    if let Some(recorded_at) = current_unix_secs() {
        if !next_files.is_empty() {
            if let Ok(bytes) = serde_json::to_vec(&InputFilesCache { version: INPUT_CACHE_VERSION, recorded_at, files: next_files }) {
                let _ = crate::write_file_atomic(&dirs.user_data_dir.join(INPUT_FILES_CACHE), &bytes);
            }
        }
        if matched {
            if let Some(stats) = walked.as_ref().ok().and_then(|w| w.aggregate_stats)
                .filter(|stats| input_stat_signature(control_root, dirs).is_ok_and(|cur| cur == *stats))
            {
                if let Ok(bytes) = serde_json::to_vec(&InputCache { version: INPUT_CACHE_VERSION, recorded_at, stats, inputs }) {
                    let _ = crate::write_file_atomic(&dirs.user_data_dir.join(INPUT_CACHE), &bytes);
                }
            }
        }
    }
    Ok((inputs, matched))
}

fn persist_deploy_input_cache(
    control_root: &Path, dirs: &RuntimeDirs, file_hashes: &HashMap<PathBuf, (InputStat, [u8; 32])>,
) {
    if !dirs_keep_ctime(control_root, dirs) { return; }
    let (Some(recorded_at), Ok(walked)) = (current_unix_secs(), walk_input_stats(control_root, dirs, input_stat_cutoff().ok())) else { return };
    let mut files = BTreeMap::new();
    for (bucket, entries) in walked.buckets() {
        for (rel, entry) in entries {
            if entry.cacheable {
                if let Some((stat, sha)) = file_hashes.get(&entry.path).filter(|(s, _)| *s == entry.stat) {
                    files.insert(cache_file_key(bucket, rel), CachedFile { stat: stat.clone(), sha256: *sha });
                }
            }
        }
    }
    if !files.is_empty() {
        if let Ok(bytes) = serde_json::to_vec(&InputFilesCache { version: INPUT_CACHE_VERSION, recorded_at, files }) {
            let _ = crate::write_file_atomic(&dirs.user_data_dir.join(INPUT_FILES_CACHE), &bytes);
        }
    }
}

fn read_valid_input_files_cache(user_data_dir: &Path) -> Option<InputFilesCache> {
    if !dir_keeps_ctime(user_data_dir) {
        return None;
    }
    let bytes = read_regular_bytes(&user_data_dir.join(INPUT_FILES_CACHE)).ok()?;
    let cache: InputFilesCache = serde_json::from_slice(&bytes).ok()?;
    (cache.version == INPUT_CACHE_VERSION && cache_clock_valid(cache.recorded_at)).then_some(cache)
}

fn load_cached_file_hashes(
    control_root: &Path,
    dirs: &RuntimeDirs,
) -> HashMap<PathBuf, (InputStat, [u8; 32])> {
    let Some(cache) = load_input_files_cache(control_root, dirs) else {
        return HashMap::new();
    };
    cache
        .files
        .into_iter()
        .filter_map(|(key, entry)| {
            let path = if let Some(rel) = key.strip_prefix("user/") {
                if rel == crate::user_words::USER_DICTIONARY
                    && !dirs.user_data_dir.join(rel).is_file()
                    && control_root.join(rel).is_file()
                {
                    control_root.join(rel)
                } else {
                    dirs.user_data_dir.join(rel)
                }
            } else if let Some(rel) = key.strip_prefix("shared/") {
                dirs.shared_data_dir.join(rel)
            } else if let Some(rel) = key.strip_prefix("prebuilt/") {
                dirs.prebuilt_data_dir.join(rel)
            } else {
                return None;
            };
            Some((path, (entry.stat, entry.sha256)))
        })
        .collect()
}

#[derive(Clone, Deserialize, Serialize)]
struct CachedFile {
    stat: InputStat,
    sha256: [u8; 32],
}

#[derive(Deserialize, Serialize)]
struct InputFilesCache {
    version: u32,
    #[serde(default)]
    recorded_at: i64,
    files: BTreeMap<String, CachedFile>,
}

#[derive(Deserialize, Serialize)]
struct InputCache {
    #[serde(default)]
    version: u32,
    #[serde(default)]
    recorded_at: i64,
    stats: [u8; 32],
    inputs: [u8; 32],
}

fn cache_file_key(bucket: &str, relative: &Path) -> String {
    format!("{bucket}/{}", relative.to_string_lossy().replace('\\', "/"))
}

struct WalkedFile {
    path: PathBuf,
    stat: InputStat,
    cacheable: bool,
}

struct WalkedInputs {
    shared: BTreeMap<PathBuf, WalkedFile>,
    user: BTreeMap<PathBuf, WalkedFile>,
    prebuilt: Option<BTreeMap<PathBuf, WalkedFile>>,
    aggregate_stats: Option<[u8; 32]>,
}

impl WalkedInputs {
    fn buckets(&self) -> Vec<(&'static str, &BTreeMap<PathBuf, WalkedFile>)> {
        let mut out = vec![("user", &self.user), ("shared", &self.shared)];
        if let Some(ref prebuilt) = self.prebuilt {
            out.push(("prebuilt", prebuilt));
        }
        out
    }
}

fn is_stat_cacheable(stat: &InputStat, cutoff: Option<i64>) -> bool {
    cutoff.is_some_and(|cutoff| {
        stat.changed[0] > 0 && stat.changed[0] < cutoff && stat.modified[0] < cutoff
    })
}

fn is_non_empty_expected_input(relative: &Path) -> bool {
    let Some(name) = relative.file_name().and_then(|n| n.to_str()) else {
        return false;
    };
    let lower = name.to_ascii_lowercase();
    lower.ends_with(".yaml")
        || lower.ends_with(".yml")
        || lower.ends_with(".lua")
        || lower.ends_with(".gram")
        || lower.ends_with(".bin")
        || lower == "essay.txt"
}

fn walk_input_stats(
    control_root: &Path,
    dirs: &RuntimeDirs,
    cutoff: Option<i64>,
) -> Result<WalkedInputs, String> {
    let mut all_cacheable = cutoff.is_some();
    let mut collect = |root: &Path, shared: bool| -> Result<BTreeMap<PathBuf, WalkedFile>, String> {
        let mut files = BTreeMap::new();
        walk_files(root, shared, &mut |relative, path| {
            if shared || !LUA_RUNTIME_STATE.iter().any(|name| relative == Path::new(name)) {
                let stat = input_stat(path)?;
                let cacheable = is_stat_cacheable(&stat, cutoff)
                    && !(stat.length == 0 && is_non_empty_expected_input(relative));
                if !cacheable {
                    all_cacheable = false;
                }
                files.insert(
                    relative.to_path_buf(),
                    WalkedFile {
                        path: path.to_path_buf(),
                        stat,
                        cacheable,
                    },
                );
            }
            Ok(())
        })
        .map_err(|error| format!("read deployment inputs: {error}"))?;
        Ok(files)
    };
    let shared = collect(&dirs.shared_data_dir, true)?;
    let mut user = collect(&dirs.user_data_dir, false)?;
    for name in LUA_RUNTIME_STATE {
        if let Some((path, template)) = shared.get_key_value(Path::new(name)) {
            user.insert(
                path.clone(),
                WalkedFile {
                    path: template.path.clone(),
                    stat: template.stat.clone(),
                    cacheable: template.cacheable,
                },
            );
        }
    }
    let prebuilt = (dirs.prebuilt_data_dir != dirs.shared_data_dir.join("build")
        && dirs.prebuilt_data_dir.is_dir())
    .then(|| collect(&dirs.prebuilt_data_dir, true))
    .transpose()?;
    if let Some(path) = control_user_words(
        control_root,
        dirs,
        user.contains_key(Path::new(crate::user_words::USER_DICTIONARY)),
    ) {
        let stat = input_stat(&path).map_err(|error| format!("read deployment inputs: {error}"))?;
        let cacheable = is_stat_cacheable(&stat, cutoff) && stat.length > 0;
        all_cacheable &= cacheable;
        user.insert(
            PathBuf::from(crate::user_words::USER_DICTIONARY),
            WalkedFile {
                path,
                stat,
                cacheable,
            },
        );
    }

    let aggregate_stats = if all_cacheable {
        let mut hash = Sha256::new();
        hash.update(b"keytao-package-input-stats/v1\0");
        hash.update(crate::deployment_fingerprint(control_root)?);
        hash.update([0]);
        hash.update(current_librime_version().ok_or("librime version is unavailable")?);
        fn to_stat_map<'a>(m: &'a BTreeMap<PathBuf, WalkedFile>) -> BTreeMap<&'a PathBuf, &'a InputStat> {
            m.iter().map(|(k, v)| (k, &v.stat)).collect()
        }
        for (index, map) in [to_stat_map(&user), to_stat_map(&shared)]
            .into_iter()
            .chain(prebuilt.as_ref().map(to_stat_map))
            .enumerate()
        {
            hash.update([index as u8]);
            hash.update(serde_json::to_vec(&map).map_err(|error| error.to_string())?);
        }
        Some(hash.finalize().into())
    } else {
        None
    };

    Ok(WalkedInputs {
        shared,
        user,
        prebuilt,
        aggregate_stats,
    })
}

fn compute_signature_from_walked(
    control_root: &Path,
    walked: &WalkedInputs,
    cached_files: Option<&BTreeMap<String, CachedFile>>,
    next_files: &mut BTreeMap<String, CachedFile>,
) -> Result<[u8; 32], String> {
    let mut hash = Sha256::new();
    hash.update(b"keytao-package-inputs/v1\0");
    hash.update(crate::deployment_fingerprint(control_root)?);
    hash.update([0]);
    hash.update(current_librime_version().ok_or("librime version is unavailable")?);

    let mut path_hashes = HashMap::<PathBuf, [u8; 32]>::new();
    let mut resolve_bucket = |bucket: &str,
                              entries: &BTreeMap<PathBuf, WalkedFile>|
     -> Result<BTreeMap<PathBuf, [u8; 32]>, String> {
        let mut out = BTreeMap::new();
        for (relative, entry) in entries {
            let key = cache_file_key(bucket, relative);
            let cached_hit = if entry.cacheable {
                cached_files
                    .and_then(|m| m.get(&key))
                    .filter(|cached| cached.stat == entry.stat)
            } else {
                None
            };
            let digest = if let Some(cached) = cached_hit {
                next_files.insert(key, cached.clone());
                cached.sha256
            } else if let Some(&already) = path_hashes.get(&entry.path) {
                if entry.cacheable && input_stat(&entry.path).is_ok_and(|after| after == entry.stat)
                {
                    next_files.insert(
                        key,
                        CachedFile {
                            stat: entry.stat.clone(),
                            sha256: already,
                        },
                    );
                }
                already
            } else {
                let sha = file_hash(&entry.path)
                    .map_err(|error| format!("read deployment inputs: {error}"))?;
                path_hashes.insert(entry.path.clone(), sha);
                if entry.cacheable && input_stat(&entry.path).is_ok_and(|after| after == entry.stat) {
                    next_files.insert(
                        key,
                        CachedFile {
                            stat: entry.stat.clone(),
                            sha256: sha,
                        },
                    );
                }
                sha
            };
            out.insert(relative.clone(), digest);
        }
        Ok(out)
    };

    let shared_hashes = resolve_bucket("shared", &walked.shared)?;
    let user_hashes = resolve_bucket("user", &walked.user)?;
    let prebuilt_hashes = walked
        .prebuilt
        .as_ref()
        .map(|p| resolve_bucket("prebuilt", p))
        .transpose()?;

    for (index, files) in [user_hashes, shared_hashes]
        .into_iter()
        .chain(prebuilt_hashes)
        .enumerate()
    {
        hash.update([index as u8]);
        hash.update(serde_json::to_vec(&files).map_err(|error| error.to_string())?);
    }
    Ok(hash.finalize().into())
}

fn receipt_outputs_valid(build: &Path, receipt: &Receipt) -> bool {
    (|| {
        let schema_path = build.join(SCHEMA_RECEIPT);
        let schema_meta = fs::symlink_metadata(&schema_path).ok()?;
        if !schema_meta.is_file() || schema_meta.len() == 0 {
            return Some(false);
        }
        if receipt.schema_receipt != raw_file_hash(&schema_path).ok()?.0 {
            return Some(false);
        }
        Some(receipt.outputs == outputs(build).ok()?)
    })() == Some(true)
}

fn receipt_matches(build: &Path, inputs: &[u8; 32]) -> bool {
    read_regular_bytes(&build.join(RECEIPT))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Receipt>(&bytes).ok())
        .is_some_and(|receipt| {
            receipt.package_inputs == *inputs && receipt_outputs_valid(build, &receipt)
        })
}

fn previous_compile_inputs_match(build: &Path, compile_inputs: &[u8; 32]) -> bool {
    read_regular_bytes(&build.join(RECEIPT))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Receipt>(&bytes).ok())
        .is_some_and(|receipt| {
            receipt.compile_inputs.as_ref() == Some(compile_inputs)
                && receipt_outputs_valid(build, &receipt)
        })
}

fn write_receipt_with_compile(
    build: &Path,
    inputs: [u8; 32],
    compile_inputs: Option<[u8; 32]>,
) -> Result<(), String> {
    let receipt = Receipt {
        package_inputs: inputs,
        compile_inputs,
        schema_receipt: raw_file_hash(&build.join(SCHEMA_RECEIPT))
            .map_err(|error| error.to_string())?
            .0,
        outputs: outputs(build).map_err(|error| error.to_string())?,
    };
    let bytes = serde_json::to_vec(&receipt).map_err(|error| error.to_string())?;
    crate::write_file_atomic(&build.join(RECEIPT), &bytes).map_err(|error| error.to_string())
}

fn outputs(build: &Path) -> io::Result<BTreeMap<PathBuf, u64>> {
    let mut outputs = BTreeMap::new();
    for entry in fs::read_dir(build)? {
        let entry = entry?;
        let name = entry.file_name();
        if name == RECEIPT || name == SCHEMA_RECEIPT {
            continue;
        }
        let metadata = fs::symlink_metadata(entry.path())?;
        if metadata.is_file() {
            if metadata.len() == 0
                && (name == crate::DEPLOYED_FILE
                    || name == "default.yaml"
                    || crate::build_prune::is_rime_compiled_output(Path::new(&name)))
            {
                return Err(io::Error::other(format!(
                    "empty build output: {}",
                    name.to_string_lossy()
                )));
            }
            outputs.insert(name.into(), metadata.len());
        }
    }
    for required in [crate::DEPLOYED_FILE, "default.yaml"] {
        if !outputs.contains_key(Path::new(required)) {
            return Err(io::Error::other(format!(
                "missing build output: {required}"
            )));
        }
    }
    Ok(outputs)
}

fn raw_file_hash(path: &Path) -> io::Result<([u8; 32], u64)> {
    let mut hash = Sha256::new();
    let bytes = io::copy(&mut io::BufReader::new(regular_file(path)?), &mut hash)?;
    Ok((hash.finalize().into(), bytes))
}

fn file_hash(path: &Path) -> io::Result<[u8; 32]> {
    let (digest, bytes) = raw_file_hash(path)?;
    FILES_HASHED.with(|c| c.set(c.get() + 1));
    BYTES_HASHED.with(|c| c.set(c.get() + bytes));
    if is_dict_path(path) {
        DICT_FILES_HASHED.with(|c| c.set(c.get() + 1));
    }
    Ok(digest)
}

fn record_full_input_check() {
    FULL_CHECKS_LOCAL.with(|c| c.set(c.get() + 1));
    #[cfg(test)]
    FULL_INPUT_CHECKS.with(|checks| checks.set(checks.get() + 1));
}

fn input_signature(
    control_root: &Path,
    dirs: &RuntimeDirs,
    hash_file: impl FnMut(&Path) -> io::Result<[u8; 32]>,
) -> Result<[u8; 32], String> {
    record_full_input_check();
    input_signature_with(
        control_root,
        dirs,
        b"keytao-package-inputs/v1\0",
        true,
        hash_file,
    )
}

fn is_runtime_only_input(relative: &Path) -> bool {
    let is_lua = relative
        .extension()
        .and_then(|ext| ext.to_str())
        .is_some_and(|ext| ext.eq_ignore_ascii_case("lua"));
    if !is_lua {
        return false;
    }
    let normalized = relative.to_string_lossy().replace('\\', "/");
    !normalized.eq_ignore_ascii_case("rime.lua")
        && !normalized.eq_ignore_ascii_case("lua/helpers.lua")
}

fn compile_signature_runtime(
    control_root: &Path,
    dirs: &RuntimeDirs,
    hash_file: impl FnMut(&Path) -> io::Result<[u8; 32]>,
) -> Result<[u8; 32], String> {
    input_signature_with_filter(
        control_root,
        dirs,
        b"keytao-package-compile-inputs/v1\0",
        false,
        |relative| !is_runtime_only_input(relative),
        hash_file,
    )
}

fn input_signature_runtime(
    control_root: &Path,
    dirs: &RuntimeDirs,
    hash_file: impl FnMut(&Path) -> io::Result<[u8; 32]>,
) -> Result<[u8; 32], String> {
    input_signature_with(
        control_root,
        dirs,
        b"keytao-package-inputs/v1\0",
        false,
        hash_file,
    )
}

#[cfg(test)]
thread_local! {
    static FULL_INPUT_CHECKS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

fn input_stat_cutoff() -> Result<i64, String> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|now| i64::try_from(now.as_secs()).ok())
        .and_then(|now| now.checked_sub(2))
        .ok_or_else(|| "cannot determine input metadata cutoff".into())
}

fn input_stat_signature(control_root: &Path, dirs: &RuntimeDirs) -> Result<[u8; 32], String> {
    let cutoff = input_stat_cutoff()?;
    input_signature_with(
        control_root,
        dirs,
        b"keytao-package-input-stats/v1\0",
        true,
        |path| cacheable_input_stat(path, cutoff),
    )
}

fn input_stat_signature_runtime(
    control_root: &Path,
    dirs: &RuntimeDirs,
) -> Result<[u8; 32], String> {
    let cutoff = input_stat_cutoff()?;
    input_signature_with(
        control_root,
        dirs,
        b"keytao-package-input-stats/v1\0",
        false,
        |path| cacheable_input_stat(path, cutoff),
    )
}

/// Phones keep the package's own-word file equal to the control root, so a difference means
/// a word was added while the build ran. On desktops the user may edit the package's copy,
/// and that difference is permanent: requiring equality there would never be ready.
fn is_keytao_user_dictionary_package(dirs: &RuntimeDirs, has_local_user_dict: bool) -> bool {
    if !cfg!(any(target_os = "ios", target_os = "android", test)) {
        return false;
    }
    if has_local_user_dict {
        return true;
    }
    let Some(key) = dirs.active_package_key.as_deref() else {
        return false;
    };
    let pkg = key.strip_prefix("builtin/").unwrap_or(key);
    matches!(pkg, "keytao" | "keytao-dz" | "keytao-bj" | "keytao-yjl")
}

/// The control root's own-word file, where it stands in for the package's copy.
fn control_user_words(
    control_root: &Path,
    dirs: &RuntimeDirs,
    has_local_user_dict: bool,
) -> Option<PathBuf> {
    if dirs.user_data_dir == control_root
        || !is_keytao_user_dictionary_package(dirs, has_local_user_dict)
    {
        return None;
    }
    let path = control_root.join(crate::user_words::USER_DICTIONARY);
    fs::symlink_metadata(&path)
        .is_ok_and(|meta| meta.is_file())
        .then_some(path)
}

fn staged_user_words_matches_control(
    control_root: &Path,
    dirs: &RuntimeDirs,
    staged_dirs: &RuntimeDirs,
) -> Result<bool, String> {
    if dirs.user_data_dir == control_root {
        return Ok(true);
    }
    let staged_dict = staged_dirs
        .user_data_dir
        .join(crate::user_words::USER_DICTIONARY);
    let staged_exists = fs::symlink_metadata(&staged_dict).is_ok_and(|meta| meta.is_file());
    if !is_keytao_user_dictionary_package(dirs, staged_exists) {
        return Ok(true);
    }
    let control_dict = control_root.join(crate::user_words::USER_DICTIONARY);
    let control_exists = fs::symlink_metadata(&control_dict).is_ok_and(|meta| meta.is_file());
    if !control_exists {
        return Ok(true);
    }
    if !staged_exists {
        return Ok(false);
    }
    let control_hash =
        file_hash(&control_dict).map_err(|error| format!("read user dictionary: {error}"))?;
    let staged_hash =
        file_hash(&staged_dict).map_err(|error| format!("read staged user dictionary: {error}"))?;
    Ok(control_hash == staged_hash)
}

fn cacheable_input_stat(path: &Path, cutoff: i64) -> io::Result<InputStat> {
    let stat = input_stat(path)?;
    // Coarse timestamps can hide same-tick rewrites.
    if stat.changed[0] <= 0 || stat.changed[0] >= cutoff || stat.modified[0] >= cutoff {
        return Err(io::Error::other("input metadata cannot be cached"));
    }
    Ok(stat)
}

#[doc(hidden)]
pub fn stable_input_stat(path: &Path) -> io::Result<InputStat> {
    cacheable_input_stat(path, input_stat_cutoff().map_err(io::Error::other)?)
}

/// Current wall-clock cutoff (unix seconds minus 2) for safe stat-based caching.
/// Returns `None` if the clock is before epoch + 2s.
pub fn input_stat_cutoff_secs() -> Option<i64> {
    input_stat_cutoff().ok()
}

/// Read cross-platform `InputStat` (dev/ino/len/mtime/ctime on Unix; volume/file_id/len/times on Windows)
/// and report whether it is strictly older than `cutoff` (safe against same-tick rewrites & backward clocks).
pub fn input_stat_for_cache(path: &Path, cutoff: Option<i64>) -> io::Result<(InputStat, bool)> {
    let stat = input_stat(path)?;
    let cacheable = is_stat_cacheable(&stat, cutoff);
    Ok((stat, cacheable))
}

pub fn load_cached_user_file_hex_hashes(user_data_dir: &Path) -> BTreeMap<String, (InputStat, String)> {
    let Some(cache) = read_valid_input_files_cache(user_data_dir) else {
        return BTreeMap::new();
    };
    cache
        .files
        .into_iter()
        .filter_map(|(key, entry)| {
            let rel = key.strip_prefix("user/")?;
            let mut hex = String::with_capacity(64);
            for b in entry.sha256 {
                use std::fmt::Write as _;
                let _ = write!(&mut hex, "{b:02x}");
            }
            Some((user_data_dir.join(rel).to_string_lossy().into_owned(), (entry.stat, hex)))
        })
        .collect()
}

#[doc(hidden)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InputStat {
    volume: u64,
    file_id: [u8; 16],
    length: u64,
    modified: [i64; 2],
    changed: [i64; 2],
}

impl InputStat {
    pub fn length(&self) -> u64 {
        self.length
    }
}

#[cfg(unix)]
fn input_stat(path: &Path) -> io::Result<InputStat> {
    use std::os::unix::fs::MetadataExt;
    let metadata = fs::symlink_metadata(path)?;
    if !metadata.is_file() {
        return Err(io::Error::other("input is not a regular file"));
    }
    Ok(InputStat {
        volume: metadata.dev(),
        file_id: u128::from(metadata.ino()).to_le_bytes(),
        length: metadata.len(),
        modified: [metadata.mtime(), metadata.mtime_nsec()],
        changed: [metadata.ctime(), metadata.ctime_nsec()],
    })
}

#[cfg(windows)]
fn input_stat(path: &Path) -> io::Result<InputStat> {
    use std::os::windows::{
        fs::{MetadataExt, OpenOptionsExt},
        io::AsRawHandle,
    };
    use windows::Win32::{
        Foundation::HANDLE,
        Storage::FileSystem::{
            FileBasicInfo, FileIdInfo, GetFileInformationByHandleEx, FILE_ATTRIBUTE_REPARSE_POINT,
            FILE_BASIC_INFO, FILE_FLAG_OPEN_REPARSE_POINT, FILE_ID_INFO, FILE_SHARE_READ,
        },
    };

    // A write handle can defer publishing the new change time until close.
    let file = fs::File::options()
        .read(true)
        .share_mode(FILE_SHARE_READ.0)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT.0)
        .open(path)?;
    let metadata = file.metadata()?;
    if !metadata.is_file() || metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT.0 != 0 {
        return Err(io::Error::other("input is not a regular file"));
    }
    let handle = HANDLE(file.as_raw_handle());
    let mut identity = FILE_ID_INFO::default();
    let mut times = FILE_BASIC_INFO::default();
    unsafe {
        GetFileInformationByHandleEx(
            handle,
            FileIdInfo,
            (&mut identity as *mut FILE_ID_INFO).cast(),
            std::mem::size_of::<FILE_ID_INFO>() as u32,
        )
        .map_err(io::Error::other)?;
        GetFileInformationByHandleEx(
            handle,
            FileBasicInfo,
            (&mut times as *mut FILE_BASIC_INFO).cast(),
            std::mem::size_of::<FILE_BASIC_INFO>() as u32,
        )
        .map_err(io::Error::other)?;
    }
    if identity.FileId.Identifier == [0; 16] {
        return Err(io::Error::other("input file identity is unavailable"));
    }
    let timestamp = |ticks| [ticks / 10_000_000 - 11_644_473_600, ticks % 10_000_000 * 100];
    Ok(InputStat {
        volume: identity.VolumeSerialNumber,
        file_id: identity.FileId.Identifier,
        length: metadata.len(),
        modified: timestamp(times.LastWriteTime),
        changed: timestamp(times.ChangeTime),
    })
}

fn input_signature_with<T: Clone + Serialize>(
    control_root: &Path,
    dirs: &RuntimeDirs,
    domain: &[u8],
    include_control_user_words: bool,
    file_value: impl FnMut(&Path) -> io::Result<T>,
) -> Result<[u8; 32], String> {
    input_signature_with_filter(
        control_root,
        dirs,
        domain,
        include_control_user_words,
        |_| true,
        file_value,
    )
}

fn input_signature_with_filter<T: Clone + Serialize>(
    control_root: &Path,
    dirs: &RuntimeDirs,
    domain: &[u8],
    include_control_user_words: bool,
    include_relative: impl Fn(&Path) -> bool,
    mut file_value: impl FnMut(&Path) -> io::Result<T>,
) -> Result<[u8; 32], String> {
    let mut hash = Sha256::new();
    hash.update(domain);
    hash.update(crate::deployment_fingerprint(control_root)?);
    hash.update([0]);
    hash.update(current_librime_version().ok_or("librime version is unavailable")?);
    let mut collect = |root: &Path, shared| -> Result<BTreeMap<PathBuf, T>, String> {
        let mut files = BTreeMap::new();
        walk_files(root, shared, &mut |relative, path| {
            if include_relative(relative)
                && (shared || !LUA_RUNTIME_STATE.iter().any(|name| relative == Path::new(name)))
            {
                files.insert(relative.to_path_buf(), file_value(path)?);
            }
            Ok(())
        })
        .map_err(|error| format!("read deployment inputs: {error}"))?;
        Ok(files)
    };
    let shared = collect(&dirs.shared_data_dir, true)?;
    let mut user = collect(&dirs.user_data_dir, false)?;
    // Use the packaged template for mutable copies to retain receipts written before they changed.
    for name in LUA_RUNTIME_STATE {
        if include_relative(Path::new(name)) {
            if let Some((path, template)) = shared.get_key_value(Path::new(name)) {
                user.insert(path.clone(), template.clone());
            }
        }
    }
    let prebuilt = (dirs.prebuilt_data_dir != dirs.shared_data_dir.join("build")
        && dirs.prebuilt_data_dir.is_dir())
    .then(|| collect(&dirs.prebuilt_data_dir, true))
    .transpose()?;
    let has_local_user_dict = user.contains_key(Path::new(crate::user_words::USER_DICTIONARY));
    if let Some(control_dict) = include_control_user_words
        .then(|| control_user_words(control_root, dirs, has_local_user_dict))
        .flatten()
    {
        let value = file_value(&control_dict)
            .map_err(|error| format!("read deployment inputs: {error}"))?;
        user.insert(PathBuf::from(crate::user_words::USER_DICTIONARY), value);
    }
    for (index, files) in [user, shared].into_iter().chain(prebuilt).enumerate() {
        hash.update([index as u8]);
        hash.update(serde_json::to_vec(&files).map_err(|error| error.to_string())?);
    }
    Ok(hash.finalize().into())
}

/// Managed directories are reserved at the root of the package, where KeyTao creates them.
pub fn reserved_package_input_component(name: &str, top_level: bool) -> bool {
    let lower = name.to_ascii_lowercase();
    lower.starts_with('.')
        || lower.contains(".userdb")
        || lower.contains(".leveldb")
        || matches!(lower.as_str(), "sync" | "log")
        || (top_level
            && matches!(
                lower.as_str(),
                "build" | "runtime" | "prebuilt" | "scheme-packages" | "rime-data" | "shared"
            ))
}

fn excluded_input(name: &str, shared: bool, top_level: bool) -> bool {
    let lower = name.to_ascii_lowercase();
    let shared_source = shared
        && top_level
        && matches!(
            lower.as_str(),
            "build" | "scheme-packages" | "rime-data" | "shared"
        );
    (!shared_source && reserved_package_input_component(name, top_level))
        || matches!(
            lower.as_str(),
            "user.yaml"
                | "installation.yaml"
                | "app-state.json"
                | "auth-tokens.json"
                | crate::english_mode::SETTINGS_LOCK_FILE
        )
        || name == PREVIOUS_BUILD
}

fn walk_files(
    root: &Path,
    shared: bool,
    action: &mut impl FnMut(&Path, &Path) -> io::Result<()>,
) -> io::Result<()> {
    fn visit(
        root: &Path,
        directory: &Path,
        shared: bool,
        action: &mut impl FnMut(&Path, &Path) -> io::Result<()>,
    ) -> io::Result<()> {
        for entry in fs::read_dir(directory)? {
            let entry = entry?;
            let path = entry.path();
            let relative = path.strip_prefix(root).unwrap();
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if excluded_input(&name, shared, root == directory) {
                continue;
            }
            if !shared && is_runtime_model_file(relative) {
                continue;
            }
            let kind = entry.file_type()?;
            if kind.is_dir() {
                visit(root, &path, shared, action)?;
            } else {
                if !kind.is_file() {
                    return Err(io::Error::other(format!(
                        "unsafe deployment input: {}",
                        relative.display()
                    )));
                }
                action(relative, &path)?;
            }
        }
        Ok(())
    }
    visit(root, root, shared, action)
}

#[cfg(all(test, not(target_os = "ios")))]
mod tests {
    use super::*;

    fn deploy_packages_with(
        control_root: &Path, shared: &Path, package_data_root: Option<&Path>,
        targets: &[PackageDeployTarget], progress: impl FnMut(DeployProgress),
        mut compile: impl FnMut(&RuntimeDirs, &mut dyn FnMut(DeployStep)) -> Result<(), String>,
    ) -> Result<(), String> {
        deploy_packages_with_mode(control_root, shared, package_data_root, targets, progress, false, |d, _, s| compile(d, s))
    }

    fn deploy_package(
        control_root: &Path, dirs: &RuntimeDirs, staged_inputs: Option<&str>,
        mut compile: impl FnMut(&RuntimeDirs) -> Result<(), String>,
    ) -> Result<DeployStep, String> {
        deploy_package_with_mode(control_root, dirs, staged_inputs, false, |stage, _| compile(stage))
    }

    fn write_receipt(build: &Path, inputs: [u8; 32]) -> Result<(), String> {
        write_receipt_with_compile(build, inputs, None)
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
    #[test]
    #[ignore = "requires the bundled ime-jd engine beside the test executable"]
    fn invalid_libjd_dictionary_preserves_active_package_and_reload_stamp() {
        let fixture = crate::preview::PreviewDirectory::create().unwrap();
        let root = fixture.path();
        let store = crate::package_store::root(root);
        fs::create_dir_all(store.join("cloud/converted/files")).unwrap();
        let active = store.join("active-manifest.json");
        let previous = br#"{"active_package":"previous"}"#;
        fs::write(&active, previous).unwrap();
        let stamp = crate::ReloadStamp::write_package(root, "previous").unwrap();
        let previous_stamp = fs::read(&stamp).unwrap();
        fs::write(
            root.join(crate::english_mode::SETTINGS_FILE),
            br#"{"engine":"libjd_engine","engines":{"converted":"libjd_engine"}}"#,
        )
        .unwrap();
        let dictionary = crate::libjd::dictionary_directory(root, "converted").unwrap();
        fs::create_dir_all(&dictionary).unwrap();
        fs::write(
            dictionary.join("schema.json"),
            br#"{"id":"converted","name":"Converted"}"#,
        )
        .unwrap();
        let blob = dictionary.join("dictionary.bin");
        fs::write(&blob, b"invalid ime-jd dictionary").unwrap();

        let error =
            try_switch_ready_package_with_schema(root, root, "converted", None, true).unwrap_err();
        assert!(error.contains("invalid ime-jd dictionary"), "{error}");
        assert_eq!(fs::read(&active).unwrap(), previous);
        assert_eq!(fs::read(&stamp).unwrap(), previous_stamp);

        let library = crate::libjd::bundled_engine_library().unwrap();
        unsafe {
            crate::jd_backend::JdBackend::build_dictionary(&library, b"converted\ta\n", &blob)
        }
        .unwrap();
        try_switch_ready_package_with_schema(root, root, "converted", None, true).unwrap();
        assert_eq!(
            RuntimeDirs::active_package_key(root).as_deref(),
            Some("converted")
        );
        assert_eq!(
            crate::ReloadStamp::package_key(&stamp).as_deref(),
            Some("converted")
        );
    }

    #[test]
    fn windows_swaps_build_generations_for_inactive_packages_too() {
        assert!(use_versioned_build(true, Some("active")));
        assert!(use_versioned_build(true, Some("just-left")));
        assert!(!use_versioned_build(false, Some("just-left")));
        assert!(!use_versioned_build(true, None));
    }

    #[test]
    fn versioned_deploy_reclaims_old_generations() {
        let fixture = crate::preview::PreviewDirectory::create().unwrap();
        let user = fixture.path();
        fs::write(user.join("custom_phrase.txt"), b"user phrase").unwrap();
        for version in [b"first", b"newer", b"third"] {
            publish_test_generation(user, version);
        }
        let published = runtime_build_dir(user).unwrap();
        assert_eq!(fs::read(published.join("default.yaml")).unwrap(), b"third");
        let generations: Vec<_> = fs::read_dir(user)
            .unwrap()
            .map(Result::unwrap)
            .filter(|entry| entry.file_type().unwrap().is_dir())
            .map(|entry| entry.path())
            .collect();
        assert_eq!(generations, [published]);
        assert_eq!(
            fs::read(user.join("custom_phrase.txt")).unwrap(),
            b"user phrase"
        );
    }

    #[test]
    fn versioned_deploy_keeps_prior_generation_until_all_readers_release_it() {
        let fixture = crate::preview::PreviewDirectory::create().unwrap();
        let user = fixture.path();
        publish_test_generation(user, b"first");
        let old = runtime_build_dir(user).unwrap();
        let dirs = RuntimeDirs {
            staging_dir: old.clone(),
            active_package_key: Some("package".into()),
            ..RuntimeDirs::flat(user, user)
        };
        let first = VersionedBuildReader::acquire(&dirs).unwrap().unwrap();
        let second = VersionedBuildReader::acquire(&dirs).unwrap().unwrap();
        publish_test_generation(user, b"second");
        publish_test_generation(user, b"third");
        let current = runtime_build_dir(user).unwrap();
        assert_ne!(old, current);
        assert!(VersionedBuildReader::acquire(&dirs).is_err());
        drop(first);
        assert_eq!(fs::read(old.join("default.yaml")).unwrap(), b"first");
        drop(second);
        assert!(!old.exists());
        assert_eq!(fs::read(current.join("default.yaml")).unwrap(), b"third");
    }

    #[test]
    fn versioned_build_is_checked_in_its_own_folder() {
        let package = crate::preview::PreviewDirectory::create().unwrap();
        let sibling = crate::preview::PreviewDirectory::create().unwrap();
        publish_test_generation(package.path(), b"first");
        let dirs = RuntimeDirs {
            staging_dir: runtime_build_dir(package.path()).unwrap(),
            active_package_key: Some("package".into()),
            ..RuntimeDirs::flat(sibling.path(), sibling.path())
        };
        assert!(VersionedBuildReader::acquire(&dirs).unwrap().is_some());
        publish_test_generation(package.path(), b"second");
        assert!(VersionedBuildReader::acquire(&dirs).is_err());
    }

    #[test]
    fn versioned_deploy_keeps_unrecognized_files_in_old_builds() {
        let fixture = crate::preview::PreviewDirectory::create().unwrap();
        let user = fixture.path();
        publish_test_generation(user, b"first");
        let old = runtime_build_dir(user).unwrap();
        fs::write(old.join("notes.txt"), b"user data").unwrap();
        publish_test_generation(user, b"second");
        assert_eq!(fs::read(old.join("notes.txt")).unwrap(), b"user data");
        assert_eq!(fs::read(old.join("default.yaml")).unwrap(), b"first");
    }

    fn publish_test_generation(user: &Path, version: &[u8]) {
        let staged = user.join(STAGE);
        fs::create_dir(&staged).unwrap();
        fs::write(staged.join("default.yaml"), version).unwrap();
        fs::write(staged.join(crate::DEPLOYED_FILE), b"deployed").unwrap();
        fs::write(staged.join(SCHEMA_RECEIPT), b"schema inputs").unwrap();
        write_receipt(&staged, [0; 32]).unwrap();
        promote_versioned_build(&staged, user).unwrap();
    }

    #[test]
    fn failed_compile_preserves_live_lua_sources_and_build() {
        let fixture = crate::preview::PreviewDirectory::create().unwrap();
        let root = fixture.path();
        let shared = root.join("shared");
        let user = root.join("runtime");
        let dirs = RuntimeDirs::flat(&user, &shared);
        fs::create_dir(&shared).unwrap();
        fs::create_dir_all(user.join("lua")).unwrap();
        fs::create_dir(&dirs.staging_dir).unwrap();
        fs::write(user.join("rime.lua"), b"old entry").unwrap();
        fs::write(user.join("lua/old.lua"), b"old module").unwrap();
        let live_data = [
            ("lua/state.yml", "live Lua data"),
            ("custom_phrase.txt", "live custom phrases"),
            ("example.user.dict.yaml", "live user words"),
        ];
        for (path, content) in live_data {
            fs::write(user.join(path), content).unwrap();
        }
        let assert_live_data = || {
            for (path, content) in live_data {
                assert_eq!(fs::read_to_string(user.join(path)).unwrap(), content);
            }
        };
        fs::write(dirs.staging_dir.join("default.yaml"), b"old build").unwrap();

        let name = ".keytao-inputs-regression";
        let preparation = user.join(name);
        fs::create_dir_all(preparation.join("lua")).unwrap();
        fs::write(preparation.join("rime.lua"), b"new entry").unwrap();
        fs::write(preparation.join("lua/new.lua"), b"new module").unwrap();
        fs::write(preparation.join("lua/.nomedia"), b"").unwrap();
        let edits = BTreeMap::from([
            (
                "rime.lua",
                StagedInput {
                    previous_sha256: Some(format!("{:x}", Sha256::digest(b"old entry"))),
                    replace: true,
                },
            ),
            (
                "lua/old.lua",
                StagedInput {
                    previous_sha256: Some(format!("{:x}", Sha256::digest(b"old module"))),
                    replace: false,
                },
            ),
            (
                "lua/new.lua",
                StagedInput {
                    previous_sha256: None,
                    replace: true,
                },
            ),
            (
                "lua/.nomedia",
                StagedInput {
                    previous_sha256: None,
                    replace: true,
                },
            ),
        ]);
        fs::write(
            preparation.join(STAGED_INPUTS_MANIFEST),
            serde_json::to_vec(&edits).unwrap(),
        )
        .unwrap();

        let compile = |stage: &RuntimeDirs, fail| {
            assert_eq!(
                fs::read(stage.user_data_dir.join("rime.lua")).unwrap(),
                b"new entry"
            );
            assert_eq!(
                fs::read(stage.user_data_dir.join("lua/new.lua")).unwrap(),
                b"new module"
            );
            assert!(!stage.user_data_dir.join("lua/old.lua").exists());
            assert!(stage.user_data_dir.join("lua/.nomedia").is_file());
            for (path, content) in live_data {
                let path = stage.user_data_dir.join(path);
                assert_eq!(fs::read_to_string(&path).unwrap(), content);
                fs::write(path, b"compiler output").unwrap();
            }
            fs::write(stage.user_data_dir.join("lua/new.lua"), b"compiler output").unwrap();
            fs::create_dir(&stage.staging_dir).unwrap();
            for output in [crate::DEPLOYED_FILE, "default.yaml", SCHEMA_RECEIPT] {
                fs::write(stage.staging_dir.join(output), b"new build").unwrap();
            }
            if fail {
                Err("compile failed".into())
            } else {
                Ok(())
            }
        };
        assert_eq!(
            deploy_package(root, &dirs, Some(name), |stage| compile(stage, true)),
            Err("compile failed".into())
        );
        assert_eq!(fs::read(user.join("rime.lua")).unwrap(), b"old entry");
        assert_eq!(fs::read(user.join("lua/old.lua")).unwrap(), b"old module");
        assert!(!user.join("lua/new.lua").exists());
        assert!(!user.join("lua/.nomedia").exists());
        assert_eq!(
            fs::read(preparation.join("lua/new.lua")).unwrap(),
            b"new module"
        );
        assert_live_data();
        assert_eq!(
            fs::read(dirs.staging_dir.join("default.yaml")).unwrap(),
            b"old build"
        );

        assert_eq!(
            deploy_package(root, &dirs, Some(name), |stage| compile(stage, false)),
            Ok(DeployStep::Done)
        );
        assert_eq!(fs::read(user.join("rime.lua")).unwrap(), b"new entry");
        assert_eq!(fs::read(user.join("lua/new.lua")).unwrap(), b"new module");
        assert!(!user.join("lua/old.lua").exists());
        assert!(user.join("lua/.nomedia").is_file());
        assert_live_data();
        assert_eq!(
            fs::read(dirs.staging_dir.join("default.yaml")).unwrap(),
            b"new build"
        );
        assert_eq!(
            deploy_package(root, &dirs, None, |_| panic!(
                "successful retry wrote a matching receipt"
            )),
            Ok(DeployStep::Skip)
        );
    }

    #[test]
    fn staged_paths_allow_nested_resources_and_keep_reserved_files_protected() {
        let fixture = crate::preview::PreviewDirectory::create().unwrap();
        let root = fixture.path();
        for path in ["assets/.nomedia", "lua/shared/fixture.lua", "assets/build/data.txt"] {
            assert_eq!(edit_path(root, Path::new(path)).unwrap(), root.join(path));
        }
        for path in [
            ".nomedia/file",
            "assets/.other",
            "sync/.nomedia",
            "../.nomedia",
            "Build/data.txt",
            "assets/runtime/user.yaml",
            "assets/runtime/catalog.userdb/CURRENT",
        ] {
            assert!(edit_path(root, Path::new(path)).is_err(), "{path}");
        }
        fs::create_dir(root.join(".nomedia")).unwrap();
        assert!(edit_path(root, Path::new(".nomedia")).is_err());
    }

    #[test]
    fn isolated_deployed_status_requires_current_package_receipt() {
        for (key, shared) in [
            ("local-fixture", "scheme-packages/local/local-fixture/files"),
            ("builtin/fixture", "rime-data"),
        ] {
            assert_current_package_receipt(key, shared);
        }
    }

    fn assert_current_package_receipt(key: &str, shared: &str) {
        let fixture = crate::preview::PreviewDirectory::create().unwrap();
        let root = fixture.path();
        let store = root.join("scheme-packages");
        let shared = root.join(shared);
        let source = shared.join("keytao_fixture.schema.yaml");
        let original = b"schema: {schema_id: keytao_fixture}\n";
        fs::create_dir_all(&store).unwrap();
        fs::create_dir_all(&shared).unwrap();
        fs::write(shared.join("default.yaml"), "schema_list: []\n").unwrap();
        fs::write(&source, original).unwrap();
        fs::write(root.join("default.yaml"), "schema_list: [{schema: legacy}]\n").unwrap();
        fs::write(
            store.join("active-manifest.json"),
            serde_json::to_vec(&serde_json::json!({"active_package": key})).unwrap(),
        )
        .unwrap();
        let dirs = RuntimeDirs::for_package(root, &shared, key).unwrap();
        let patch = dirs.user_data_dir.join("default.custom.yaml");
        let selection = b"patch: {schema_list: [{schema: keytao_fixture}]}\n";
        fs::create_dir_all(&dirs.user_data_dir).unwrap();
        fs::write(
            root.join(RuntimeDirs::MIGRATION_MARKER),
            serde_json::to_vec(&serde_json::json!({"version": 1, "runtime_package": key})).unwrap(),
        )
        .unwrap();
        fs::write(&patch, selection).unwrap();
        let overrides = "JD6_userdata/JD6_overrides.tsv";
        fs::create_dir(shared.join("JD6_userdata")).unwrap();
        fs::create_dir(dirs.user_data_dir.join("JD6_userdata")).unwrap();
        fs::write(shared.join(overrides), b"template\n").unwrap();
        fs::write(dirs.user_data_dir.join(overrides), b"template\n").unwrap();
        fs::create_dir_all(dirs.user_data_dir.join("lua/TJ")).unwrap();
        let lua_words = dirs.user_data_dir.join("lua/TJ/words.txt");
        fs::write(&lua_words, b"source words\n").unwrap();

        let target = PackageDeployTarget {
            package_key: key.into(),
            package_name: "Fixture".into(),
            materialize_error: None,
            staged_inputs: None,
        };
        deploy_packages_with(
            root,
            &shared,
            None,
            &[target],
            |_| {},
            |stage, _| {
                fs::create_dir(&stage.staging_dir).unwrap();
                fs::write(stage.staging_dir.join("default.yaml"), selection).unwrap();
                fs::write(
                    stage.staging_dir.join("keytao_fixture.schema.yaml"),
                    original,
                )
                .unwrap();
                crate::complete_resolved_deployment(
                    &stage.user_data_dir,
                    stage.package_shared(),
                    || Ok(()),
                )
            },
        )
        .unwrap();
        if key == "local-fixture" {
            std::thread::sleep(std::time::Duration::from_secs(3));
            switch_ready_package(root, &shared, key).unwrap();
            let full_checks = FULL_INPUT_CHECKS.get();
            switch_ready_package(root, &shared, key).unwrap();
            assert_eq!(FULL_INPUT_CHECKS.get(), full_checks);
            assert_eq!(
                deploy_package(root, &dirs, None, |_| panic!(
                    "cached receipt must skip compilation"
                )),
                Ok(DeployStep::Skip)
            );
            assert_eq!(FULL_INPUT_CHECKS.get(), full_checks);

            let empty = root.join("empty");
            fs::create_dir(&empty).unwrap();
            let empty_dirs = RuntimeDirs::flat(&empty, &shared);
            assert_eq!(
                deploy_package(root, &empty_dirs, None, |stage| {
                    fs::create_dir(&stage.staging_dir).unwrap();
                    for name in [crate::DEPLOYED_FILE, "default.yaml", SCHEMA_RECEIPT] {
                        fs::write(stage.staging_dir.join(name), b"build").unwrap();
                    }
                    Ok(())
                }),
                Ok(DeployStep::Done)
            );
            assert_eq!(FULL_INPUT_CHECKS.get(), full_checks + 1);
            let full_checks = FULL_INPUT_CHECKS.get();

            let modified = fs::metadata(&source).unwrap().modified().unwrap();
            let mut writer = fs::File::options()
                .write(true)
                .open(&source)
                .unwrap();
            io::Write::write_all(&mut writer, b"schema: {schema_id: keytao_xixture}\n").unwrap();
            writer.set_modified(modified).unwrap();
            #[cfg(windows)]
            assert!(input_stat(&source).is_err());
            assert_eq!(
                switch_ready_package(root, &shared, key),
                Err("请在键道 App 部署此方案包".into())
            );
            assert!(FULL_INPUT_CHECKS.get() > full_checks);
            drop(writer);
            #[cfg(windows)]
            assert!(switch_ready_package(root, &shared, key).is_err());
            let full_checks = FULL_INPUT_CHECKS.get();
            assert_eq!(
                deploy_package(root, &dirs, None, |_| Err(
                    "changed input requires compilation".into()
                )),
                Err("changed input requires compilation".into())
            );
            assert_eq!(FULL_INPUT_CHECKS.get(), full_checks + 1);
            fs::write(&source, original).unwrap();
        }
        assert!(crate::schema_install_state(root).deployed, "{key}");
        assert!(crate::schema_install_state_with_shared(root, &shared).deployed);

        fs::write(dirs.user_data_dir.join(overrides), b"learned phrase\n").unwrap();
        fs::create_dir(dirs.user_data_dir.join("white_replace")).unwrap();
        for path in [
            "JD6_userdata/JD6_usage.tsv",
            "JD6_userdata/JD6_usage_events.tsv",
            "lua/kc_count.txt",
            "lua/TJ/direct_pending.txt",
            "lua/TJ/stats.txt",
            "lua/TJ/stats.txt.tmp",
            "white_replace/whitkey_created.txt",
            "white_replace/whitkey_otj_stats.txt",
            "white_replace/whitkey_pinned.txt",
        ] {
            fs::write(dirs.user_data_dir.join(path), b"runtime state\n").unwrap();
        }
        assert!(
            crate::schema_install_state_with_shared(root, &shared).deployed,
            "learning and typing must not invalidate the published build"
        );
        assert_eq!(
            deploy_package(root, &dirs, None, |_| panic!("runtime state needs no compile")),
            Ok(DeployStep::Skip)
        );
        fs::write(&lua_words, b"edited source words\n").unwrap();
        assert!(!crate::schema_install_state_with_shared(root, &shared).deployed);
        fs::write(&lua_words, b"source words\n").unwrap();
        fs::write(shared.join(overrides), b"new upstream template\n").unwrap();
        assert!(!crate::schema_install_state_with_shared(root, &shared).deployed);
        fs::write(shared.join(overrides), b"template\n").unwrap();
        assert!(crate::schema_install_state_with_shared(root, &shared).deployed);

        fs::write(
            &source,
            b"schema: {schema_id: keytao_fixture, name: Edited}\n",
        )
        .unwrap();
        assert!(
            !crate::schema_install_state(root).deployed,
            "shared source changed"
        );
        assert!(crate::schema_build_is_available(root));
        fs::write(&source, original).unwrap();
        assert!(crate::schema_install_state(root).deployed);
        fs::write(&patch, [selection.as_slice(), b"# edited\n"].concat()).unwrap();
        assert!(
            !crate::schema_install_state(root).deployed,
            "runtime source changed"
        );
        fs::write(&patch, selection).unwrap();
        assert!(crate::schema_install_state(root).deployed);
        let build = runtime_build_dir(&dirs.user_data_dir).unwrap();
        fs::remove_file(build.join(RECEIPT)).unwrap();
        assert!(
            !crate::schema_install_state(root).deployed,
            "receipt missing"
        );
        assert!(crate::schema_build_is_available(root));
    }

    #[test]
    fn changed_input_during_compile_preserves_live_build() {
        let fixture = crate::preview::PreviewDirectory::create().unwrap();
        let root = fixture.path();
        let shared = root.join("shared");
        fs::create_dir(&shared).unwrap();
        let source = shared.join("default.yaml");
        fs::write(&source, b"old input").unwrap();
        let modified = fs::metadata(&source).unwrap().modified().unwrap();
        let dirs = RuntimeDirs::flat(&root.join("runtime"), &shared);
        fs::create_dir_all(&dirs.staging_dir).unwrap();
        fs::write(dirs.staging_dir.join("default.yaml"), b"old build").unwrap();

        assert_eq!(
            deploy_package(root, &dirs, None, |stage| {
                let mut writer = fs::File::options().write(true).open(&source).unwrap();
                io::Write::write_all(&mut writer, b"new input").unwrap();
                writer.set_modified(modified).unwrap();
                fs::create_dir(&stage.staging_dir).unwrap();
                for name in [crate::DEPLOYED_FILE, "default.yaml", SCHEMA_RECEIPT] {
                    fs::write(stage.staging_dir.join(name), b"new build").unwrap();
                }
                Ok(())
            }),
            Err("package inputs changed during deployment".into())
        );
        assert_eq!(
            fs::read(dirs.staging_dir.join("default.yaml")).unwrap(),
            b"old build"
        );
    }

    #[test]
    fn receipt_hit_does_not_compile_and_failure_does_not_stop_later_packages() {
        let fixture = crate::preview::PreviewDirectory::create().unwrap();
        let root = fixture.path();
        let bundled = root.join("bundled");
        fs::create_dir(&bundled).unwrap();
        fs::write(bundled.join("default.yaml"), "schema_list: []\n").unwrap();
        let targets = ["ready", "broken", "pending"].map(|name| PackageDeployTarget {
            package_key: format!("builtin/{name}"),
            package_name: name.into(),
            materialize_error: None,
            staged_inputs: None,
        });
        for target in &targets {
            let dirs = RuntimeDirs::for_package(root, &bundled, &target.package_key).unwrap();
            fs::create_dir_all(&dirs.user_data_dir).unwrap();
            fs::write(
                dirs.user_data_dir.join("default.custom.yaml"),
                &target.package_name,
            )
            .unwrap();
        }
        let complete = |stage: &RuntimeDirs, _: &mut dyn FnMut(DeployStep)| {
            fs::create_dir(&stage.staging_dir).unwrap();
            for name in [crate::DEPLOYED_FILE, "default.yaml", SCHEMA_RECEIPT] {
                fs::write(stage.staging_dir.join(name), b"old build").unwrap();
            }
            Ok(())
        };
        deploy_packages_with(root, &bundled, None, &targets[..2], |_| {}, complete).unwrap();
        let broken = RuntimeDirs::for_package(root, &bundled, &targets[1].package_key).unwrap();
        fs::create_dir(broken.user_data_dir.join("lua")).unwrap();
        fs::write(
            broken.user_data_dir.join("lua/sidecar.tsv"),
            b"changed input",
        )
        .unwrap();
        let mut compiled = Vec::new();
        let mut terminal = Vec::new();
        let result = deploy_packages_with(
            root,
            &bundled,
            None,
            &targets,
            |event| {
                if matches!(
                    event.step,
                    DeployStep::Skip | DeployStep::Done | DeployStep::Failed
                ) {
                    terminal.push((event.index, event.total, event.step, event.error));
                }
            },
            |stage, emit| {
                let key = stage.active_package_key.as_deref().unwrap();
                compiled.push(key.to_owned());
                complete(stage, emit)?;
                if key == "builtin/broken" {
                    assert_eq!(
                        fs::read(stage.user_data_dir.join("lua/sidecar.tsv")).unwrap(),
                        b"changed input"
                    );
                    fs::write(stage.staging_dir.join("default.yaml"), b"partial build").unwrap();
                    return Err("compile failed\nmore details".into());
                }
                Ok(())
            },
        );
        assert_eq!(compiled, ["builtin/broken", "builtin/pending"]);
        assert_eq!(
            terminal,
            [
                (1, 3, DeployStep::Skip, None),
                (2, 3, DeployStep::Failed, Some("compile failed\nmore details".into())),
                (3, 3, DeployStep::Done, None),
            ]
        );
        assert_eq!(result, Err("broken: compile failed".into()));
        assert_eq!(
            fs::read(broken.staging_dir.join("default.yaml")).unwrap(),
            b"old build"
        );

        let reader = if cfg!(target_os = "windows") {
            VersionedBuildReader::acquire(&broken).unwrap()
        } else {
            None
        };
        deploy_packages_with(
            root,
            &bundled,
            None,
            &targets[1..2],
            |_| {},
            |stage, emit| {
                complete(stage, emit)?;
                fs::write(stage.staging_dir.join("default.yaml"), b"replaced build").unwrap();
                Ok(())
            },
        )
        .unwrap();
        let build = runtime_build_dir(&broken.user_data_dir).unwrap();
        assert_eq!(
            fs::read(build.join("default.yaml")).unwrap(),
            b"replaced build"
        );

        if cfg!(target_os = "windows") {
            assert_ne!(build, broken.staging_dir);
            assert_eq!(
                fs::read(broken.staging_dir.join("default.yaml")).unwrap(),
                b"old build"
            );
            drop(reader);
            assert!(!broken.staging_dir.exists());
            return;
        }
        let previous = broken.staging_dir.with_file_name(PREVIOUS_BUILD);
        fs::rename(&broken.staging_dir, &previous).unwrap();
        assert_eq!(
            RuntimeDirs::for_package(root, &bundled, &targets[1].package_key)
                .unwrap()
                .staging_dir,
            previous
        );
        deploy_packages_with(
            root,
            &bundled,
            None,
            &targets[1..2],
            |_| {},
            |_, _| panic!("recovering a matching build must skip compilation"),
        )
        .unwrap();
        assert_eq!(
            fs::read(broken.staging_dir.join("default.yaml")).unwrap(),
            b"replaced build"
        );
    }

    #[test]
    fn unchanged_start_hashes_nothing_and_notices_every_mutation_without_hashing_dict() {
        let fixture = crate::preview::PreviewDirectory::create().unwrap();
        let root = fixture.path();
        let shared = root.join("shared");
        let user = root.join("runtime/local-work");
        let build = user.join("build");
        fs::create_dir_all(&shared).unwrap();
        fs::create_dir_all(&build).unwrap();

        let schema_orig = b"schema: {schema_id: demo, name: Demo}\n";
        let dict_orig = b"---\nname: demo\n...\nword1\taa\nword2\tbb\n";
        let extra_orig = b"extra: 1\n";
        let schema_path = user.join("demo.schema.yaml");
        let dict_path = user.join("demo.dict.yaml");
        let extra_path = user.join("extra.yaml");
        fs::write(&schema_path, schema_orig).unwrap();
        fs::write(&dict_path, dict_orig).unwrap();
        fs::write(&extra_path, extra_orig).unwrap();
        fs::write(shared.join("default.yaml"), b"schema_list: [{schema: demo}]\n").unwrap();

        let dirs = RuntimeDirs {
            user_data_dir: user.clone(),
            shared_data_dir: shared.clone(),
            staging_dir: build.clone(),
            prebuilt_data_dir: shared.join("build"),
            active_package_key: Some("local-work".into()),
        };

        // Write valid build outputs and receipt.
        fs::write(build.join("default.yaml"), b"schema_list: [{schema: demo}]\n").unwrap();
        fs::write(build.join("demo.schema.yaml"), schema_orig).unwrap();
        fs::write(build.join(crate::DEPLOYED_FILE), b"{}").unwrap();
        fs::write(build.join(SCHEMA_RECEIPT), b"{}").unwrap();
        let inputs = input_signature(root, &dirs, file_hash).unwrap();
        write_receipt(&build, inputs).unwrap();

        // Wait past the 2-second ctime cutoff so stats become cacheable.
        std::thread::sleep(std::time::Duration::from_secs(3));

        // First check warms the per-file and aggregate stat caches.
        assert!(package_receipt_matches(root, &dirs));

        // 1. Unchanged files: opens no dictionary and hashes nothing.
        reset_input_check_counters();
        assert!(package_receipt_matches(root, &dirs));
        let c = input_check_counters();
        assert_eq!(c.files_hashed, 0, "unchanged start must hash nothing: {c:?}");
        assert_eq!(c.bytes_hashed, 0, "unchanged start must read 0 hash bytes: {c:?}");
        assert_eq!(c.dict_files_hashed, 0, "unchanged start must not hash dictionaries: {c:?}");

        // 2. Same size, new time (mtime + ctime changed): noticed, dictionary NOT hashed.
        let same_size = b"schema: {schema_id: xemo, name: Demo}\n";
        assert_eq!(same_size.len(), schema_orig.len());
        fs::write(&schema_path, same_size).unwrap();
        reset_input_check_counters();
        assert!(!package_receipt_matches(root, &dirs));
        let c = input_check_counters();
        assert_eq!(c.dict_files_hashed, 0, "unchanged dict must not be hashed: {c:?}");
        assert_eq!(c.files_hashed, 1, "only the 1 changed file should be hashed: {c:?}");

        // Restore original bytes & sleep past cutoff, re-warm cache.
        fs::write(&schema_path, schema_orig).unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));
        assert!(package_receipt_matches(root, &dirs));

        // 3. Same mtime, new size: noticed, dictionary NOT hashed.
        let saved_mtime = fs::metadata(&schema_path).unwrap().modified().unwrap();
        {
            let mut f = fs::File::create(&schema_path).unwrap();
            io::Write::write_all(&mut f, b"schema: {schema_id: demo, name: Longer}\n").unwrap();
            f.set_modified(saved_mtime).unwrap();
        }
        reset_input_check_counters();
        assert!(!package_receipt_matches(root, &dirs));
        let c = input_check_counters();
        assert_eq!(c.dict_files_hashed, 0, "unchanged dict must not be hashed: {c:?}");
        assert_eq!(c.files_hashed, 1, "only the resized file should be hashed: {c:?}");

        // Restore and re-warm.
        fs::write(&schema_path, schema_orig).unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));
        assert!(package_receipt_matches(root, &dirs));

        // 4. File removed: noticed, dictionary NOT hashed.
        fs::remove_file(&extra_path).unwrap();
        reset_input_check_counters();
        assert!(!package_receipt_matches(root, &dirs));
        let c = input_check_counters();
        assert_eq!(c.dict_files_hashed, 0, "unchanged dict must not be hashed on removal: {c:?}");
        assert_eq!(c.files_hashed, 0, "removal needs no re-hashing of unchanged files: {c:?}");

        // Restore and re-warm.
        fs::write(&extra_path, extra_orig).unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));
        assert!(package_receipt_matches(root, &dirs));

        // 5. Package file replaced by another process (new inode via atomic rename, same size & mtime):
        let orig_mtime = fs::metadata(&extra_path).unwrap().modified().unwrap();
        let replacement = user.join(".replacement-tmp");
        {
            let mut f = fs::File::create(&replacement).unwrap();
            io::Write::write_all(&mut f, b"extra: 2\n").unwrap();
            f.set_modified(orig_mtime).unwrap();
        }
        fs::rename(&replacement, &extra_path).unwrap();
        reset_input_check_counters();
        assert!(!package_receipt_matches(root, &dirs));
        let c = input_check_counters();
        assert_eq!(c.dict_files_hashed, 0, "unchanged dict must not be hashed on replace: {c:?}");
        assert_eq!(c.files_hashed, 1, "only replaced file should be hashed: {c:?}");

        // Restore and re-warm.
        fs::write(&extra_path, extra_orig).unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));
        assert!(package_receipt_matches(root, &dirs));

        // 6. Mismatched InputCache version must not hit fast path.
        let cache_path = dirs.user_data_dir.join(INPUT_CACHE);
        let mut cache: serde_json::Value =
            serde_json::from_slice(&fs::read(&cache_path).unwrap()).unwrap();
        cache["version"] = serde_json::json!(INPUT_CACHE_VERSION + 1);
        fs::write(&cache_path, serde_json::to_vec(&cache).unwrap()).unwrap();
        reset_input_check_counters();
        assert!(package_receipt_matches(root, &dirs));
        let c = input_check_counters();
        assert_eq!(
            c.full_checks, 1,
            "mismatched InputCache version must bypass fast path: {c:?}"
        );
    }

    #[test]
    fn concurrent_quick_add_during_deploy_leaves_build_not_ready_and_next_deploy_picks_it_up() {
        let fixture = crate::preview::PreviewDirectory::create().unwrap();
        let root = fixture.path();
        let shared = root.join("rime-data");
        fs::create_dir_all(&shared).unwrap();
        fs::write(shared.join("default.yaml"), "schema_list:\n  - schema: keytao\n").unwrap();
        fs::write(
            shared.join("keytao.schema.yaml"),
            "schema:\n  schema_id: keytao\n",
        )
        .unwrap();

        let marker = root.join(RuntimeDirs::MIGRATION_MARKER);
        fs::create_dir_all(marker.parent().unwrap()).unwrap();
        fs::write(
            &marker,
            serde_json::json!({
                "version": RuntimeDirs::MIGRATION_VERSION,
                "runtime_package": "builtin/keytao",
            })
            .to_string(),
        )
        .unwrap();

        let initial_dict = "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n旧词\tjc\n";
        fs::write(root.join(crate::user_words::USER_DICTIONARY), initial_dict).unwrap();

        let rt = RuntimeDirs::isolated_user_data_dir(root, "builtin/keytao").unwrap();
        fs::create_dir_all(&rt).unwrap();
        fs::write(
            rt.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: keytao\n",
        )
        .unwrap();
        fs::write(rt.join("keytao.schema.yaml"), "schema:\n  schema_id: keytao\n").unwrap();
        fs::write(rt.join(crate::user_words::USER_DICTIONARY), initial_dict).unwrap();

        let fake_compile = |stage: &RuntimeDirs, emit: &mut dyn FnMut(DeployStep)| -> Result<(), String> {
            emit(DeployStep::Compile);
            fs::create_dir_all(&stage.staging_dir).map_err(|e| e.to_string())?;
            let (default_yaml, schema_file, schema_body) =
                if stage.user_data_dir.join("rime_ice.schema.yaml").is_file() {
                    (
                        "schema_list:\n  - schema: rime_ice\n",
                        "rime_ice.schema.yaml",
                        "schema:\n  schema_id: rime_ice\n",
                    )
                } else {
                    (
                        "schema_list:\n  - schema: keytao\n",
                        "keytao.schema.yaml",
                        "schema:\n  schema_id: keytao\n",
                    )
                };
            fs::write(stage.staging_dir.join("default.yaml"), default_yaml)
                .map_err(|e| e.to_string())?;
            fs::write(stage.staging_dir.join(schema_file), schema_body)
                .map_err(|e| e.to_string())?;
            crate::complete_resolved_deployment(
                &stage.user_data_dir,
                stage.package_shared(),
                || Ok(()),
            )
        };

        let targets = vec![PackageDeployTarget {
            package_key: "builtin/keytao".into(),
            package_name: "键道".into(),
            staged_inputs: None,
            materialize_error: None,
        }];

        // 1. Initial V1 deploy succeeds and is ready.
        deploy_packages_with(root, &shared, None, &targets, |_| {}, fake_compile).unwrap();
        let dirs = RuntimeDirs::resolve(root, &shared).unwrap();
        assert!(rime_package_build_ready(root, &dirs), "V1 build should be ready");

        // 2. Concurrent quick-add during Compile prevents marking the stale V1 build ready.
        fs::write(
            rt.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: keytao\n  menu/page_size: 5\n",
        )
        .unwrap();
        let mut fired = false;
        deploy_packages_with(
            root,
            &shared,
            None,
            &targets,
            |progress| {
                if !fired && progress.step == DeployStep::Compile {
                    fired = true;
                    let qa = crate::user_words::quick_add_ime_user_word(
                        root,
                        Some("builtin/keytao"),
                        Some("keytao"),
                        "并发新词",
                        "bfxc",
                    )
                    .expect("concurrent quick_add should succeed");
                    assert!(!qa.already_exists && qa.needs_deploy);
                }
            },
            fake_compile,
        )
        .unwrap();
        assert!(fired, "Compile step must have fired");
        let dirs_after = RuntimeDirs::resolve(root, &shared).unwrap();
        assert!(
            !rime_package_build_ready(root, &dirs_after),
            "build must NOT be marked ready when control_root/keytao.user.dict.yaml changed during deploy"
        );

        // 3. Even if a stale V1 receipt were present, input_signature compares control_root user words.
        let v2_dict = fs::read_to_string(root.join(crate::user_words::USER_DICTIONARY)).unwrap();
        assert!(v2_dict.contains("并发新词\tbfxc"));
        assert!(!fs::read_to_string(rt.join(crate::user_words::USER_DICTIONARY))
            .unwrap()
            .contains("并发新词\tbfxc"));
        // Next deploy after materializing V2 into runtime compiles V2 and marks build ready.
        fs::write(rt.join(crate::user_words::USER_DICTIONARY), &v2_dict).unwrap();
        deploy_packages_with(root, &shared, None, &targets, |_| {}, fake_compile).unwrap();
        let dirs_v2 = RuntimeDirs::resolve(root, &shared).unwrap();
        assert!(
            rime_package_build_ready(root, &dirs_v2),
            "next deploy with updated user dictionary must mark build ready"
        );

        // 4. Modifying control_root/keytao.user.dict.yaml directly invalidates receipt match even without deleting RECEIPT.
        let v3_dict = format!("{v2_dict}后续词\thxc\n");
        fs::write(root.join(crate::user_words::USER_DICTIONARY), &v3_dict).unwrap();
        assert!(
            !rime_package_build_ready(root, &dirs_v2),
            "stale receipt must not match when control_root/keytao.user.dict.yaml has a newer word"
        );

        // 5. A non-KeyTao package (e.g. builtin/rime-ice) is unaffected by control_root/keytao.user.dict.yaml changes.
        let ice_rt = RuntimeDirs::isolated_user_data_dir(root, "builtin/rime-ice").unwrap();
        fs::create_dir_all(&ice_rt).unwrap();
        fs::write(
            ice_rt.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: rime_ice\n",
        )
        .unwrap();
        fs::write(
            ice_rt.join("rime_ice.schema.yaml"),
            "schema:\n  schema_id: rime_ice\n",
        )
        .unwrap();
        let ice_targets = vec![PackageDeployTarget {
            package_key: "builtin/rime-ice".into(),
            package_name: "雾凇".into(),
            staged_inputs: None,
            materialize_error: None,
        }];
        deploy_packages_with(root, &shared, None, &ice_targets, |_| {}, fake_compile).unwrap();
        let ice_dirs = RuntimeDirs::for_package(root, &shared, "builtin/rime-ice").unwrap();
        assert!(rime_package_build_ready(root, &ice_dirs));
        fs::write(
            root.join(crate::user_words::USER_DICTIONARY),
            format!("{v3_dict}仅键道词\tjjd\n"),
        )
        .unwrap();
        assert!(
            rime_package_build_ready(root, &ice_dirs),
            "non-KeyTao package must not be invalidated by keytao.user.dict.yaml edits"
        );
    }

    // Four words, not one: librime 1.19 `Table::OnBuildFinish` keeps using `metadata_` after the
    // table file had to grow, which a one-word dictionary triggers. Linux then crashes.
    fn write_minimal_package_fixture(root: &Path, shared: &Path, key: &str, word: &str) -> RuntimeDirs {
        fs::create_dir_all(shared).unwrap();
        let rt = RuntimeDirs::isolated_user_data_dir(root, key).unwrap();
        fs::create_dir_all(&rt).unwrap();
        fs::write(
            rt.join("default.yaml"),
            "config_version: '1'\nschema_list: [{schema: demo}]\n",
        )
        .unwrap();
        fs::write(
            rt.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: demo\n",
        )
        .unwrap();
        fs::write(
            rt.join("demo.schema.yaml"),
            "schema: {schema_id: demo, name: Demo, version: '1'}\nengine:\n  processors: [speller, selector, express_editor]\n  segmentors: [abc_segmentor, fallback_segmentor]\n  translators: [table_translator]\n  filters: [uniquifier]\nspeller: {alphabet: abcdefghijklmnopqrstuvwxyz}\ntranslator: {dictionary: demo, enable_user_dict: false}\n",
        )
        .unwrap();
        fs::write(
            rt.join("demo.dict.yaml"),
            format!(
                "---\nname: demo\nversion: '1'\nsort: by_weight\nuse_preset_vocabulary: false\n...\n{word}\tcs\t100\n丁\tw\t1\n戊\tx\t1\n己\ty\t1\n"
            ),
        )
        .unwrap();
        RuntimeDirs::for_package(root, shared, key).unwrap()
    }

    fn mock_compile_ok(stage: &RuntimeDirs, marker: &[u8]) -> Result<(), String> {
        fs::create_dir_all(&stage.staging_dir).map_err(|e| e.to_string())?;
        fs::write(
            stage.staging_dir.join("default.yaml"),
            b"schema_list:\n  - schema: demo\n",
        )
        .map_err(|e| e.to_string())?;
        fs::write(
            stage.staging_dir.join("demo.schema.yaml"),
            b"schema:\n  schema_id: demo\n  name: Demo\n",
        )
        .map_err(|e| e.to_string())?;
        fs::write(stage.staging_dir.join("demo.prism.bin"), marker).map_err(|e| e.to_string())?;
        fs::write(stage.staging_dir.join("demo.table.bin"), marker).map_err(|e| e.to_string())?;
        crate::complete_resolved_deployment(&stage.user_data_dir, stage.package_shared(), || Ok(()))
    }

    #[test]
    fn crash_at_every_step_preserves_usable_previous_generation() {
        let dir = crate::preview::PreviewDirectory::create().unwrap();
        let root = dir.path();
        let shared = root.join("shared");
        let key = "builtin/crash-safe";
        let dirs = write_minimal_package_fixture(root, &shared, key, "旧词");

        // Publish generation 1 cleanly.
        let step = deploy_package(root, &dirs, None, |stage| mock_compile_ok(stage, b"gen1"))
            .unwrap();
        assert_eq!(step, DeployStep::Done);
        let dirs = RuntimeDirs::for_package(root, &shared, key).unwrap();
        let build = runtime_build_dir(&dirs.user_data_dir).unwrap();
        assert_eq!(fs::read(build.join("demo.table.bin")).unwrap(), b"gen1");
        assert!(rime_package_build_ready(root, &dirs));

        // Step 1: Crash / error during Materialize.
        let target_err = vec![PackageDeployTarget {
            package_key: key.into(),
            package_name: "crash-safe".into(),
            materialize_error: Some("simulated materialize crash".into()),
            staged_inputs: None,
        }];
        assert!(deploy_packages_with(root, &shared, None, &target_err, |_| {}, |_, _| Ok(())).is_err());
        assert_eq!(fs::read(build.join("demo.table.bin")).unwrap(), b"gen1");
        assert!(rime_package_build_ready(root, &dirs));

        // Step 2: Crash leaving corrupt/truncated staged inputs manifest.
        let bad_stage = dirs.user_data_dir.join(format!("{STAGED_INPUTS_PREFIX}corrupt1"));
        fs::create_dir_all(&bad_stage).unwrap();
        fs::write(bad_stage.join(STAGED_INPUTS_MANIFEST), b"{half-written").unwrap();
        assert!(
            deploy_package(root, &dirs, Some(&format!("{STAGED_INPUTS_PREFIX}corrupt1")), |stage| {
                mock_compile_ok(stage, b"gen2")
            })
            .is_err()
        );
        let _ = fs::remove_dir_all(&bad_stage);
        assert_eq!(fs::read(build.join("demo.table.bin")).unwrap(), b"gen1");
        assert!(rime_package_build_ready(root, &dirs));

        // Step 3: Crash mid-Compile leaving partial build files in stage.
        let orig_dict = fs::read(dirs.user_data_dir.join("demo.dict.yaml")).unwrap();
        fs::write(
            dirs.user_data_dir.join("demo.dict.yaml"),
            "---\nname: demo\nversion: '1'\nsort: by_weight\nuse_preset_vocabulary: false\n...\n新词\tcs\t100\n",
        )
        .unwrap();
        assert!(
            deploy_package(root, &dirs, None, |stage| {
                fs::create_dir_all(&stage.staging_dir).unwrap();
                fs::write(stage.staging_dir.join(crate::DEPLOYING_FILE), b"in-progress").unwrap();
                fs::write(stage.staging_dir.join("demo.table.bin"), b"half-written-table").unwrap();
                Err("simulated compile crash".into())
            })
            .is_err()
        );
        assert!(!dirs.user_data_dir.join(STAGE).exists());
        assert_eq!(fs::read(build.join("demo.table.bin")).unwrap(), b"gen1");

        // Step 4: Crash during Validate (after compile outputs were written).
        assert!(
            deploy_package(root, &dirs, None, |stage| {
                mock_compile_ok(stage, b"gen2-unvalidated")?;
                Err("simulated validation crash".into())
            })
            .is_err()
        );
        assert_eq!(fs::read(build.join("demo.table.bin")).unwrap(), b"gen1");

        // Step 5: Crash before receipt/outputs complete (missing default.yaml -> write_receipt fails).
        assert!(
            deploy_package(root, &dirs, None, |stage| {
                fs::create_dir_all(&stage.staging_dir).unwrap();
                fs::write(stage.staging_dir.join(SCHEMA_RECEIPT), b"{}").unwrap();
                Ok(())
            })
            .is_err()
        );
        assert_eq!(fs::read(build.join("demo.table.bin")).unwrap(), b"gen1");

        // Step 6: Crash during non-atomic promote (only PREVIOUS_BUILD exists, build missing) -> recover_build restores gen1.
        fs::write(dirs.user_data_dir.join("demo.dict.yaml"), &orig_dict).unwrap();
        #[cfg(not(windows))]
        {
            let prev = build.with_file_name(PREVIOUS_BUILD);
            fs::rename(&build, &prev).unwrap();
            assert!(!build.exists());
            let step_recover =
                deploy_package(root, &dirs, None, |_| panic!("recovered gen1 must match receipt"))
                    .unwrap();
            assert_eq!(step_recover, DeployStep::Skip);
            assert_eq!(fs::read(build.join("demo.table.bin")).unwrap(), b"gen1");
            assert!(rime_package_build_ready(root, &dirs));
        }
    }

    #[test]
    fn two_concurrent_deployments_serialize_without_corrupting_build() {
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };

        let dir = crate::preview::PreviewDirectory::create().unwrap();
        let root = dir.path().to_path_buf();
        let shared = root.join("shared");
        let key = "builtin/concurrent";
        let _ = write_minimal_package_fixture(&root, &shared, key, "并发词");
        let targets = vec![PackageDeployTarget {
            package_key: key.into(),
            package_name: "concurrent".into(),
            materialize_error: None,
            staged_inputs: None,
        }];

        let active_compiles = Arc::new(AtomicUsize::new(0));
        let max_concurrent = Arc::new(AtomicUsize::new(0));
        let total_compiles = Arc::new(AtomicUsize::new(0));

        let run_one = |tag: &'static [u8]| {
            let root = root.clone();
            let shared = shared.clone();
            let targets = targets.clone();
            let active = active_compiles.clone();
            let max_c = max_concurrent.clone();
            let total = total_compiles.clone();
            std::thread::spawn(move || {
                let _lock = deploy_lock(&root, true).unwrap();
                deploy_packages_with(
                    &root,
                    &shared,
                    None,
                    &targets,
                    |_| {},
                    |stage, steps| {
                        let cur = active.fetch_add(1, Ordering::SeqCst) + 1;
                        max_c.fetch_max(cur, Ordering::SeqCst);
                        total.fetch_add(1, Ordering::SeqCst);
                        steps(DeployStep::Compile);
                        std::thread::sleep(std::time::Duration::from_millis(80));
                        let res = mock_compile_ok(stage, tag);
                        active.fetch_sub(1, Ordering::SeqCst);
                        res
                    },
                )
            })
        };

        let t1 = run_one(b"thread1");
        let t2 = run_one(b"thread2");
        t1.join().unwrap().unwrap();
        t2.join().unwrap().unwrap();

        assert_eq!(
            max_concurrent.load(Ordering::SeqCst),
            1,
            "two deployments must never compile concurrently on the same root"
        );
        assert_eq!(
            total_compiles.load(Ordering::SeqCst),
            1,
            "second serialized deployment must see matching receipt and skip"
        );
        let dirs = RuntimeDirs::for_package(&root, &shared, key).unwrap();
        assert!(rime_package_build_ready(&root, &dirs));
    }

    #[test]
    fn backward_clock_invalidates_stat_caches_and_never_falsely_skips() {
        let dir = crate::preview::PreviewDirectory::create().unwrap();
        let root = dir.path();
        let shared = root.join("shared");
        let key = "builtin/clock-back";
        let dirs = write_minimal_package_fixture(root, &shared, key, "时钟一");

        // Deploy first, then wait past the 2s ctime cutoff so stat caches are populated.
        deploy_package(root, &dirs, None, |stage| mock_compile_ok(stage, b"v1")).unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));
        let build = runtime_build_dir(&dirs.user_data_dir).unwrap();
        let (_, matched) = check_package_receipt(root, &dirs, &build).unwrap();
        assert!(matched);
        assert!(dirs.user_data_dir.join(INPUT_CACHE).is_file());

        // Simulate system clock running backwards by 1 hour: recorded_at is now in the future!
        let cache_path = dirs.user_data_dir.join(INPUT_CACHE);
        let mut cache: InputCache =
            serde_json::from_slice(&fs::read(&cache_path).unwrap()).unwrap();
        cache.recorded_at += 3600;
        fs::write(&cache_path, serde_json::to_vec(&cache).unwrap()).unwrap();

        // Mutate input AND set mtime into the future (simulating file written before clock jumped back).
        let dict_path = dirs.user_data_dir.join("demo.dict.yaml");
        fs::write(
            &dict_path,
            "---\nname: demo\nversion: '1'\nsort: by_weight\nuse_preset_vocabulary: false\n...\n时钟二\tcs\t100\n丁\tw\t1\n戊\tx\t1\n己\ty\t1\n",
        )
        .unwrap();
        let future = SystemTime::now() + std::time::Duration::from_secs(600);
        let f = fs::File::options().write(true).open(&dict_path).unwrap();
        f.set_modified(future).unwrap();

        let (_, matched_after) = check_package_receipt(root, &dirs, &build).unwrap();
        assert!(
            !matched_after,
            "backward clock + modified file must NEVER falsely skip"
        );
        let step = deploy_package(root, &dirs, None, |stage| mock_compile_ok(stage, b"v2")).unwrap();
        assert_eq!(step, DeployStep::Done);
        let build = runtime_build_dir(&dirs.user_data_dir).unwrap();
        assert_eq!(fs::read(build.join("demo.table.bin")).unwrap(), b"v2");
    }

    #[test]
    fn same_size_and_mtime_different_content_never_falsely_skips_or_reuses_stale_build() {
        let dir = crate::preview::PreviewDirectory::create().unwrap();
        let root = dir.path();
        let shared = root.join("shared");
        let key = "builtin/same-size-time";
        let dirs = write_minimal_package_fixture(root, &shared, key, "甲乙");

        // Run a real librime deploy so SCHEMA_RECEIPT, ARTIFACT_INDEX, INPUT_CACHE, and INPUT_FILES_CACHE are populated.
        let targets = vec![PackageDeployTarget {
            package_key: key.into(),
            package_name: "same-size-time".into(),
            materialize_error: None,
            staged_inputs: None,
        }];
        std::thread::sleep(std::time::Duration::from_secs(3));
        deploy_packages(root, &shared, None, &targets, |_| {}).unwrap();
        let build = runtime_build_dir(&dirs.user_data_dir).unwrap();
        // Populate aggregate INPUT_CACHE on steady state.
        let (_, matched) = check_package_receipt(root, &dirs, &build).unwrap();
        assert!(matched);

        // Overwrite BOTH demo.dict.yaml and demo.schema.yaml with DIFFERENT content of the EXACT SAME BYTE LENGTH
        // and immediately restore their exact previous mtime!
        let dict_path = dirs.user_data_dir.join("demo.dict.yaml");
        let old_dict_bytes = fs::read(&dict_path).unwrap();
        let old_dict_mtime = fs::metadata(&dict_path).unwrap().modified().unwrap();
        let new_dict_str = String::from_utf8(old_dict_bytes.clone())
            .unwrap()
            .replace("甲乙", "丙丁");
        assert_eq!(new_dict_str.len(), old_dict_bytes.len());
        fs::write(&dict_path, new_dict_str.as_bytes()).unwrap();
        fs::File::options()
            .write(true)
            .open(&dict_path)
            .unwrap()
            .set_modified(old_dict_mtime)
            .unwrap();

        let schema_path = dirs.user_data_dir.join("demo.schema.yaml");
        let old_schema_bytes = fs::read(&schema_path).unwrap();
        let old_schema_mtime = fs::metadata(&schema_path).unwrap().modified().unwrap();
        let new_schema_str = String::from_utf8(old_schema_bytes.clone())
            .unwrap()
            .replace("name: Demo", "name: Dem2");
        assert_eq!(new_schema_str.len(), old_schema_bytes.len());
        fs::write(&schema_path, new_schema_str.as_bytes()).unwrap();
        fs::File::options()
            .write(true)
            .open(&schema_path)
            .unwrap()
            .set_modified(old_schema_mtime)
            .unwrap();

        // 1. Receipt check MUST detect the change despite identical size and mtime.
        let (_, matched_after) = check_package_receipt(root, &dirs, &build).unwrap();
        assert!(
            !matched_after,
            "same-size same-mtime edit must NEVER falsely skip"
        );

        // 2. Schema config seeding SHA-256 check MUST reject seeding the stale compiled schema.
        let prev_schema_receipt = crate::schema_inputs::read_receipt_from_build(&build);
        assert!(
            !crate::schema_inputs::schema_config_matches_receipt(
                &dirs.user_data_dir,
                &build,
                "demo",
                dirs.package_shared(),
                &prev_schema_receipt,
            ),
            "same-size same-mtime schema edit must NOT reuse stale compiled schema.yaml"
        );

        // 3. Re-deploying MUST recompile and publish the updated schema name & dict word!
        let mut saw_compile = false;
        deploy_packages(root, &shared, None, &targets, |p| {
            if p.step == DeployStep::Compile {
                saw_compile = true;
            }
        })
        .unwrap();
        assert!(saw_compile, "deploy must compile after same-size same-mtime edit");
        let build = runtime_build_dir(&dirs.user_data_dir).unwrap();
        let compiled_schema = fs::read_to_string(build.join("demo.schema.yaml")).unwrap();
        assert!(
            compiled_schema.contains("Dem2"),
            "compiled schema must contain updated name Dem2, got:\n{compiled_schema}"
        );
    }

    #[test]
    fn truncate_empty_and_delete_each_file_kind_invalidates_fast_check_and_repairs_on_next_deploy() {
        let dir = crate::preview::PreviewDirectory::create().unwrap();
        let root = dir.path();
        let shared = root.join("shared");
        let key = "builtin/power-loss";
        let dirs = write_minimal_package_fixture(root, &shared, key, "断电词");
        // Also add a Lua helper file so we test Lua sources too.
        fs::create_dir_all(dirs.user_data_dir.join("lua")).unwrap();
        fs::write(
            dirs.user_data_dir.join("lua/helper.lua"),
            "local M = {}\nfunction M.ok() return true end\nreturn M\n",
        )
        .unwrap();

        let targets = vec![PackageDeployTarget {
            package_key: key.into(),
            package_name: "power-loss".into(),
            materialize_error: None,
            staged_inputs: None,
        }];

        // Initial deploy and warm aggregate stat cache.
        deploy_packages(root, &shared, None, &targets, |_| {}).unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));
        assert!(all_targets_up_to_date(root, &shared, None, &targets));
        assert!(all_targets_up_to_date(root, &shared, None, &targets));

        let build = runtime_build_dir(&dirs.user_data_dir).unwrap();
        let orig_table = fs::read(build.join("demo.table.bin")).unwrap();
        let orig_reverse = fs::read(build.join("demo.reverse.bin")).unwrap();
        let orig_prism = fs::read(build.join("demo.prism.bin")).unwrap();
        assert!(orig_table.len() > 64);
        assert!(orig_reverse.len() > 64);
        assert!(orig_prism.len() > 64);

        let compiled_kinds = [
            "demo.table.bin",
            "demo.reverse.bin",
            "demo.prism.bin",
            "demo.schema.yaml",
            "default.yaml",
            crate::DEPLOYED_FILE,
            SCHEMA_RECEIPT,
            RECEIPT,
        ];

        for file_name in compiled_kinds {
            for mode in ["truncate", "empty", "delete"] {
                let build = runtime_build_dir(&dirs.user_data_dir).unwrap();
                let target_path = build.join(file_name);
                let before_len = fs::metadata(&target_path).unwrap().len();
                match mode {
                    "truncate" => {
                        // Keep > 48 bytes when possible so binary magic headers stay intact!
                        let cut = if before_len > 64 { 60 } else { (before_len / 2).max(1) };
                        let f = fs::File::options().write(true).open(&target_path).unwrap();
                        f.set_len(cut).unwrap();
                    }
                    "empty" => {
                        let f = fs::File::options().write(true).open(&target_path).unwrap();
                        f.set_len(0).unwrap();
                    }
                    "delete" => {
                        fs::remove_file(&target_path).unwrap();
                    }
                    _ => unreachable!(),
                }

                let cur_dirs = RuntimeDirs::for_package(root, &shared, key).unwrap();
                assert!(
                    !all_targets_up_to_date(root, &shared, None, &targets),
                    "{file_name} ({mode}) must end nothing-changed fast check"
                );
                assert!(
                    !package_receipt_matches(root, &cur_dirs),
                    "{file_name} ({mode}) must invalidate package_receipt_matches"
                );

                let mut steps = Vec::new();
                deploy_packages(root, &shared, None, &targets, |p| steps.push(p.step)).unwrap();
                assert!(
                    steps.contains(&DeployStep::Done),
                    "{file_name} ({mode}) next deploy must rebuild/repair, got {steps:?}"
                );
                let repaired_build = runtime_build_dir(&dirs.user_data_dir).unwrap();
                let repaired_dirs = RuntimeDirs::for_package(root, &shared, key).unwrap();
                assert!(
                    fs::metadata(repaired_build.join(file_name)).is_ok_and(|m| m.len() > 0),
                    "{file_name} ({mode}) must be repaired to non-zero size"
                );
                assert_eq!(
                    fs::read(repaired_build.join("demo.table.bin")).unwrap(),
                    orig_table,
                    "table.bin must be intact after repairing {file_name} ({mode})"
                );
                assert_eq!(
                    fs::read(repaired_build.join("demo.reverse.bin")).unwrap(),
                    orig_reverse,
                    "reverse.bin must be intact after repairing {file_name} ({mode})"
                );
                assert!(package_receipt_matches(root, &repaired_dirs));
            }
        }

        // Source files: truncate, empty, and delete must each immediately end nothing-changed.
        let source_kinds = [
            "demo.dict.yaml",
            "demo.schema.yaml",
            "default.custom.yaml",
            "lua/helper.lua",
        ];
        for rel in source_kinds {
            let path = dirs.user_data_dir.join(rel);
            let orig = fs::read(&path).unwrap();
            for mode in ["truncate", "empty", "delete"] {
                match mode {
                    "truncate" => {
                        let f = fs::File::options().write(true).open(&path).unwrap();
                        f.set_len((orig.len() as u64 / 2).max(1)).unwrap();
                    }
                    "empty" => {
                        let f = fs::File::options().write(true).open(&path).unwrap();
                        f.set_len(0).unwrap();
                    }
                    "delete" => {
                        fs::remove_file(&path).unwrap();
                    }
                    _ => unreachable!(),
                }
                assert!(
                    !all_targets_up_to_date(root, &shared, None, &targets),
                    "source {rel} ({mode}) must end nothing-changed fast check"
                );
                fs::write(&path, &orig).unwrap();
            }
        }

        // Verify the repaired deployment still types the expected word via librime.
        let marker = root.join(RuntimeDirs::MIGRATION_MARKER);
        fs::create_dir_all(marker.parent().unwrap()).unwrap();
        fs::write(
            &marker,
            serde_json::json!({
                "version": RuntimeDirs::MIGRATION_VERSION,
                "runtime_package": key,
            })
            .to_string(),
        )
        .unwrap();
        switch_ready_package(root, &shared, key).unwrap();
        let runtime = crate::ImeRuntime::with_dirs(root, shared.to_string_lossy().into_owned());
        runtime.init_without_deploy().unwrap();
        let session = runtime.create_session().unwrap();
        let mut last = None;
        for ch in "cs".chars() {
            last = Some(session.process_key_result(ch as u32, 0));
        }
        let texts: Vec<String> = last
            .unwrap()
            .unwrap()
            .state
            .candidates
            .iter()
            .map(|c| c.text.clone())
            .collect();
        assert!(texts.iter().any(|t| t == "断电词"), "got {texts:?}");
        drop(session);
        let _ = runtime.shutdown();
    }

    #[test]
    fn lua_only_edit_with_skipped_schema_falls_back_to_full_compile() {
        let dir = crate::preview::PreviewDirectory::create().unwrap();
        let root = dir.path();
        let shared = root.join("shared");
        let key = "builtin/lua-skipped";
        let dirs = write_minimal_package_fixture(root, &shared, key, "正常词");
        fs::write(
            dirs.user_data_dir.join("keytao_broken.schema.yaml"),
            include_bytes!("../tests/fixtures/skip_broken/broken.schema.yaml"),
        )
        .unwrap();
        fs::write(
            dirs.user_data_dir.join("symbols.yaml"),
            include_bytes!("../tests/fixtures/skip_broken/symbols.yaml"),
        )
        .unwrap();
        fs::write(
            dirs.user_data_dir.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: demo\n    - schema: keytao_broken\n",
        )
        .unwrap();
        fs::create_dir_all(dirs.user_data_dir.join("lua")).unwrap();
        fs::write(
            dirs.user_data_dir.join("lua/helper.lua"),
            "local M = {}\nreturn M\n",
        )
        .unwrap();
        let targets = vec![PackageDeployTarget {
            package_key: key.into(),
            package_name: "lua-skipped".into(),
            materialize_error: None,
            staged_inputs: None,
        }];
        deploy_packages(root, &shared, None, &targets, |_| {}).unwrap();
        let build = runtime_build_dir(&dirs.user_data_dir).unwrap();
        assert!(build.join(crate::SKIPPED_SCHEMAS_FILE).is_file());

        fs::write(
            dirs.user_data_dir.join("lua/helper.lua"),
            "local M = {}\n-- edited\nreturn M\n",
        )
        .unwrap();
        deploy_packages(root, &shared, None, &targets, |_| {})
            .expect("Lua-only edit on package with a skipped schema must fall back to full compile");
        let build = runtime_build_dir(&dirs.user_data_dir).unwrap();
        assert!(build.join(crate::SKIPPED_SCHEMAS_FILE).is_file());
    }

    #[test]
    fn validate_only_failure_falls_back_to_clean_full_compile() {
        let dir = crate::preview::PreviewDirectory::create().unwrap();
        let root = dir.path();
        let shared = root.join("shared");
        let key = "builtin/validate-fallback";
        let dirs = write_minimal_package_fixture(root, &shared, key, "回退词");
        fs::create_dir_all(dirs.user_data_dir.join("lua")).unwrap();
        fs::write(dirs.user_data_dir.join("lua/helper.lua"), "return 1\n").unwrap();

        deploy_package_with_mode(root, &dirs, None, true, |stage, mode| {
            assert_eq!(mode, CompileMode::Full);
            mock_compile_ok(stage, b"gen1")
        })
        .unwrap();

        // Edit only lua/helper.lua so deploy_package_with_mode tries ValidateOnly first.
        fs::write(dirs.user_data_dir.join("lua/helper.lua"), "return 2\n").unwrap();
        let mut modes = Vec::new();
        let step = deploy_package_with_mode(root, &dirs, None, true, |stage, mode| {
            modes.push(mode);
            if mode == CompileMode::ValidateOnly {
                // Leave dirty files in both stage root and stage/build before failing.
                fs::write(stage.user_data_dir.join("dirty_from_validate.txt"), b"stale").unwrap();
                fs::write(stage.staging_dir.join("dirty_build_file.bin"), b"stale").unwrap();
                return Err("simulated validate-only failure".into());
            }
            assert!(
                !stage.user_data_dir.join("dirty_from_validate.txt").exists(),
                "clean stage must not contain leftover files from failed ValidateOnly"
            );
            assert!(
                !stage.staging_dir.join("dirty_build_file.bin").exists(),
                "clean stage build dir must not contain leftover files from failed ValidateOnly"
            );
            mock_compile_ok(stage, b"gen2")
        })
        .unwrap();

        assert_eq!(step, DeployStep::Done);
        assert_eq!(modes, vec![CompileMode::ValidateOnly, CompileMode::Full]);
        let build = runtime_build_dir(&dirs.user_data_dir).unwrap();
        assert_eq!(fs::read(build.join("demo.table.bin")).unwrap(), b"gen2");
        assert!(!build.join("dirty_build_file.bin").exists());
    }

    #[test]
    fn rime_lua_and_windows_patched_helpers_count_as_compile_inputs() {
        let dir = crate::preview::PreviewDirectory::create().unwrap();
        let root = dir.path();
        let shared = root.join("shared");
        let key = "builtin/compile-lua-inputs";
        let dirs = write_minimal_package_fixture(root, &shared, key, "词");
        fs::create_dir_all(dirs.user_data_dir.join("lua")).unwrap();
        fs::write(dirs.user_data_dir.join("rime.lua"), "my_filter = require('mod_a')\n").unwrap();
        fs::write(dirs.user_data_dir.join("lua/helpers.lua"), "return 1\n").unwrap();
        fs::write(dirs.user_data_dir.join("lua/other.lua"), "return 1\n").unwrap();

        let sig1 = compile_signature_runtime(root, &dirs, file_hash).unwrap();
        fs::write(dirs.user_data_dir.join("rime.lua"), "my_filter = require('mod_b')\n").unwrap();
        let sig2 = compile_signature_runtime(root, &dirs, file_hash).unwrap();
        assert_ne!(sig1, sig2, "rime.lua must invalidate compile_signature_runtime");

        fs::write(dirs.user_data_dir.join("lua/helpers.lua"), "return 2\n").unwrap();
        let sig3 = compile_signature_runtime(root, &dirs, file_hash).unwrap();
        assert_ne!(sig2, sig3, "lua/helpers.lua must invalidate compile_signature_runtime");

        fs::write(dirs.user_data_dir.join("lua/other.lua"), "return 2\n").unwrap();
        let sig4 = compile_signature_runtime(root, &dirs, file_hash).unwrap();
        assert_eq!(sig3, sig4, "ordinary lua module edits remain runtime-only");
    }

    #[test]
    fn validate_only_and_full_failure_returns_full_compile_error() {
        let dir = crate::preview::PreviewDirectory::create().unwrap();
        let root = dir.path();
        let shared = root.join("shared");
        let key = "builtin/validate-both-fail";
        let dirs = write_minimal_package_fixture(root, &shared, key, "双败词");
        fs::create_dir_all(dirs.user_data_dir.join("lua")).unwrap();
        fs::write(dirs.user_data_dir.join("lua/helper.lua"), "return 1\n").unwrap();

        deploy_package_with_mode(root, &dirs, None, true, |stage, _| {
            mock_compile_ok(stage, b"gen1")
        })
        .unwrap();

        fs::write(dirs.user_data_dir.join("lua/helper.lua"), "return 2\n").unwrap();
        let err = deploy_package_with_mode(root, &dirs, None, true, |_stage, mode| match mode {
            CompileMode::ValidateOnly => Err("validate-only internal error".into()),
            CompileMode::Full => Err("real full compile error".into()),
        })
        .unwrap_err();
        assert!(
            err.contains("real full compile error") && !err.contains("validate-only internal error"),
            "expected full compile error, got: {err}"
        );
    }

    #[test]
    fn failed_flush_never_publishes_deploy_receipt() {
        let dir = crate::preview::PreviewDirectory::create().unwrap();
        let root = dir.path();
        let shared = root.join("shared");
        let key = "builtin/failed-flush";
        let dirs = write_minimal_package_fixture(root, &shared, key, "落盘词");

        crate::set_fail_next_sync_dir_for_test(true);
        let res = deploy_package_with_mode(root, &dirs, None, true, |stage, _| {
            mock_compile_ok(stage, b"gen1")
        });
        crate::set_fail_next_sync_dir_for_test(false);
        assert!(res.is_err(), "injected sync_dir failure must abort deploy");
        assert!(
            !runtime_build_dir(&dirs.user_data_dir).is_ok_and(|b| b.join(RECEIPT).exists()),
            "failed flush must never leave a published receipt"
        );
    }

    #[test]
    fn fs_type_ctime_classification_and_read_only_dir() {
        assert!(apple_fs_keeps_ctime("apfs"));
        assert!(apple_fs_keeps_ctime("hfs"));
        assert!(!apple_fs_keeps_ctime("msdos"));
        assert!(!apple_fs_keeps_ctime("exfat"));
        assert!(!apple_fs_keeps_ctime("smbfs"));
        assert!(!apple_fs_keeps_ctime("nfs"));

        for magic in [
            0xEF53, 0x5846_5342, 0x9123_683E, 0xF2F5_2010, 0x0102_1994, 0x2FC1_2FC1, 0xCA45_1A4E,
        ] {
            assert!(linux_fs_keeps_ctime(magic), "magic {magic:#x}");
        }
        for magic in [0x6573_5546, 0x794C_7630, 0x4D44, 0xFF53_4D42, 0x6969, 0x5AA2_A5A5] {
            assert!(!linux_fs_keeps_ctime(magic), "magic {magic:#x}");
        }

        assert!(windows_fs_keeps_ctime("NTFS"));
        assert!(windows_fs_keeps_ctime("ReFS"));
        assert!(!windows_fs_keeps_ctime("FAT32"));
        assert!(!windows_fs_keeps_ctime("exFAT"));
        assert!(!windows_fs_keeps_ctime("FUSE"));

        // On a real read-only directory on this host, dir_keeps_ctime writes no probe files
        // and still reports true on APFS/ext4/NTFS.
        let dir = crate::preview::PreviewDirectory::create().unwrap();
        let ro = dir.path().join("ro_bundled");
        fs::create_dir_all(&ro).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&ro, fs::Permissions::from_mode(0o555)).unwrap();
        }
        assert!(dir_keeps_ctime(&ro), "read-only dir on host fs must keep ctime");
        assert!(fs::read_dir(&ro).unwrap().next().is_none(), "must not create probe files");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&ro, fs::Permissions::from_mode(0o755));
        }
    }

    #[test]
    fn no_ctime_fs_ignores_and_does_not_write_deploy_caches() {
        let dir = crate::preview::PreviewDirectory::create().unwrap();
        let root = dir.path();
        let shared = root.join("shared");
        let key = "builtin/no-ctime-files-cache";
        let dirs = write_minimal_package_fixture(root, &shared, key, "原词");
        fs::create_dir_all(dirs.user_data_dir.join("lua")).unwrap();
        fs::write(dirs.user_data_dir.join("lua/helper.lua"), "return 1\n").unwrap();
        fs::write(
            dirs.user_data_dir.join("keytao.user.dict.yaml"),
            "---\nname: keytao.user\nversion: '1'\nsort: original\n...\n自造词\tzzc\n",
        )
        .unwrap();

        let targets = vec![PackageDeployTarget {
            package_key: key.into(),
            package_name: "no-ctime-files-cache".into(),
            materialize_error: None,
            staged_inputs: None,
        }];
        deploy_packages(root, &shared, None, &targets, |_| {}).unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));
        let build = runtime_build_dir(&dirs.user_data_dir).unwrap();
        let (_, matched) = check_package_receipt(root, &dirs, &build).unwrap();
        assert!(matched);

        // Poison `.keytao-package-input-files.json` so trusting it would publish a stale digest.
        let fc_path = dirs.user_data_dir.join(INPUT_FILES_CACHE);
        let mut fc: InputFilesCache = serde_json::from_slice(&fs::read(&fc_path).unwrap()).unwrap();
        let entry = fc
            .files
            .get_mut("user/keytao.user.dict.yaml")
            .expect("cached user dict entry");
        entry.sha256 = [0xAA; 32];
        fs::write(&fc_path, serde_json::to_vec(&fc).unwrap()).unwrap();

        // Trigger a deploy on a non-ctime filesystem by editing a Lua file.
        fs::write(dirs.user_data_dir.join("lua/helper.lua"), "return 2\n").unwrap();
        set_force_no_ctime_for_test(true);
        let deploy_res = deploy_package_with_mode(root, &dirs, None, true, |stage, _mode| {
            mock_compile_ok(stage, b"gen2")
        });
        let cache_path = dirs.user_data_dir.join(INPUT_CACHE);
        let _ = fs::remove_file(&cache_path);
        let _ = fs::remove_file(&fc_path);
        let build_after = runtime_build_dir(&dirs.user_data_dir).unwrap();
        let check_res = check_package_receipt(root, &dirs, &build_after);
        set_force_no_ctime_for_test(false);
        deploy_res.unwrap();
        assert!(check_res.unwrap().1);
        assert!(!cache_path.exists(), "no-ctime fs must not write INPUT_CACHE");
        assert!(!fc_path.exists(), "no-ctime fs must not write INPUT_FILES_CACHE");

        let real_inputs = input_signature_runtime(root, &dirs, file_hash).unwrap();
        let receipt: Receipt =
            serde_json::from_slice(&fs::read(build_after.join(RECEIPT)).unwrap()).unwrap();
        assert_eq!(
            receipt.package_inputs, real_inputs,
            "deploy on a non-ctime filesystem must not trust .keytao-package-input-files.json"
        );
    }

    #[test]
    fn build_dir_receipt_outputs_match_alpha4_check() {
        let dir = crate::preview::PreviewDirectory::create().unwrap();
        let root = dir.path();
        let shared = root.join("shared");
        let key = "builtin/alpha4-compat";
        let dirs = write_minimal_package_fixture(root, &shared, key, "兼容词");
        let targets = vec![PackageDeployTarget {
            package_key: key.into(),
            package_name: "alpha4-compat".into(),
            materialize_error: None,
            staged_inputs: None,
        }];
        deploy_packages(root, &shared, None, &targets, |_| {}).unwrap();

        let build = runtime_build_dir(&dirs.user_data_dir).unwrap();
        let receipt: Receipt =
            serde_json::from_slice(&fs::read(build.join(RECEIPT)).unwrap()).unwrap();
        // v4.0.0-alpha.4's `outputs(build)` excludes ONLY `RECEIPT` and `SCHEMA_RECEIPT`.
        let mut alpha4_outputs = BTreeMap::new();
        for entry in fs::read_dir(&build).unwrap() {
            let entry = entry.unwrap();
            let name = entry.file_name();
            if name == RECEIPT || name == SCHEMA_RECEIPT {
                continue;
            }
            let meta = fs::symlink_metadata(entry.path()).unwrap();
            if meta.is_file() {
                alpha4_outputs.insert(PathBuf::from(name), meta.len());
            }
        }
        assert_eq!(
            receipt.outputs, alpha4_outputs,
            "build/ must not contain untracked files that break v4.0.0-alpha.4 receipt verification"
        );
    }

    #[test]
    fn deploy_packages_surfaces_runtime_dirs_error_reason() {
        let fixture = crate::preview::PreviewDirectory::create().unwrap();
        let root = fixture.path();
        let shared = root.join("shared");
        fs::create_dir_all(&shared).unwrap();
        let targets = vec![PackageDeployTarget {
            package_key: "missing_pkg".into(),
            package_name: "Missing".into(),
            staged_inputs: None,
            materialize_error: None,
        }];
        let err = deploy_packages_with(root, &shared, None, &targets, |_| {}, |_, _| Ok(()))
            .unwrap_err();
        assert!(
            err.contains("cannot resolve runtime for missing_pkg: missing package store"),
            "{err}"
        );

        let store = root.join("scheme-packages");
        fs::create_dir_all(&store).unwrap();
        let err = deploy_packages_with(root, &shared, None, &targets, |_| {}, |_, _| Ok(()))
            .unwrap_err();
        assert!(
            err.contains("cannot resolve runtime for missing_pkg:")
                && err.contains("package files directory is missing"),
            "{err}"
        );
    }

    #[test]
    fn review3_q3_readonly_squashfs_or_erofs_must_not_be_trusted_across_app_update() {
        const SQUASHFS_MAGIC: u64 = 0x7371_7368;
        const EROFS_SUPER_MAGIC_V1: u64 = 0xE0F5_E1E2;

        // Read-only AppImage/Snap/erofs images can keep identical (dev, ino, len, mtime, ctime)
        // across two versions of the App (reproducible build timestamps + deterministic inodes),
        // and InputCache/InputFilesCache/MaterializeStatCache do not record app_version.
        assert!(
            !linux_fs_keeps_ctime(SQUASHFS_MAGIC),
            "read-only squashfs (AppImage) must not be classified as ctime-preserving across updates"
        );
        assert!(
            !linux_fs_keeps_ctime(EROFS_SUPER_MAGIC_V1),
            "read-only erofs must not be classified as ctime-preserving across updates"
        );
    }
}
