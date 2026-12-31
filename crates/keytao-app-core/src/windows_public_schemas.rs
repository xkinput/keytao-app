//! Public Rime packages for sandboxed Windows text hosts. Never source these
//! files from the user's Rime directory: it contains private learned words.

#[cfg(target_os = "windows")]
use crate::{
    addon::EASY_EN_ADDON_ID,
    Core,
};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    io::Write,
    path::{Component, Path, PathBuf},
    sync::Mutex,
};

static PUBLISH_LOCK: Mutex<()> = Mutex::new(());
const MAX_PACKAGE_BYTES: u64 = 1024 * 1024 * 1024;
#[cfg(test)]
const LIBRIME_VERSION_FILE: &str = "build/keytao-librime-version.txt";
const PUBLIC_BUILD_KEY_FILE: &str = "public-build-key.txt";
#[cfg(any(target_os = "windows", test))]
const PUBLIC_SOURCE_STATS_FILE: &str = ".public-source-stats.json";
#[cfg(any(target_os = "windows", test))]
const PUBLIC_SOURCE_STATS_VERSION: u32 = 3;
#[cfg(target_os = "windows")]
const STARTUP_PUBLIC_DEPLOY_WAIT_LIMIT: std::time::Duration = std::time::Duration::from_secs(60);
const PREBUILT_TABLES_FILE: &str = ".keytao-prebuilt-tables.json";
const LEGACY_LAYOUT_FILE: &str = ".legacy-layout.json";
const LUA_SNAPSHOTS: &str = ".keytao-package-lua";
const CURRENT_SCHEMA: &str = ".keytao-current-schema";
#[cfg(target_os = "windows")]
const PACKAGE_ENV: &str = "KEYTAO_WINDOWS_PUBLIC_PACKAGE";
#[cfg(target_os = "windows")]
const ACTIVATE_PACKAGE_ENV: &str = "KEYTAO_WINDOWS_PUBLIC_ACTIVATE";

// LSSP contains repeated patch keys outside this metadata; preserve them verbatim.
#[derive(serde::Deserialize, Default)]
struct SchemaMetadata {
    #[serde(default)]
    schema: SchemaInfo,
}

#[derive(serde::Deserialize, Default)]
struct SchemaInfo {
    #[serde(default)]
    schema_id: String,
    #[serde(default)]
    dependencies: Vec<String>,
}

pub fn public_warning(stage: &str, error: &str) -> String {
    #[cfg(target_os = "windows")]
    if let Some(root) = keytao_core::default_user_data_dir() {
        keytao_core::runtime_log::init_for_engine(&root);
    }
    tracing::warn!(
        stage,
        error = error,
        "Windows public schemas were not updated"
    );
    keytao_core::rt_log!(
        keytao_core::runtime_log::Level::Info,
        "rime",
        "public_schema_warning",
        stage = stage,
        msg = error,
        details = public_error_details(error)
    );
    format!("{stage}：{error}")
}

fn public_error_details(error: &str) -> Vec<String> {
    let error = dirs::home_dir()
        .filter(|home| !home.as_os_str().is_empty())
        .map(|home| error.replace(home.to_string_lossy().as_ref(), "<user>"))
        .unwrap_or_else(|| error.to_owned());
    error
        .chars()
        .collect::<Vec<_>>()
        .chunks(128)
        .map(|chunk| chunk.iter().collect())
        .collect()
}

#[derive(Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
struct GenerationPointers {
    current: Option<String>,
    pending: Option<String>,
}

#[derive(serde::Serialize, serde::Deserialize)]
pub(crate) struct PublicSchemaCheckpoint {
    root: PathBuf,
    previous: GenerationPointers,
}

#[cfg(all(target_os = "windows", test))]
pub(crate) fn checkpoint(backup: &Path) -> Result<PublicSchemaCheckpoint, String> {
    let _engine_guard = crate::ime_status::windows::WindowsImeEngineInitGuard::acquire()?;
    let _guard = PUBLISH_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    checkpoint_at(public_root()?, backup)
}

#[cfg(test)]
pub(crate) fn checkpoint_at(
    root: PathBuf,
    backup: &Path,
) -> Result<PublicSchemaCheckpoint, String> {
    let previous = GenerationPointers::read(&root)?;
    std::fs::create_dir_all(backup).map_err(|error| error.to_string())?;
    for generation in previous.generations() {
        if !backup.join(generation).exists() {
            link_snapshot(&root.join(generation), &backup.join(generation))?;
        }
    }
    Ok(PublicSchemaCheckpoint { root, previous })
}

impl PublicSchemaCheckpoint {
    pub(crate) fn restore(&self, backup: &Path) -> Result<(), String> {
        #[cfg(target_os = "windows")]
        let _engine_guard = crate::ime_status::windows::WindowsImeEngineInitGuard::acquire()?;
        let _guard = PUBLISH_LOCK
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        std::fs::create_dir_all(&self.root).map_err(|error| error.to_string())?;
        #[cfg(target_os = "windows")]
        grant_appcontainer_read(&self.root, false)?;
        for generation in self.previous.generations() {
            if !valid_generation(generation) {
                return Err("invalid public schema checkpoint identifier".into());
            }
            if !self.root.join(generation).exists() {
                let stage = tempfile::Builder::new()
                    .prefix(".restore-")
                    .tempdir_in(&self.root)
                    .map_err(|error| error.to_string())?;
                link_snapshot(&backup.join(generation), &stage.path().join(generation))?;
                std::fs::rename(stage.path().join(generation), self.root.join(generation))
                    .map_err(|error| error.to_string())?;
                #[cfg(target_os = "windows")]
                grant_appcontainer_read(&self.root.join(generation), true)?;
            }
        }
        self.previous.write(&self.root)?;
        prune_snapshots(&self.root);
        Ok(())
    }
}

impl GenerationPointers {
    fn read(root: &Path) -> Result<Self, String> {
        Ok(Self {
            current: read_generation_pointer(root, "current.txt")?,
            pending: read_generation_pointer(root, "pending.txt")?,
        })
    }

    fn write(&self, root: &Path) -> Result<(), String> {
        for (name, generation) in [
            ("current.txt", &self.current),
            ("pending.txt", &self.pending),
        ] {
            if read_generation_pointer(root, name)?.as_ref() == generation.as_ref() {
                continue;
            }
            match generation {
                Some(generation) => {
                    crate::scheme_files::write_file_atomic(&root.join(name), generation.as_bytes())
                        .map_err(|error| format!("write public schema {name}: {error}"))?
                }
                None => match std::fs::remove_file(root.join(name)) {
                    Ok(()) => {}
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                    Err(error) => return Err(format!("remove public schema {name}: {error}")),
                },
            }
        }
        Ok(())
    }

    fn generations(&self) -> impl Iterator<Item = &String> {
        self.current.iter().chain(self.pending.iter())
    }

    #[cfg(any(target_os = "windows", test))]
    fn only_legacy(&self, root: &Path) -> Result<Self, String> {
        let legacy_generation = |generation: &Option<String>| {
            let Some(generation) = generation else {
                return Ok(None);
            };
            let snapshot = root.join(generation);
            if !std::fs::symlink_metadata(&snapshot).is_ok_and(|metadata| metadata.is_dir()) {
                return Err("public schema snapshot is missing or invalid".to_owned());
            }
            match std::fs::symlink_metadata(
                snapshot.join(keytao_core::RuntimeDirs::PUBLIC_PACKAGE_FILE),
            ) {
                Ok(_) => Ok(None),
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                    Ok(Some(generation.clone()))
                }
                Err(error) => Err(error.to_string()),
            }
        };
        Ok(Self {
            current: legacy_generation(&self.current)?,
            pending: legacy_generation(&self.pending)?,
        })
    }
}

fn read_legacy_layout(root: &Path) -> Result<Option<GenerationPointers>, String> {
    let path = root.join(LEGACY_LAYOUT_FILE);
    match std::fs::symlink_metadata(&path) {
        Ok(metadata) if metadata.is_file() => {}
        Ok(_) => return Err("invalid legacy public schema pointer file".into()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.to_string()),
    }
    let bytes = std::fs::read(path).map_err(|error| error.to_string())?;
    let pointers: GenerationPointers =
        serde_json::from_slice(&bytes).map_err(|error| error.to_string())?;
    if pointers.generations().any(|value| !valid_generation(value)) {
        return Err("invalid legacy public schema snapshot identifier".into());
    }
    Ok(Some(pointers))
}

#[cfg(any(target_os = "windows", test))]
fn pin_legacy_layout(root: &Path, previous: &GenerationPointers) -> Result<(), String> {
    let pinned = read_legacy_layout(root)?;
    let legacy = previous.only_legacy(root)?;
    if pinned.as_ref() == Some(&legacy) || (pinned.is_some() && &legacy != previous) {
        return Ok(());
    }
    let bytes = serde_json::to_vec(&legacy).map_err(|error| error.to_string())?;
    crate::scheme_files::write_file_atomic(&root.join(LEGACY_LAYOUT_FILE), &bytes)
        .map_err(|error| error.to_string())
}


fn link_snapshot(source: &Path, target: &Path) -> Result<(), String> {
    if std::fs::symlink_metadata(source)
        .map_err(|error| error.to_string())?
        .file_type()
        .is_symlink()
    {
        return Err("symbolic link in public schema snapshot".into());
    }
    std::fs::create_dir(target).map_err(|error| error.to_string())?;
    for entry in std::fs::read_dir(source).map_err(|error| error.to_string())? {
        let entry = entry.map_err(|error| error.to_string())?;
        let kind = entry.file_type().map_err(|error| error.to_string())?;
        let output = target.join(entry.file_name());
        if kind.is_dir() {
            link_snapshot(&entry.path(), &output)?;
        } else if kind.is_file() {
            // Redirected app data can put the durable transaction on a different volume.
            std::fs::hard_link(entry.path(), &output)
                .or_else(|_| std::fs::copy(entry.path(), output).map(|_| ()))
                .map_err(|error| error.to_string())?;
        } else {
            return Err("unsupported file in public schema snapshot".into());
        }
    }
    Ok(())
}

/// Run only in the short-lived deployment child, using public sources exclusively.
pub fn deploy_and_publish() -> Result<(), String> {
    #[cfg(target_os = "windows")]
    let _engine_guard = crate::ime_status::windows::WindowsImeEngineInitGuard::acquire()?;
    let _guard = PUBLISH_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let version =
        keytao_core::librime_runtime_version().ok_or("无法读取 librime 版本，需要重新部署")?;
    let shared = keytao_core::default_shared_data_dir();
    let deploy = |stage: &Path| {
        keytao_core::deploy_for_process(
            stage.to_string_lossy().into_owned(),
            shared.clone(),
            keytao_core::DeployProcess::PublicDeploy,
        )
    };
    let root = public_root()?;
    #[cfg(target_os = "windows")]
    if let Ok(key) = std::env::var(PACKAGE_ENV) {
        let activate = std::env::var(ACTIVATE_PACKAGE_ENV).as_deref() == Ok("1");
        return deploy_isolated_public_package(
            &root, &key, &version, Path::new(&shared), activate, deploy,
        );
    }
    deploy_and_publish_at(&root, &version, Path::new(&shared), true, deploy)
}

#[cfg(any(target_os = "windows", test))]
#[derive(serde::Deserialize, serde::Serialize)]
struct PublicSourceStats {
    version: u32,
    recorded_at: i64,
    librime_version: String,
    app_version: String,
    shared_path: String,
    stats_digest: [u8; 32],
    generation: String,
    #[serde(default)]
    build_outputs: BTreeMap<String, u64>,
}

#[cfg(any(target_os = "windows", test))]
fn collect_public_build_outputs(root: &Path, generation: &str) -> Option<BTreeMap<String, u64>> {
    let snapshot = root.join(generation);
    let build_dir = keytao_core::RuntimeDirs::flat(&snapshot, &snapshot).staging_dir;
    let mut out = BTreeMap::new();
    for entry in std::fs::read_dir(&build_dir).ok()? {
        let entry = entry.ok()?;
        let meta = std::fs::symlink_metadata(entry.path()).ok()?;
        if !meta.is_file() || meta.len() == 0 {
            return None;
        }
        let name = entry.file_name().to_str()?.to_owned();
        out.insert(name, meta.len());
    }
    (!out.is_empty()).then_some(out)
}

#[cfg(any(target_os = "windows", test))]
fn current_unix_secs() -> Option<i64> {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()
        .and_then(|d| i64::try_from(d.as_secs()).ok())
}

#[cfg(any(target_os = "windows", test))]
fn collect_cacheable_dir_stats(
    root: &Path,
    cutoff: i64,
) -> Option<BTreeMap<String, keytao_core::isolated_deploy::InputStat>> {
    fn visit(
        base: &Path,
        dir: &Path,
        cutoff: i64,
        out: &mut BTreeMap<String, keytao_core::isolated_deploy::InputStat>,
    ) -> Option<()> {
        for entry in std::fs::read_dir(dir).ok()? {
            let entry = entry.ok()?;
            let (kind, path) = (entry.file_type().ok()?, entry.path());
            if kind.is_dir() {
                if crate::package_fs::is_link(&std::fs::symlink_metadata(&path).ok()?) {
                    return None;
                }
                visit(base, &path, cutoff, out)?;
            } else if kind.is_file() {
                let (stat, true) =
                    keytao_core::isolated_deploy::input_stat_for_cache(&path, Some(cutoff)).ok()?
                else {
                    return None;
                };
                out.insert(path.strip_prefix(base).ok()?.to_string_lossy().replace('\\', "/"), stat);
            } else {
                return None;
            }
        }
        Some(())
    }
    let mut map = BTreeMap::new();
    if !root.as_os_str().is_empty() && root.is_dir() {
        visit(root, root, cutoff, &mut map)?;
    }
    Some(map)
}

#[cfg(any(target_os = "windows", test))]
fn hash_optional_package_json(hash: &mut Sha256, dir: &Path, cutoff: i64) -> Option<()> {
    let Some(meta_path) = dir.parent().map(|p| p.join("package.json")) else {
        hash.update([0]);
        return Some(());
    };
    match std::fs::symlink_metadata(&meta_path) {
        Ok(meta) if meta.is_file() => {
            let (stat, true) =
                keytao_core::isolated_deploy::input_stat_for_cache(&meta_path, Some(cutoff)).ok()?
            else {
                return None;
            };
            hash.update([1]);
            hash.update(serde_json::to_vec(&stat).ok()?);
        }
        Ok(_) => return None,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => hash.update([0]),
        Err(_) => return None,
    }
    Some(())
}

#[cfg(any(target_os = "windows", test))]
fn compute_public_source_stats_digest(
    package_dir: &Path,
    english_dir: Option<&Path>,
    shared_dir: &Path,
) -> Option<[u8; 32]> {
    let ctime_ok = |d: &Path| d.as_os_str().is_empty() || !d.is_dir() || keytao_core::isolated_deploy::dir_keeps_ctime(d);
    if !keytao_core::isolated_deploy::dir_keeps_ctime(package_dir)
        || !english_dir.is_none_or(ctime_ok)
        || !ctime_ok(shared_dir)
    {
        return None;
    }
    let cutoff = keytao_core::isolated_deploy::input_stat_cutoff_secs()?;
    let pkg = collect_cacheable_dir_stats(package_dir, cutoff)?;
    let eng = match english_dir { Some(d) => Some(collect_cacheable_dir_stats(d, cutoff)?), None => None };
    let shared = collect_cacheable_dir_stats(shared_dir, cutoff)?;
    let mut hash = Sha256::new();
    hash.update(b"keytao-windows-public-source-stats/v2\0");
    hash.update(serde_json::to_vec(&pkg).ok()?);
    hash_optional_package_json(&mut hash, package_dir, cutoff)?;
    hash.update([0]);
    hash.update(serde_json::to_vec(&eng).ok()?);
    if let Some(dir) = english_dir { hash_optional_package_json(&mut hash, dir, cutoff)?; } else { hash.update([0]); }
    hash.update([0]);
    hash.update(serde_json::to_vec(&shared).ok()?);
    Some(hash.finalize().into())
}

#[cfg(any(target_os = "windows", test))]
#[allow(clippy::too_many_arguments)]
fn public_cache_up_to_date_fast(
    root: &Path, cache: &Path, package_dir: &Path, english_dir: Option<&Path>, shared_dir: &Path,
    librime_version: &str, app_version: &str, key: &str, require_activated: bool,
) -> bool {
    let (Some(now), Ok(bytes)) = (current_unix_secs(), std::fs::read(cache.join(PUBLIC_SOURCE_STATS_FILE))) else {
        return false;
    };
    let Ok(recorded) = serde_json::from_slice::<PublicSourceStats>(&bytes) else { return false };
    if recorded.version != PUBLIC_SOURCE_STATS_VERSION
        || recorded.recorded_at <= 0
        || now < recorded.recorded_at
        || recorded.librime_version != librime_version.trim()
        || recorded.app_version != app_version
        || recorded.shared_path != shared_dir.to_string_lossy()
        || compute_public_source_stats_digest(package_dir, english_dir, shared_dir) != Some(recorded.stats_digest)
    {
        return false;
    }
    let Ok(Some(cache_gen)) = read_generation_pointer(cache, "current.txt") else { return false };
    if cache_gen != recorded.generation
        || !compiled_generation(cache, &cache_gen).unwrap_or(false)
        || collect_public_build_outputs(cache, &cache_gen).as_ref() != Some(&recorded.build_outputs)
    {
        return false;
    }
    !require_activated
        || (read_generation_pointer(root, "current.txt").ok().flatten().as_deref() == Some(cache_gen.as_str())
            && has_compiled_package_at(root, key).unwrap_or(false)
            && collect_public_build_outputs(root, &cache_gen).as_ref() == Some(&recorded.build_outputs))
}

#[cfg(any(target_os = "windows", test))]
#[allow(clippy::too_many_arguments)]
fn write_public_source_stats(
    cache: &Path, package_dir: &Path, english_dir: Option<&Path>, shared_dir: &Path,
    librime_version: &str, app_version: &str, expected_digest: Option<[u8; 32]>,
) {
    let (Some(expected), Some(recorded_at)) = (expected_digest, current_unix_secs()) else { return };
    let Some(stats_digest) = compute_public_source_stats_digest(package_dir, english_dir, shared_dir)
        .filter(|d| *d == expected)
    else { return };
    let Ok(Some(generation)) = read_generation_pointer(cache, "current.txt") else { return };
    let Some(build_outputs) = collect_public_build_outputs(cache, &generation) else { return };
    let data = PublicSourceStats {
        version: PUBLIC_SOURCE_STATS_VERSION, recorded_at,
        librime_version: librime_version.trim().to_owned(), app_version: app_version.to_owned(),
        shared_path: shared_dir.to_string_lossy().into_owned(), stats_digest, generation, build_outputs,
    };
    if let Ok(bytes) = serde_json::to_vec(&data) {
        let _ = crate::scheme_files::write_file_atomic(&cache.join(PUBLIC_SOURCE_STATS_FILE), &bytes);
    }
}

#[cfg(any(target_os = "windows", test))]
fn public_deploy_lock_path(root: &Path, key: &str) -> PathBuf {
    root.join(format!(".public-deploy-{:x}.lock", Sha256::digest(key)))
}

#[cfg(any(target_os = "windows", test))]
fn open_lock_file(path: &Path) -> Result<std::fs::File, String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    std::fs::File::options().read(true).write(true).create(true).truncate(false).open(path)
        .map_err(|e| format!("open public deploy lock {}: {e}", path.display()))
}

#[cfg(any(target_os = "windows", test))]
fn wait_for_lock(file: &std::fs::File, timeout: std::time::Duration) -> std::io::Result<bool> {
    let deadline = std::time::Instant::now() + timeout;
    loop {
        match keytao_core::lock_file(file, false) {
            Ok(()) => return Ok(true),
            Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => {
                let remaining = deadline.saturating_duration_since(std::time::Instant::now());
                if remaining.is_zero() { return Ok(false); }
                std::thread::sleep(remaining.min(std::time::Duration::from_millis(50)));
            }
            Err(err) => return Err(err),
        }
    }
}

#[cfg(target_os = "windows")]
fn acquire_public_worker_lock(root: &Path, key: &str) -> Result<std::fs::File, String> {
    let file = open_lock_file(&public_deploy_lock_path(root, key))?;
    wait_for_lock(&file, std::time::Duration::from_secs(600))
        .map_err(|e| format!("acquire public deploy worker lock: {e}"))?
        .then_some(file)
        .ok_or_else(|| "timed out acquiring public deploy worker lock".into())
}

#[cfg(any(target_os = "windows", test))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SingleflightOutcome { Completed, TimedOut }

#[cfg(any(target_os = "windows", test))]
fn singleflight_public_deploy(
    root: &Path, key: &str, wait_limit: std::time::Duration,
    mut is_up_to_date: impl FnMut() -> bool,
    mut try_activate_cached: impl FnMut() -> Result<bool, String>,
    mut run_worker: impl FnMut(&Path) -> Result<(), String>,
) -> Result<SingleflightOutcome, String> {
    if is_up_to_date() || (try_activate_cached()? && is_up_to_date()) {
        return Ok(SingleflightOutcome::Completed);
    }
    let lock_path = public_deploy_lock_path(root, key);
    let deadline = std::time::Instant::now() + wait_limit;
    for attempt in 0..3 {
        let file = open_lock_file(&lock_path)?;
        match keytao_core::lock_file(&file, false) {
            Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => {
                let remaining = deadline.saturating_duration_since(std::time::Instant::now());
                if !wait_for_lock(&file, remaining).map_err(|e| format!("join running public deployment: {e}"))? {
                    return Ok(SingleflightOutcome::TimedOut);
                }
                drop(file);
                if is_up_to_date() || (try_activate_cached()? && is_up_to_date()) {
                    return Ok(SingleflightOutcome::Completed);
                }
                if attempt == 2 { break; }
            }
            Ok(()) => {
                drop(file);
                run_worker(&lock_path)?;
                return Ok(SingleflightOutcome::Completed);
            }
            Err(err) => return Err(format!("probe public deploy lock: {err}")),
        }
    }
    Err("public schema deployment did not produce a ready build".into())
}

#[cfg(target_os = "windows")]
pub(crate) fn is_isolated_public_package_up_to_date(key: &str, require_activated: bool) -> bool {
    let (Ok(root), Some(control_root), Some(version)) = (
        public_root(), keytao_core::default_user_data_dir(), keytao_core::librime_runtime_version(),
    ) else { return false };
    let shared_str = keytao_core::default_shared_data_dir();
    let shared = Path::new(&shared_str);
    let Some(dirs) = keytao_core::RuntimeDirs::for_package(&control_root, shared, key) else { return false };
    let english_dir = (key != EASY_EN_ADDON_ID)
        .then(|| keytao_core::RuntimeDirs::for_package(&control_root, shared, EASY_EN_ADDON_ID).map(|e| e.shared_data_dir))
        .flatten();
    public_cache_up_to_date_fast(
        &root, &isolated_public_cache(&root, key), &dirs.shared_data_dir, english_dir.as_deref(),
        shared, &version, env!("CARGO_PKG_VERSION"), key, require_activated,
    )
}

#[cfg(target_os = "windows")]
pub(crate) fn all_public_packages_up_to_date(
    control_root: &Path,
    targets: &[keytao_core::isolated_deploy::PackageDeployTarget],
) -> bool {
    if !is_default_user_root(control_root) {
        return true;
    }
    let active = keytao_core::RuntimeDirs::active_package_key(control_root);
    targets.iter().all(|target| {
        let require_active = active.as_deref() == Some(target.package_key.as_str());
        is_isolated_public_package_up_to_date(&target.package_key, require_active)
    })
}

#[cfg(target_os = "windows")]
fn publish_isolated_package_with_limit(
    key: &str,
    activate: bool,
    wait_limit: std::time::Duration,
) -> Result<SingleflightOutcome, String> {
    let root = public_root()?;
    singleflight_public_deploy(
        &root,
        key,
        wait_limit,
        || is_isolated_public_package_up_to_date(key, activate),
        || {
            if activate && is_isolated_public_package_up_to_date(key, false) {
                activate_cached_isolated_package(key)?;
                Ok(true)
            } else {
                Ok(false)
            }
        },
        |_lock_path| {
            let exe = crate::ime_status::windows::windows_server_executable()?;
            let mut command = std::process::Command::new(exe);
            command.env(PACKAGE_ENV, key);
            command.env(ACTIVATE_PACKAGE_ENV, if activate { "1" } else { "0" });
            keytao_core::deploy_child::run_deploy_child_command_with_subcommand(
                &mut command,
                "--deploy-public",
                std::time::Duration::from_secs(600),
                |_| {},
            )
        },
    )
}

#[cfg(target_os = "windows")]
pub(crate) fn publish_isolated_package(key: &str, activate: bool) -> Result<(), String> {
    match publish_isolated_package_with_limit(key, activate, std::time::Duration::from_secs(600))? {
        SingleflightOutcome::Completed => Ok(()),
        SingleflightOutcome::TimedOut => Err("timed out waiting for public schema deployment".into()),
    }
}

#[cfg(target_os = "windows")]
fn deploy_isolated_public_package(
    root: &Path,
    key: &str,
    version: &str,
    shared: &Path,
    activate: bool,
    deploy: impl FnOnce(&Path) -> Result<(), String>,
) -> Result<(), String> {
    use keytao_core::RuntimeDirs;

    // Claim the cross-process worker lock immediately so any second App launch joins
    // this worker instead of spawning a competing `--deploy-public` child.
    let _worker_lock = acquire_public_worker_lock(root, key)?;
    let control_root =
        keytao_core::default_user_data_dir().ok_or("cannot determine Rime directory")?;
    let dirs = RuntimeDirs::resolve_for_package(&control_root, shared, key)
        .map_err(|reason| format!("unknown public package {key}: {reason}"))?;
    let english_dir = (key != EASY_EN_ADDON_ID)
        .then(|| {
            RuntimeDirs::for_package(&control_root, shared, EASY_EN_ADDON_ID)
                .map(|e| e.shared_data_dir)
        })
        .flatten();
    let cache = isolated_public_cache(root, key);
    if public_cache_up_to_date_fast(
        root,
        &cache,
        &dirs.shared_data_dir,
        english_dir.as_deref(),
        shared,
        version,
        env!("CARGO_PKG_VERSION"),
        key,
        false,
    ) {
        if activate {
            activate_isolated_snapshot(root, &control_root, key)?;
        }
        return Ok(());
    }
    let pre_digest = compute_public_source_stats_digest(
        &dirs.shared_data_dir,
        english_dir.as_deref(),
        shared,
    );
    // Generate from package source only. The desktop build may contain private custom dictionaries.
    let mut sources = public_activation_files(
        BTreeMap::new(),
        Some(&dirs.shared_data_dir),
        None,
        &BTreeMap::new(),
        None,
    )?;
    if key == crate::wanxiang::SCHEMA_ID
        && let Some(schema) = sources.get_mut(Path::new("wanxiang.schema.yaml"))
    {
        *schema = crate::wanxiang::grammar_schema(
            std::str::from_utf8(schema).map_err(|error| error.to_string())?,
            false,
        )
        .into_bytes();
    }
    if key != EASY_EN_ADDON_ID
        && let Some(english) = RuntimeDirs::for_package(&control_root, shared, EASY_EN_ADDON_ID)
    {
        crate::addon_store::validate_directory(
            english
                .shared_data_dir
                .parent()
                .ok_or("Invalid Easy English package directory")?,
            EASY_EN_ADDON_ID,
        )
        .map_err(|error| error.to_string())?;
        let overlay = package_directory_files(&english.shared_data_dir)?
            .into_iter()
            .map(|(path, bytes)| {
                let bytes = sources.get(&path).cloned().unwrap_or(bytes);
                (path, bytes)
            })
            .collect::<Vec<_>>();
        merge_public_files(&mut sources, &overlay)?;
    }
    sources.insert(RuntimeDirs::PUBLIC_PACKAGE_FILE.into(), key.as_bytes().to_vec());
    let cached = read_snapshot(&cache)?;
    if !cached
        .iter()
        .filter(|(path, _)| compilation_inputs(path))
        .eq(sources.iter().filter(|(path, _)| compilation_inputs(path)))
    {
        store_snapshot(&cache, &sources, false)?;
    }
    deploy_and_publish_at(&cache, version, shared, false, deploy)?;
    write_public_source_stats(
        &cache,
        &dirs.shared_data_dir,
        english_dir.as_deref(),
        shared,
        version,
        env!("CARGO_PKG_VERSION"),
        pre_digest,
    );
    if activate {
        activate_isolated_snapshot(root, &control_root, key)?;
    }
    Ok(())
}

#[cfg(target_os = "windows")]
fn isolated_public_cache(root: &Path, key: &str) -> PathBuf {
    root.join(".package-cache")
        .join(format!("{:x}", Sha256::digest(key)))
}

#[cfg(target_os = "windows")]
pub(crate) fn remove_isolated_package_cache(key: &str) {
    let _guard = PUBLISH_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    if let Ok(root) = public_root() {
        let cache = isolated_public_cache(&root, key);
        if cache.exists() {
            let _ = std::fs::remove_dir_all(cache);
        }
    }
}

#[cfg(target_os = "windows")]
pub(crate) fn activate_cached_isolated_package(key: &str) -> Result<(), String> {
    let _engine_guard = crate::ime_status::windows::WindowsImeEngineInitGuard::acquire()?;
    let _guard = PUBLISH_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let control_root =
        keytao_core::default_user_data_dir().ok_or("cannot determine Rime directory")?;
    activate_isolated_snapshot(&public_root()?, &control_root, key)
}

#[cfg(target_os = "windows")]
fn activate_isolated_snapshot(root: &Path, control_root: &Path, key: &str) -> Result<(), String> {
    use keytao_core::RuntimeDirs;

    if RuntimeDirs::active_package_key(control_root).as_deref() != Some(key) {
        return Ok(());
    }
    let cache = isolated_public_cache(root, key);
    let generation = read_generation_pointer(&cache, "current.txt")?
        .ok_or("public package build is missing")?;
    if !compiled_generation(&cache, &generation)? {
        return Err("public package build is missing".into());
    }
    grant_appcontainer_read(root, false)?;
    let target = root.join(&generation);
    if !compiled_generation(root, &generation)? {
        let stage = tempfile::tempdir_in(root).map_err(|error| error.to_string())?;
        let linked = stage.path().join(&generation);
        link_snapshot(&cache.join(&generation), &linked)?;
        grant_appcontainer_read(&linked, true)?;
        std::fs::rename(linked, target).map_err(|error| error.to_string())?;
    }
    let previous = GenerationPointers::read(root)?;
    let next = GenerationPointers {
        current: Some(generation),
        pending: None,
    };
    if RuntimeDirs::active_package_key(control_root).as_deref() != Some(key) {
        return Ok(());
    }
    pin_legacy_layout(root, &previous)?;
    if let Err(error) = next.write(root) {
        previous
            .write(root)
            .map_err(|rollback| format!("{error}; restore public schema pointers: {rollback}"))?;
        return Err(error);
    }
    prune_snapshots(root);
    Ok(())
}

fn shared_data_hash(root: &Path) -> Result<String, String> {
    fn collect(
        root: &Path,
        dir: &Path,
        files: &mut BTreeMap<PathBuf, Vec<u8>>,
    ) -> Result<(), String> {
        for entry in std::fs::read_dir(dir).map_err(|error| error.to_string())? {
            let entry = entry.map_err(|error| error.to_string())?;
            let kind = entry.file_type().map_err(|error| error.to_string())?;
            if kind.is_dir() {
                collect(root, &entry.path(), files)?;
            } else if kind.is_file() {
                let file = std::fs::File::open(entry.path()).map_err(|error| error.to_string())?;
                let hash =
                    crate::packages::sha256_reader(file).map_err(|error| error.to_string())?;
                files.insert(
                    entry.path().strip_prefix(root).unwrap().into(),
                    hash.into_bytes(),
                );
            } else {
                return Err("unsupported file in shared Rime data".into());
            }
        }
        Ok(())
    }
    let mut files = BTreeMap::new();
    if !root.as_os_str().is_empty() {
        collect(root, root, &mut files)?;
    }
    Ok(snapshot_hash(files.iter()))
}

fn public_build_key(
    files: &BTreeMap<PathBuf, Vec<u8>>,
    version: &str,
    shared: &Path,
    app_version: &str,
) -> Result<String, String> {
    let selected: BTreeSet<_> = files
        .get(Path::new("default.custom.yaml"))
        .or_else(|| files.get(Path::new("default.yaml")))
        .map(|content| std::str::from_utf8(content).map(crate::scheme_files::parse_schema_list))
        .transpose()
        .map_err(|error| error.to_string())?
        .unwrap_or_default()
        .into_iter()
        .collect();
    let inputs = serde_json::to_vec(&(
        2,
        snapshot_hash(files.iter().filter(|(path, _)| !path.starts_with("build"))),
        version.trim(),
        shared.to_string_lossy(),
        shared_data_hash(shared)?,
        app_version,
        selected,
    ))
    .map_err(|error| error.to_string())?;
    Ok(format!("{:x}", Sha256::digest(inputs)))
}

fn prebuilt_table_paths(files: &BTreeMap<PathBuf, Vec<u8>>) -> BTreeSet<PathBuf> {
    let Some(bytes) = files.get(Path::new(PREBUILT_TABLES_FILE)) else {
        return BTreeSet::new();
    };
    let Ok(entries) = serde_json::from_slice::<BTreeMap<String, String>>(bytes) else {
        return BTreeSet::new();
    };
    entries
        .into_keys()
        .filter_map(|raw| {
            let path = checked_relative(Path::new(&raw)).ok()?;
            let normalized = path.to_string_lossy().replace('\\', "/");
            let lower = normalized.to_ascii_lowercase();
            let name = lower.strip_prefix("build/")?;
            (!name.contains('/') && name.ends_with(".bin")).then_some(path)
        })
        .collect()
}

fn deploy_and_publish_at(
    root: &Path,
    version: &str,
    shared: &Path,
    grant_access: bool,
    deploy: impl FnOnce(&Path) -> Result<(), String>,
) -> Result<(), String> {
    let mut files = read_snapshot(root).map_err(|error| format!("read-snapshot: {error}"))?;
    if !files.keys().any(|path| {
        path.components().count() == 1 && path.to_string_lossy().ends_with(".schema.yaml")
    }) {
        return Ok(());
    }
    let key = public_build_key(&files, version, shared, env!("CARGO_PKG_VERSION"))
        .inspect_err(|error| tracing::warn!(%error, "Public build cache is unavailable"))
        .ok();
    let pointers = GenerationPointers::read(root)?;
    let receipt = root.join(PUBLIC_BUILD_KEY_FILE);
    if let (Some(key), Some(current), None) = (&key, &pointers.current, &pointers.pending) {
        if compiled_generation(root, current)?
            && snapshot_hash(files.iter()) == *current
            && std::fs::read_to_string(&receipt).ok().as_deref()
                == Some(format!("{current}\n{key}").as_str())
        {
            return Ok(());
        }
    }
    // A failed attempt must not leave an earlier success eligible for reuse.
    match std::fs::remove_file(&receipt) {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(format!("invalidate-public-build-key: {error}")),
    }
    let prebuilt = prebuilt_table_paths(&files);
    files.retain(|path, _| !path.starts_with("build") || prebuilt.contains(path));
    // The stage never receives desktop sources, customizations, or learned words.
    let stage = tempfile::tempdir().map_err(|error| format!("create-stage: {error}"))?;
    for (path, content) in &files {
        let output = stage.path().join(path);
        std::fs::create_dir_all(output.parent().unwrap())
            .map_err(|error| format!("stage-source {}: {error}", path.display()))?;
        let mut file = std::fs::File::create(output)
            .map_err(|error| format!("stage-source {}: {error}", path.display()))?;
        file.write_all(content)
            .map_err(|error| format!("stage-source {}: {error}", path.display()))?;
        // librime embeds source mtimes; fresh stages must produce the same build bytes.
        file.set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(1))
            .map_err(|error| format!("stage-source {}: {error}", path.display()))?;
    }
    keytao_core::rebase_active_scheme_manifest(stage.path())?;
    trim_missing_dependencies(stage.path())
        .map_err(|error| format!("prepare-dependencies: {error}"))?;
    ensure_imported_user_dict_stubs(stage.path())
        .map_err(|error| format!("prepare-user-dicts: {error}"))?;
    deploy(stage.path()).map_err(|error| format!("compile: {error}"))?;
    let complete = keytao_core::deployment_warning(stage.path()).is_none();
    let build = keytao_core::RuntimeDirs::resolve(stage.path(), shared)?.staging_dir;
    let mut compiled = BTreeMap::new();
    let snapshot_build = public_staging_dir();
    read_snapshot_files(&build, &build, &snapshot_build, &mut compiled)
        .map_err(|error| format!("collect-artifacts: {error}"))?;
    if !compiled
        .keys()
        .any(|path| path.to_string_lossy().ends_with(".schema.yaml"))
    {
        return Err("collect-artifacts: 公共方案缺少编译产物，需要重新部署".into());
    }
    files.extend(compiled);
    files.insert(
        snapshot_build.join("keytao-librime-version.txt"),
        version.trim().as_bytes().to_vec(),
    );
    store_snapshot(root, &files, grant_access).map_err(|error| format!("publish: {error}"))?;
    if let Some(key) = key.filter(|key| {
        complete
            && public_build_key(&files, version, shared, env!("CARGO_PKG_VERSION"))
                .ok()
                .as_ref()
                == Some(key)
    }) {
        let generation = snapshot_hash(files.iter());
        if let Err(error) = crate::scheme_files::write_file_atomic(
            &receipt,
            format!("{generation}\n{key}").as_bytes(),
        ) {
            tracing::warn!(%error, "Could not cache successful public build");
        }
    }
    Ok(())
}

fn trim_missing_dependencies(stage: &Path) -> Result<(), String> {
    for entry in std::fs::read_dir(stage).map_err(|error| error.to_string())? {
        let path = entry.map_err(|error| error.to_string())?.path();
        if !path.to_string_lossy().ends_with(".schema.yaml") {
            continue;
        }
        let content = std::fs::read(&path).map_err(|error| error.to_string())?;
        let metadata: SchemaMetadata = serde_yaml::from_slice(&content)
            .map_err(|error| format!("{}: {error}", path.display()))?;
        for dependency in &metadata.schema.dependencies {
            checked_relative(Path::new(&format!("{dependency}.schema.yaml")))?;
        }
        if metadata
            .schema
            .dependencies
            .iter()
            .all(|id| stage.join(format!("{id}.schema.yaml")).is_file())
        {
            continue;
        }
        let mut schema: serde_yaml::Value = serde_yaml::from_slice(&content)
            .map_err(|error| format!("{}: {error}", path.display()))?;
        let Some(dependencies) = schema
            .get_mut("schema")
            .and_then(|schema| schema.get_mut("dependencies"))
            .and_then(serde_yaml::Value::as_sequence_mut)
        else {
            continue;
        };
        for dependency in dependencies.iter().filter_map(serde_yaml::Value::as_str) {
            checked_relative(Path::new(&format!("{dependency}.schema.yaml")))?;
        }
        let before = dependencies.len();
        dependencies.retain(|dependency| {
            dependency
                .as_str()
                .is_none_or(|id| stage.join(format!("{id}.schema.yaml")).is_file())
        });
        if before != dependencies.len() {
            // Only the isolated public build may omit dependencies absent from its package.
            std::fs::write(
                &path,
                serde_yaml::to_string(&schema).map_err(|error| error.to_string())?,
            )
            .map_err(|error| error.to_string())?;
            std::fs::OpenOptions::new()
                .write(true)
                .open(&path)
                .and_then(|file| {
                    file.set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(1))
                })
                .map_err(|error| error.to_string())?;
        }
    }
    Ok(())
}

fn ensure_imported_user_dict_stubs(stage: &Path) -> Result<(), String> {
    let mut missing_tables = BTreeSet::new();
    for entry in std::fs::read_dir(stage).map_err(|error| error.to_string())? {
        let path = entry.map_err(|error| error.to_string())?.path();
        if !path.to_string_lossy().ends_with(".dict.yaml") {
            continue;
        }
        let Ok(content) = std::fs::read_to_string(&path) else {
            continue;
        };
        let normalized = content.replace("\r\n", "\n");
        let header_text = normalized
            .split_once("\n...\n")
            .map_or(normalized.as_str(), |(head, _)| head);
        let Ok(header) = serde_yaml::from_str::<serde_yaml::Value>(header_text) else {
            continue;
        };
        if let Some(imports) = header
            .get("import_tables")
            .and_then(serde_yaml::Value::as_sequence)
        {
            for table in imports.iter().filter_map(serde_yaml::Value::as_str) {
                let relative = format!("{table}.dict.yaml");
                checked_relative(Path::new(&relative))?;
                if table.ends_with(".user") && !stage.join(&relative).is_file() {
                    missing_tables.insert((table.to_owned(), relative));
                }
            }
        }
    }
    for (table, relative) in missing_tables {
        let output = stage.join(&relative);
        if let Some(parent) = output.parent() {
            std::fs::create_dir_all(parent).map_err(|error| error.to_string())?;
        }
        let mut file = std::fs::File::create(&output).map_err(|error| error.to_string())?;
        file.write_all(format!("---\nname: {table}\nversion: \"1\"\nsort: by_weight\n...\n").as_bytes())
            .map_err(|error| error.to_string())?;
        file.set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(1))
            .map_err(|error| error.to_string())?;
    }
    Ok(())
}

#[cfg(target_os = "windows")]
pub async fn prepare_search_schemas(_core: &Core) -> Result<(), String> {
    static PREPARING: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let _guard = PREPARING.lock().await;
    let root =
        keytao_core::default_user_data_dir().ok_or("Cannot determine keytao data directory")?;
    tokio::task::spawn_blocking(move || publish_active_if_needed(&root))
        .await
        .map_err(|error| error.to_string())?
}

#[cfg(target_os = "windows")]
pub fn publish_active_if_needed(root: &Path) -> Result<(), String> {
    if keytao_core::RuntimeDirs::needs_migration(root) {
        return Ok(());
    }
    let Some(key) = keytao_core::RuntimeDirs::active_package_key(root) else {
        return Ok(());
    };
    if has_compiled_package_at(&public_root()?, &key)? {
        return Ok(());
    }
    if publish_isolated_package_with_limit(&key, true, STARTUP_PUBLIC_DEPLOY_WAIT_LIMIT)?
        == SingleflightOutcome::TimedOut
    {
        keytao_core::rt_log!(
            keytao_core::runtime_log::Level::Info,
            "app",
            "windows_public_deploy_wait_timeout",
            package = key,
            wait_secs = STARTUP_PUBLIC_DEPLOY_WAIT_LIMIT.as_secs()
        );
    }
    Ok(())
}

#[cfg(any(target_os = "windows", test))]
fn has_compiled_package_at(root: &Path, key: &str) -> Result<bool, String> {
    let Some(generation) = read_generation_pointer(root, "current.txt")? else {
        return Ok(false);
    };
    if !compiled_generation(root, &generation)? {
        return Ok(false);
    }
    let marker = root.join(generation).join(keytao_core::RuntimeDirs::PUBLIC_PACKAGE_FILE);
    Ok(std::fs::symlink_metadata(&marker).is_ok_and(|metadata| metadata.is_file())
        && std::fs::read_to_string(marker).is_ok_and(|published| published == key))
}

#[cfg(target_os = "windows")]
pub fn publish_english_addon(core: &Core) -> Result<(), String> {
    let files = crate::addon_store::public_files(core, EASY_EN_ADDON_ID)?;
    let files = files.into_iter().map(|(path, relative)| {
        std::fs::read(path).map(|bytes| (relative, bytes)).map_err(|error| error.to_string())
    }).collect::<Result<Vec<_>, _>>()?;
    publish_files(&files)
}

fn public_root() -> Result<PathBuf, String> {
    std::env::var_os("LOCALAPPDATA")
        .map(|path| PathBuf::from(path).join("KeyTao/appcontainer-schemas"))
        .ok_or_else(|| "LOCALAPPDATA is unavailable for public input schemas".into())
}

#[cfg(target_os = "windows")]
pub(crate) fn is_default_user_root(root: &Path) -> bool {
    keytao_core::default_user_data_dir().is_some_and(|default| same_directory(&default, root))
}

#[cfg(target_os = "windows")]
pub fn publish_engine_enabled(root: &Path, enabled: bool) -> Result<(), String> {
    if !is_default_user_root(root) {
        return Ok(());
    }
    let public = public_root()?;
    std::fs::create_dir_all(&public).map_err(|error| error.to_string())?;
    grant_appcontainer_read(&public, false)?;
    keytao_core::write_file_atomic(
        &public.join(keytao_core::engine_choice::ENABLED_FILE),
        if enabled { b"1\n" } else { b"0\n" },
    )
    .map_err(|error| format!("publish input engine state: {error}"))
}

fn same_directory(left: &Path, right: &Path) -> bool {
    left.canonicalize()
        .ok()
        .zip(right.canonicalize().ok())
        .is_some_and(|(left, right)| left == right)
}

fn checked_relative(path: &Path) -> Result<PathBuf, String> {
    if path.as_os_str().is_empty()
        || path.to_string_lossy().starts_with('\\')
        || path
            .components()
            .any(|part| !matches!(part, Component::Normal(_)))
        || path.to_string_lossy().contains(':')
    {
        return Err(format!("invalid public schema path: {}", path.display()));
    }
    Ok(path.to_path_buf())
}

fn public_staging_dir() -> PathBuf {
    let root = Path::new("");
    keytao_core::RuntimeDirs::flat(root, root).staging_dir
}

fn is_public_asset(path: &Path) -> bool {
    if is_public_lua_metadata(path)
        || path == Path::new(keytao_core::RuntimeDirs::PUBLIC_PACKAGE_FILE)
        || path == Path::new(PREBUILT_TABLES_FILE)
        || path == Path::new(keytao_core::SCHEMA_SWITCH_REQUEST_FILE)
        || (path
            .file_name()
            .is_some_and(|name| name == ".keytao-skipped-schemas.json")
            && path.parent() == Some(public_staging_dir().as_path()))
        || path == Path::new("lua/rime_ice/lunar.db")
        || path == Path::new("zh-moqi.gram")
    {
        return true;
    }
    let normalized = path.to_string_lossy().replace('\\', "/");
    let lower = normalized.to_ascii_lowercase();
    if crate::package_activation::refused_user_data(&normalized)
        || lower
            .split('/')
            .any(|part| part.starts_with('.') || matches!(part, "log" | "logs" | "__macosx"))
    {
        return false;
    }
    let name = lower.rsplit('/').next().unwrap_or(&lower);
    if matches!(
        name,
        "user.yaml" | "installation.yaml" | "squirrel.yaml" | "weasel.yaml"
    ) {
        return false;
    }
    matches!(
        path.extension()
            .and_then(|ext| ext.to_str())
            .map(str::to_ascii_lowercase)
            .as_deref(),
        Some("yaml" | "lua" | "txt" | "tsv" | "csv" | "json" | "bin" | "ocd2" | "db")
    )
}

fn is_public_lua_metadata(path: &Path) -> bool {
    if path == Path::new(keytao_core::ACTIVE_SCHEME_MANIFEST) || path == Path::new(CURRENT_SCHEMA) {
        return true;
    }
    let Ok(relative) = path.strip_prefix(LUA_SNAPSHOTS) else {
        return false;
    };
    let parts: Vec<_> = relative.components().collect();
    parts.iter().all(|part| {
        matches!(part, Component::Normal(name)
        if !name.to_string_lossy().starts_with('.')
            && !crate::package_activation::is_reserved_user_component(&name.to_string_lossy())
            && !name.to_string_lossy().eq_ignore_ascii_case("log"))
    }) && (parts.len() < 2 || parts[1].as_os_str() == "lua")
}

/// Publish only package-derived assets. Callers may patch a public addon (for
/// example, disable optional large models) before passing its files here.
pub fn publish_files(files: &[(PathBuf, Vec<u8>)]) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    let _engine_guard = crate::ime_status::windows::WindowsImeEngineInitGuard::acquire()?;
    let _guard = PUBLISH_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    publish_at(&public_root()?, files, true)
}

pub fn publish_source_files(files: &[(PathBuf, PathBuf)]) -> Result<(), String> {
    let mut contents = Vec::with_capacity(files.len());
    let mut total = 0u64;
    for (relative, source) in files {
        let metadata = std::fs::symlink_metadata(source).map_err(|error| error.to_string())?;
        if !metadata.is_file() || metadata.file_type().is_symlink() {
            return Err("public addon source must be a regular staged file".into());
        }
        total = total
            .checked_add(metadata.len())
            .ok_or("public addon is too large")?;
        if total > MAX_PACKAGE_BYTES {
            return Err("public addon is too large".into());
        }
        contents.push((
            relative.clone(),
            std::fs::read(source).map_err(|error| error.to_string())?,
        ));
    }
    publish_files(&contents)
}

fn package_directory_files(directory: &Path) -> Result<BTreeMap<PathBuf, Vec<u8>>, String> {
    fn collect(
        base: &Path,
        directory: &Path,
        files: &mut BTreeMap<PathBuf, Vec<u8>>,
        total: &mut u64,
    ) -> Result<(), String> {
        if std::fs::symlink_metadata(directory)
            .map_err(|error| error.to_string())?
            .file_type()
            .is_symlink()
        {
            return Err("symbolic link in public package directory".into());
        }
        for entry in std::fs::read_dir(directory).map_err(|error| error.to_string())? {
            let entry = entry.map_err(|error| error.to_string())?;
            let relative = checked_relative(entry.path().strip_prefix(base).unwrap())?;
            let metadata = entry.metadata().map_err(|error| error.to_string())?;
            let kind = entry.file_type().map_err(|error| error.to_string())?;
            if kind.is_symlink() {
                return Err("symbolic link in public package directory".into());
            }
            let normalized = relative.to_string_lossy().replace('\\', "/");
            let lower = normalized.to_ascii_lowercase();
            let is_build = lower == "build" || lower.starts_with("build/");
            if kind.is_dir() {
                collect(base, &entry.path(), files, total)?;
            } else if kind.is_file()
                && is_public_asset(&relative)
                && !is_public_lua_metadata(&relative)
                && relative != Path::new(keytao_core::RuntimeDirs::PUBLIC_PACKAGE_FILE)
                && (!is_build
                    || crate::generic_rime::is_prebuilt_table_bin(
                        &normalized,
                        |candidate| base.join(candidate).is_file(),
                    ))
            {
                *total = total
                    .checked_add(metadata.len())
                    .ok_or("public package is too large")?;
                if *total > MAX_PACKAGE_BYTES {
                    return Err("public package is too large".into());
                }
                files.insert(
                    relative,
                    std::fs::read(entry.path()).map_err(|error| error.to_string())?,
                );
            } else if kind.is_file() {
                crate::generic_rime::log_skipped_file(
                    "windows_public",
                    &normalized,
                    "not_public_asset",
                );
            } else {
                return Err("unsupported file in public package directory".into());
            }
        }
        Ok(())
    }
    let mut files = BTreeMap::new();
    collect(directory, directory, &mut files, &mut 0)?;
    Ok(files)
}

fn public_package_key(
    directory: &Path,
    entries: &BTreeMap<PathBuf, Vec<u8>>,
) -> Result<String, String> {
    let metadata = directory
        .parent()
        .ok_or("public package has no parent")?
        .join("package.json");
    match std::fs::read(metadata) {
        Ok(bytes) => {
            let stored: crate::package_store::StoredPackage =
                serde_json::from_slice(&bytes).map_err(|error| error.to_string())?;
            crate::scheme::validate_scheme_key(&stored.key).map_err(|error| error.to_string())?;
            Ok(stored.key)
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            let mut hash = Sha256::new();
            for path in entries.keys().filter(|path| {
                path.components().count() == 1 && path.to_string_lossy().ends_with(".schema.yaml")
            }) {
                hash.update(path.to_string_lossy().as_bytes());
                hash.update([0]);
            }
            Ok(format!("public-{:x}", hash.finalize()))
        }
        Err(error) => Err(error.to_string()),
    }
}

fn update_public_lua_package(
    files: &mut BTreeMap<PathBuf, Vec<u8>>,
    key: &str,
    incoming: Option<&[(PathBuf, Vec<u8>)]>,
) -> Result<(), String> {
    let marker_path = PathBuf::from(keytao_core::ACTIVE_SCHEME_MANIFEST);
    let mut marker: serde_json::Value = files
        .get(&marker_path)
        .map(|bytes| serde_json::from_slice(bytes))
        .transpose()
        .map_err(|error| error.to_string())?
        .unwrap_or_else(|| serde_json::json!({"root": "", "packages": {}}));
    let packages = marker["packages"]
        .as_object_mut()
        .ok_or("invalid public Lua packages")?;
    let previous = packages.remove(key);
    if let Some(ids) = previous
        .as_ref()
        .and_then(|record| record["schemas"].as_array())
    {
        if let Some(bytes) = files.get_mut(Path::new("default.custom.yaml")) {
            let mut config: serde_yaml::Value =
                serde_yaml::from_slice(bytes).map_err(|error| error.to_string())?;
            if let Some(list) = config
                .get_mut("patch")
                .and_then(|patch| patch.get_mut("schema_list"))
                .and_then(serde_yaml::Value::as_sequence_mut)
            {
                list.retain(|entry| {
                    entry
                        .get("schema")
                        .and_then(serde_yaml::Value::as_str)
                        .is_none_or(|id| !ids.iter().any(|old| old.as_str() == Some(id)))
                });
            }
            *bytes = serde_yaml::to_string(&config)
                .map_err(|error| error.to_string())?
                .into_bytes();
        }
    }
    let snapshot = PathBuf::from(format!("{LUA_SNAPSHOTS}/{key}"));
    files.retain(|path, _| !path.starts_with(&snapshot));
    if let Some(incoming) = incoming {
        let entries: Vec<_> = incoming
            .iter()
            .map(|(path, bytes)| (path.to_string_lossy().replace('\\', "/"), bytes.clone()))
            .collect();
        let schemas: Vec<_> = crate::package_schemas::enumerate(key, &entries, None)
            .map_err(|error| error.to_string())?
            .into_iter()
            .filter(|schema| {
                schema.selected
                    && incoming
                        .iter()
                        .any(|(path, _)| path == Path::new(&format!("{}.schema.yaml", schema.id)))
            })
            .map(|schema| schema.id)
            .collect();
        let rime_lua = incoming
            .iter()
            .find(|(path, _)| path == Path::new("rime.lua"))
            .map(|(_, bytes)| String::from_utf8(bytes.clone()))
            .transpose()
            .map_err(|error| error.to_string())?;
        let mut lua_files = BTreeMap::new();
        for (path, bytes) in incoming.iter().filter(|(path, _)| path.starts_with("lua")) {
            let source = snapshot.join(path);
            lua_files.insert(
                path.to_string_lossy().replace('\\', "/"),
                source.to_string_lossy().replace('\\', "/"),
            );
            files.insert(source, bytes.clone());
        }
        packages.insert(
            key.into(),
            serde_json::json!({"schemas": schemas, "rime_lua": rime_lua, "lua_files": lua_files}),
        );
    }
    marker["root"] = "".into();
    files.insert(
        marker_path,
        serde_json::to_vec(&marker).map_err(|error| error.to_string())?,
    );
    Ok(())
}

#[cfg(test)]
pub(crate) fn is_public_asset_for_test(path: &Path) -> bool {
    is_public_asset(path)
}

#[cfg(test)]
pub(crate) fn merge_public_files_for_test(
    files: &mut BTreeMap<PathBuf, Vec<u8>>,
    incoming: &[(PathBuf, Vec<u8>)],
) -> Result<(), String> {
    merge_public_files(files, incoming)
}

#[cfg(test)]
pub(crate) fn public_activation_files_for_test(
    incoming: &Path,
) -> Result<BTreeMap<PathBuf, Vec<u8>>, String> {
    public_activation_files(BTreeMap::new(), Some(incoming), None, &BTreeMap::new(), None)
}

#[cfg(test)]
fn publish_activation_at(
    root: &Path,
    incoming: Option<&Path>,
    previous: Option<&Path>,
    addons: &BTreeMap<String, String>,
    grant_access: bool,
) -> Result<(), String> {
    publish_activation_with_selection_at(root, incoming, previous, addons, grant_access, None)
}

#[cfg(test)]
fn publish_activation_with_selection_at(
    root: &Path,
    incoming: Option<&Path>,
    previous: Option<&Path>,
    addons: &BTreeMap<String, String>,
    grant_access: bool,
    selected_schema: Option<&str>,
) -> Result<(), String> {
    let files = public_activation_files(
        read_snapshot(root)?,
        incoming,
        previous,
        addons,
        selected_schema,
    )?;
    store_snapshot(root, &files, grant_access)
}

fn public_activation_files(
    mut files: BTreeMap<PathBuf, Vec<u8>>,
    incoming: Option<&Path>,
    previous: Option<&Path>,
    addons: &BTreeMap<String, String>,
    selected_schema: Option<&str>,
) -> Result<BTreeMap<PathBuf, Vec<u8>>, String> {
    let before = snapshot_hash(files.iter().filter(|(path, _)| compilation_inputs(path)));
    if let Some(previous) = previous {
        let previous_files = package_directory_files(previous)?;
        update_public_lua_package(
            &mut files,
            &public_package_key(previous, &previous_files)?,
            None,
        )?;
        let previous = previous_files
            .into_iter()
            .filter(|(path, _)| !addons.contains_key(&path.to_string_lossy().replace('\\', "/")))
            .collect::<BTreeMap<_, _>>();
        let schemas: BTreeSet<_> = previous
            .keys()
            .filter_map(|path| {
                path.to_str()?
                    .strip_suffix(".schema.yaml")
                    .map(str::to_owned)
            })
            .collect();
        for path in previous.keys() {
            if path != Path::new("default.custom.yaml") && path != Path::new("default-custom.yaml")
            {
                files.remove(path);
            }
        }
        for schema in &schemas {
            files.remove(&PathBuf::from(format!("{schema}.custom.yaml")));
        }
        if let Some(content) = files.get_mut(Path::new("default.custom.yaml")) {
            let mut document: serde_yaml::Value =
                serde_yaml::from_slice(content).map_err(|error| error.to_string())?;
            if let Some(patch) = document
                .get_mut("patch")
                .and_then(serde_yaml::Value::as_mapping_mut)
            {
                for name in ["default.custom.yaml", "default-custom.yaml"] {
                    if let Some(bytes) = previous.get(Path::new(name)) {
                        let original: serde_yaml::Value =
                            serde_yaml::from_slice(bytes).map_err(|error| error.to_string())?;
                        if let Some(original) = original
                            .get("patch")
                            .and_then(serde_yaml::Value::as_mapping)
                        {
                            for (key, value) in original {
                                if key.as_str() != Some("schema_list")
                                    && patch.get(key) == Some(value)
                                {
                                    patch.remove(key);
                                }
                            }
                        }
                    }
                }
                if let Some(list) = patch
                    .get_mut("schema_list")
                    .and_then(serde_yaml::Value::as_sequence_mut)
                {
                    list.retain(|entry| {
                        entry
                            .get("schema")
                            .and_then(serde_yaml::Value::as_str)
                            .is_none_or(|id| !schemas.contains(id))
                    });
                }
            }
            *content = serde_yaml::to_string(&document)
                .map_err(|error| error.to_string())?
                .into_bytes();
        }
    }
    let mut prebuilt_bins: Option<BTreeMap<PathBuf, Vec<u8>>> = None;
    if let Some(incoming) = incoming {
        let source_files = package_directory_files(incoming)?;
        let key = public_package_key(incoming, &source_files)?;
        let mut entries: Vec<_> = source_files
            .into_iter()
            .map(|(path, bytes)| (path.to_string_lossy().replace('\\', "/"), bytes))
            .collect();
        let metadata = incoming.parent().unwrap().join("package.json");
        if metadata.is_file() {
            let stored: crate::package_store::StoredPackage = serde_json::from_slice(
                &std::fs::read(&metadata).map_err(|error| error.to_string())?,
            )
            .map_err(|error| error.to_string())?;
            crate::package_schemas::filter_files(
                &stored.key,
                &mut entries,
                stored.selected_schemas.as_deref(),
            )
            .map_err(|error| error.to_string())?;
        }
        let mut bins = BTreeMap::new();
        let mut incoming_non_build = Vec::with_capacity(entries.len());
        for (path, bytes) in entries {
            let Some((relative, bytes)) = sanitize_public_package_entry(&path, bytes, addons) else {
                continue;
            };
            if relative.starts_with("build") {
                bins.insert(relative, bytes);
            } else {
                incoming_non_build.push((relative, bytes));
            }
        }
        if bins.is_empty() {
            files.remove(Path::new(PREBUILT_TABLES_FILE));
        } else {
            let manifest: BTreeMap<String, String> = bins
                .iter()
                .map(|(path, bytes)| {
                    (
                        path.to_string_lossy().replace('\\', "/"),
                        format!("{:x}", Sha256::digest(bytes)),
                    )
                })
                .collect();
            let encoded = serde_json::to_vec(&manifest).map_err(|error| error.to_string())?;
            files.insert(PathBuf::from(PREBUILT_TABLES_FILE), encoded);
        }
        prebuilt_bins = Some(bins);
        update_public_lua_package(&mut files, &key, Some(&incoming_non_build))?;
        merge_public_files(&mut files, &incoming_non_build)?;
    }
    if let Some(id) = selected_schema {
        files.insert(CURRENT_SCHEMA.into(), id.as_bytes().to_vec());
    }
    // Reuse the private activation's generators on an isolated, package-only stage.
    let stage = tempfile::tempdir().map_err(|error| error.to_string())?;
    for (path, content) in files.iter().filter(|(path, _)| !path.starts_with("build")) {
        let output = stage.path().join(path);
        std::fs::create_dir_all(output.parent().unwrap()).map_err(|error| error.to_string())?;
        std::fs::write(output, content).map_err(|error| error.to_string())?;
    }
    let schemas = crate::managed_custom::active_schema_ids_from_default(stage.path())?;
    crate::managed_custom::regenerate(stage.path(), &schemas)?;
    keytao_core::rebase_active_scheme_manifest(stage.path())?;
    if let Some(id) = selected_schema.filter(|id| schemas.iter().any(|schema| schema == id)) {
        keytao_core::write_current_schema(stage.path(), id)?;
    }
    match keytao_core::current_schema_id_from_dir(stage.path()) {
        Some(id) => keytao_core::regenerate_active_rime_lua_for_schema(stage.path(), &id)?,
        None => keytao_core::regenerate_active_rime_lua(stage.path())?,
    }
    let mut generated = BTreeMap::new();
    read_snapshot_files(stage.path(), stage.path(), Path::new(""), &mut generated)?;
    if let Some(bytes) = generated.get_mut(Path::new(keytao_core::ACTIVE_SCHEME_MANIFEST)) {
        let mut marker: serde_json::Value =
            serde_json::from_slice(bytes).map_err(|error| error.to_string())?;
        marker["root"] = "".into();
        *bytes = serde_json::to_vec(&marker).map_err(|error| error.to_string())?;
    }
    files.retain(|path, _| path.starts_with("build"));
    files.extend(generated);
    if before != snapshot_hash(files.iter().filter(|(path, _)| compilation_inputs(path))) {
        files.retain(|path, _| !path.starts_with("build"));
    }
    if let Some(bins) = prebuilt_bins {
        files.extend(bins);
    }
    Ok(files)
}

fn sanitize_public_package_entry(
    raw_path: &str,
    bytes: Vec<u8>,
    addons: &BTreeMap<String, String>,
) -> Option<(PathBuf, Vec<u8>)> {
    let normalized = raw_path.replace('\\', "/");
    if addons.contains_key(&normalized) {
        return None;
    }
    if !crate::package_activation::user_file(&normalized) {
        return Some((PathBuf::from(raw_path), bytes));
    }
    if !normalized.contains('/') && normalized.ends_with(".user.dict.yaml") {
        // Keep only the dictionary YAML header so `import_tables: [*.user]` compiles in
        // the public AppContainer build without publishing any personal user words.
        let header = std::str::from_utf8(&bytes)
            .ok()
            .map(|text| {
                let text = text.replace("\r\n", "\n");
                if let Some((head, _)) = text.split_once("\n...\n") {
                    format!("{head}\n...\n").into_bytes()
                } else if text.ends_with("\n...") {
                    format!("{text}\n").into_bytes()
                } else {
                    text.into_bytes()
                }
            })
            .unwrap_or_default();
        return Some((PathBuf::from(raw_path), header));
    }
    if !normalized.contains('/')
        && (normalized.ends_with("_user.txt") || normalized == "user_dict.txt")
    {
        return Some((PathBuf::from(raw_path), Vec::new()));
    }
    crate::generic_rime::log_skipped_file("windows_public", &normalized, "user_file");
    None
}

fn valid_generation(name: &str) -> bool {
    name.len() == 64 && name.bytes().all(|byte| byte.is_ascii_hexdigit())
}

pub fn remove_schema(schema_id: &str, package_paths: &[PathBuf]) -> Result<(), String> {
    if schema_id.is_empty()
        || !schema_id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
    {
        return Err("invalid schema identifier".into());
    }
    #[cfg(target_os = "windows")]
    let _engine_guard = crate::ime_status::windows::WindowsImeEngineInitGuard::acquire()?;
    let _guard = PUBLISH_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let root = public_root()?;
    remove_schema_at(&root, schema_id, package_paths, true)
}

fn remove_schema_at(
    root: &Path,
    schema_id: &str,
    package_paths: &[PathBuf],
    grant_access: bool,
) -> Result<(), String> {
    let mut files = read_snapshot(root)?;
    files.retain(|path, _| !path.starts_with("build"));
    for relative in package_paths {
        files.remove(&checked_relative(relative)?);
    }
    files.remove(&PathBuf::from(format!("{schema_id}.schema.yaml")));
    if let Some(content) = files.get_mut(Path::new("default.custom.yaml")) {
        let mut document: serde_yaml::Value =
            serde_yaml::from_slice(content).map_err(|error| error.to_string())?;
        if let Some(list) = document
            .get_mut("patch")
            .and_then(|patch| patch.get_mut("schema_list"))
            .and_then(serde_yaml::Value::as_sequence_mut)
        {
            list.retain(|entry| {
                entry.get("schema").and_then(serde_yaml::Value::as_str) != Some(schema_id)
            });
        }
        *content = serde_yaml::to_string(&document)
            .map_err(|error| error.to_string())?
            .into_bytes();
    }
    store_snapshot(root, &files, grant_access)
}

pub(crate) fn build_public_english_settings_bytes(
    root: &Path,
    enabled: bool,
) -> Result<Vec<u8>, String> {
    let switch_key = keytao_core::english_mode::read_english_switch_key(root);
    let switcher_hotkey = keytao_core::switcher_model::read_switcher_hotkey(root);
    let ai_shortcuts = keytao_core::ai_shortcuts::read_ai_shortcuts_for_platform(
        root,
        keytao_core::ai_shortcuts::AiShortcutPlatform::Windows,
    );
    let mut payload = serde_json::json!({
        "englishMode": if enabled { "schema" } else { "ascii" },
        "candidatePageSize": crate::ime_settings::read_candidate_page_size(root),
    });
    if !switch_key.is_schema() {
        payload[keytao_core::english_mode::SWITCH_KEY_SETTING] =
            serde_json::json!(switch_key.as_setting());
    }
    if !switcher_hotkey.is_schema() {
        payload[keytao_core::switcher_model::SWITCHER_HOTKEY_SETTING] =
            serde_json::json!(switcher_hotkey.as_setting());
    }
    for action in keytao_core::ai_shortcuts::AiShortcutAction::ALL {
        match ai_shortcuts.get(action) {
            keytao_core::ai_shortcuts::AiShortcut::Default => {}
            keytao_core::ai_shortcuts::AiShortcut::Disabled => {
                payload[action.setting_key()] = serde_json::json!("disabled");
            }
            keytao_core::ai_shortcuts::AiShortcut::Shortcut { spec, .. } => {
                payload[action.setting_key()] = serde_json::json!(spec);
            }
        }
    }
    match ai_shortcuts.voice {
        keytao_core::ai_shortcuts::AiShortcut::Default => {}
        keytao_core::ai_shortcuts::AiShortcut::Disabled => {
            payload[keytao_core::ai_shortcuts::VOICE_HOTKEY_SETTING] =
                serde_json::json!("disabled");
        }
        keytao_core::ai_shortcuts::AiShortcut::Shortcut { spec, .. } => {
            payload[keytao_core::ai_shortcuts::VOICE_HOTKEY_SETTING] = serde_json::json!(spec);
        }
    }
    let input_habits = keytao_core::InputHabitsSettings::read(root);
    if !input_habits.enabled {
        payload[keytao_core::input_habits::INPUT_HABITS_SETTING] =
            serde_json::json!({ "enabled": false });
    }
    serde_json::to_vec(&payload).map_err(|error| error.to_string())
}

/// Publish input preferences without exposing private metadata or dictionaries.
pub fn publish_english_settings(root: &Path, enabled: bool) -> Result<(), String> {
    let bytes = build_public_english_settings_bytes(root, enabled)?;
    publish_files(&[
        (PathBuf::from("keytao-ime.json"), bytes),
        crate::ime_settings::schema_switch_settings_file(root)?,
    ])
}

pub fn publish_schema_switches(root: &Path) -> Result<(), String> {
    publish_files(&[crate::ime_settings::schema_switch_settings_file(root)?])
}

fn read_generation(root: &Path) -> Result<Option<String>, String> {
    let pointers = GenerationPointers::read(root)?;
    Ok(pointers.pending.or(pointers.current))
}

fn read_generation_pointer(root: &Path, name: &str) -> Result<Option<String>, String> {
    let current = match std::fs::read_to_string(root.join(name)) {
        Ok(current) => current,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.to_string()),
    };
    let current = current.trim();
    if current.len() != 64 || !current.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err("invalid public schema snapshot identifier".into());
    }
    Ok(Some(current.to_owned()))
}

fn read_snapshot(root: &Path) -> Result<BTreeMap<PathBuf, Vec<u8>>, String> {
    let mut files = BTreeMap::new();
    let Some(current) = read_generation(root)? else {
        return Ok(files);
    };
    let snapshot = root.join(current);
    if std::fs::symlink_metadata(&snapshot)
        .map_err(|error| error.to_string())?
        .file_type()
        .is_symlink()
    {
        return Err("symbolic link at public schema snapshot root".into());
    }
    read_snapshot_files(&snapshot, &snapshot, Path::new(""), &mut files)?;
    Ok(files)
}

fn read_snapshot_files(
    base: &Path,
    dir: &Path,
    prefix: &Path,
    files: &mut BTreeMap<PathBuf, Vec<u8>>,
) -> Result<(), String> {
    for entry in std::fs::read_dir(dir).map_err(|error| error.to_string())? {
        let entry = entry.map_err(|error| error.to_string())?;
        let kind = entry.file_type().map_err(|error| error.to_string())?;
        if kind.is_symlink() {
            return Err("symbolic link in public schema snapshot".into());
        }
        if kind.is_dir() {
            read_snapshot_files(base, &entry.path(), prefix, files)?;
        } else if kind.is_file() {
            let relative = prefix.join(entry.path().strip_prefix(base).unwrap());
            if is_public_asset(&relative) {
                files.insert(
                    relative,
                    std::fs::read(entry.path()).map_err(|error| error.to_string())?,
                );
            }
        }
    }
    Ok(())
}

fn compilation_inputs(path: &Path) -> bool {
    !path.starts_with("build")
        && path != Path::new(keytao_core::english_mode::SETTINGS_FILE)
        && path != Path::new(keytao_core::SCHEMA_SWITCH_REQUEST_FILE)
}

pub(crate) fn publish_at(
    root: &Path,
    incoming: &[(PathBuf, Vec<u8>)],
    grant_access: bool,
) -> Result<(), String> {
    let mut files = read_snapshot(root)?;
    let previous_sources = snapshot_hash(files.iter().filter(|(path, _)| compilation_inputs(path)));
    merge_public_files(&mut files, incoming)?;
    if previous_sources != snapshot_hash(files.iter().filter(|(path, _)| compilation_inputs(path)))
    {
        files.retain(|path, _| !path.starts_with("build"));
    }
    store_snapshot(root, &files, grant_access)
}

fn merge_public_files(
    files: &mut BTreeMap<PathBuf, Vec<u8>>,
    incoming: &[(PathBuf, Vec<u8>)],
) -> Result<(), String> {
    let has_schema_list = incoming.iter().any(|(path, _)| {
        path == Path::new("default.custom.yaml") || path == Path::new("default-custom.yaml")
    });
    let mut dependency_schemas = BTreeSet::new();
    let mut has_official_addon = false;
    if !has_schema_list {
        for (path, content) in incoming {
            if path.components().count() == 1 && path.to_string_lossy().ends_with(".schema.yaml") {
                let schema: SchemaMetadata =
                    serde_yaml::from_slice(content).map_err(|error| error.to_string())?;
                has_official_addon |= keytao_core::is_addon_schema(&schema.schema.schema_id);
                dependency_schemas.extend(schema.schema.dependencies);
            }
        }
    }
    let mut addon_schemas = Vec::new();
    for (path, content) in incoming {
        let relative = checked_relative(path)?;
        let normalized = relative.to_string_lossy().replace('\\', "/");
        let lower = normalized.to_ascii_lowercase();
        if !is_public_asset(&relative)
            || lower == "build"
            || lower.starts_with("build/")
            || relative == Path::new(keytao_core::RuntimeDirs::PUBLIC_PACKAGE_FILE)
        {
            crate::generic_rime::log_skipped_file(
                "windows_public",
                &normalized,
                "not_public_asset",
            );
            continue;
        }
        if relative == Path::new("default.custom.yaml")
            || relative == Path::new("default-custom.yaml")
        {
            let old = files
                .get(Path::new("default.custom.yaml"))
                .and_then(|bytes| std::str::from_utf8(bytes).ok());
            let new = std::str::from_utf8(content).map_err(|error| error.to_string())?;
            let (merged, _) = crate::install::merge_default_custom(old, new);
            files.insert(PathBuf::from("default.custom.yaml"), merged.into_bytes());
        } else {
            if !has_schema_list
                && relative.components().count() == 1
                && relative.to_string_lossy().ends_with(".schema.yaml")
            {
                let schema: SchemaMetadata =
                    serde_yaml::from_slice(content).map_err(|error| error.to_string())?;
                let id = schema.schema.schema_id;
                if !id.is_empty()
                    && !dependency_schemas.contains(&id)
                    && (!has_official_addon || keytao_core::is_addon_schema(&id))
                    && id
                        .bytes()
                        .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
                {
                    addon_schemas.push(id);
                }
            }
            files.insert(relative, content.clone());
        }
    }
    if !addon_schemas.is_empty() {
        let name = PathBuf::from("default.custom.yaml");
        let mut config: serde_yaml::Value = files
            .get(&name)
            .map(|bytes| serde_yaml::from_slice(bytes))
            .transpose()
            .map_err(|error| error.to_string())?
            .unwrap_or_else(|| serde_yaml::from_str("patch: {schema_list: []}").unwrap());
        let list = config
            .get_mut("patch")
            .and_then(|patch| patch.get_mut("schema_list"))
            .and_then(serde_yaml::Value::as_sequence_mut)
            .ok_or("public default.custom.yaml is missing patch/schema_list")?;
        for id in addon_schemas {
            if !list
                .iter()
                .any(|entry| entry.get("schema").and_then(serde_yaml::Value::as_str) == Some(&id))
            {
                let mut entry = serde_yaml::Mapping::new();
                entry.insert(
                    serde_yaml::Value::String("schema".into()),
                    serde_yaml::Value::String(id),
                );
                list.push(serde_yaml::Value::Mapping(entry));
            }
        }
        files.insert(
            name,
            serde_yaml::to_string(&config)
                .map_err(|error| error.to_string())?
                .into_bytes(),
        );
    }
    if let Some(settings) = files.get(Path::new(keytao_core::english_mode::SETTINGS_FILE)) {
        let size = serde_json::from_slice::<serde_json::Value>(settings)
            .ok()
            .and_then(|settings| settings["candidatePageSize"].as_u64())
            .filter(|size| (1..=10).contains(size))
            .map(|size| size as u8);
        let custom_paths = files
            .keys()
            .filter(|path| path.components().count() == 1)
            .filter_map(|path| path.to_str()?.strip_suffix(".schema.yaml"))
            .map(|id| format!("{id}.custom.yaml"))
            .collect::<Vec<_>>();
        for relative in custom_paths {
            let path = Path::new(&relative);
            let result = (|| -> Result<(), String> {
                let (base, seeded) = crate::managed_custom::custom_base(&relative, |name| {
                    Ok::<_, String>(files.get(Path::new(name)))
                })?;
                let content = base
                    .map(|bytes| std::str::from_utf8(bytes))
                    .transpose()
                    .map_err(|error| error.to_string())?
                    .unwrap_or("");
                let seeded = seeded || crate::managed_custom::is_unedited_template_seed(content)?;
                let patched = crate::candidate_page_size::patch_candidate_page_size(content, size)?;
                let patched = if seeded {
                    crate::managed_custom::finish_template_seed(patched)?
                } else {
                    patched
                };
                if seeded && patched.is_empty() {
                    files.remove(path);
                } else if patched != content {
                    files.insert(path.to_path_buf(), patched.into_bytes());
                }
                Ok(())
            })();
            if let Err(error) = result {
                tracing::warn!(path = %path.display(), %error, "Skipped public candidate page size override");
            }
        }
    }
    Ok(())
}

fn snapshot_hash<'a>(files: impl Iterator<Item = (&'a PathBuf, &'a Vec<u8>)>) -> String {
    let mut hash = Sha256::new();
    for (path, content) in files {
        hash.update(path.to_string_lossy().as_bytes());
        hash.update([0]);
        hash.update((content.len() as u64).to_le_bytes());
        hash.update(content);
    }
    format!("{:x}", hash.finalize())
}

fn store_snapshot(
    root: &Path,
    files: &BTreeMap<PathBuf, Vec<u8>>,
    grant_access: bool,
) -> Result<(), String> {
    let previous = GenerationPointers::read(root)?;
    // An empty schema list needs no compile before retiring the current generation.
    let empty_schema_list = files
        .get(Path::new("default.custom.yaml"))
        .and_then(|content| serde_yaml::from_slice::<serde_yaml::Value>(content).ok())
        .and_then(|document| {
            document
                .get("patch")?
                .get("schema_list")?
                .as_sequence()
                .map(Vec::is_empty)
        })
        .unwrap_or(false);
    let preserve_current = !empty_schema_list
        && !files.contains_key(&public_staging_dir().join("keytao-librime-version.txt"))
        && previous
            .current
            .as_ref()
            .map(|generation| compiled_generation(root, generation))
            .transpose()?
            .unwrap_or(false);
    let generation = snapshot_hash(files.iter());
    let snapshot = root.join(&generation);
    let mut existing = BTreeMap::new();
    if snapshot.exists() {
        if std::fs::symlink_metadata(&snapshot)
            .map_err(|error| error.to_string())?
            .file_type()
            .is_symlink()
        {
            return Err("symbolic link at public schema snapshot root".into());
        }
        read_snapshot_files(&snapshot, &snapshot, Path::new(""), &mut existing)?;
    }
    let changed = !snapshot.exists() || existing != *files;
    if grant_access {
        std::fs::create_dir_all(root).map_err(|error| error.to_string())?;
        grant_appcontainer_read(root, false)?;
    }
    if changed {
        std::fs::create_dir_all(&snapshot).map_err(|error| error.to_string())?;
        for (path, content) in files {
            let output = snapshot.join(path);
            std::fs::create_dir_all(output.parent().unwrap()).map_err(|error| error.to_string())?;
            crate::scheme_files::write_file_atomic(&output, content)
                .map_err(|error| error.to_string())?;
        }
        if grant_access {
            grant_appcontainer_read(&snapshot, true)?;
        }
    }
    let next = if preserve_current {
        GenerationPointers {
            current: previous.current.clone(),
            pending: Some(generation),
        }
    } else {
        GenerationPointers {
            current: Some(generation),
            pending: None,
        }
    };
    if let Err(error) = next.write(root) {
        previous
            .write(root)
            .map_err(|rollback| format!("{error}; restore public schema pointers: {rollback}"))?;
        return Err(error);
    }
    prune_snapshots(root);
    Ok(())
}

fn compiled_generation(root: &Path, generation: &str) -> Result<bool, String> {
    let snapshot = root.join(generation);
    let dirs = keytao_core::RuntimeDirs::flat(&snapshot, &snapshot);
    for path in [
        snapshot.clone(),
        dirs.staging_dir.clone(),
        dirs.staging_dir.join("keytao-librime-version.txt"),
    ] {
        match std::fs::symlink_metadata(path) {
            Ok(metadata) if metadata.file_type().is_symlink() => {
                return Err("symbolic link in compiled public schema snapshot".into());
            }
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(false),
            Err(error) => return Err(error.to_string()),
        }
    }
    Ok(true)
}

fn prune_snapshots(root: &Path) {
    let pointers = match GenerationPointers::read(root) {
        Ok(pointers) => pointers,
        Err(error) => {
            tracing::warn!(%error, "cannot select public schemas to preserve during cleanup");
            return;
        }
    };
    let cleanup = || -> std::io::Result<()> {
        let mut retained: BTreeSet<_> = pointers.generations().cloned().collect();
        if let Some(legacy) = read_legacy_layout(root).map_err(std::io::Error::other)? {
            retained.extend(legacy.generations().cloned());
        }
        for entry in std::fs::read_dir(root)? {
            let entry = entry?;
            if !entry.file_type()?.is_dir()
                || !entry
                    .file_name()
                    .to_string_lossy()
                    .starts_with(".rollback-")
            {
                continue;
            }
            // A live transaction retains its old generations, including across child processes.
            let lease = match std::fs::File::open(entry.path().join("lease")) {
                Ok(lease) if lease.try_lock().is_ok() => Some(lease),
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
                _ => {
                    retained.extend(
                        GenerationPointers::read(&entry.path())
                            .map_err(std::io::Error::other)?
                            .generations()
                            .cloned(),
                    );
                    continue;
                }
            };
            if let Err(error) = std::fs::remove_dir_all(entry.path()) {
                tracing::warn!(%error, "abandoned public schema rollback lease will be removed on the next publication");
            }
            drop(lease);
        }
        for entry in std::fs::read_dir(root)? {
            let entry = entry?;
            if !entry.file_type()?.is_dir() {
                continue;
            }
            let name = entry.file_name();
            let name = name.to_string_lossy();
            let old_snapshot = !retained.contains(name.as_ref()) && valid_generation(&name);
            if !old_snapshot {
                continue;
            }
            if let Err(error) = std::fs::remove_dir_all(entry.path()) {
                tracing::warn!(%error, "old public schema snapshot will be removed on the next publication");
            }
        }
        Ok(())
    };
    if let Err(error) = cleanup() {
        tracing::warn!(%error, "public schema cleanup will be retried on the next publication");
    }
}

#[cfg(target_os = "windows")]
fn grant_appcontainer_read(root: &Path, recursive: bool) -> Result<(), String> {
    use std::os::windows::process::CommandExt;
    let icacls = std::env::var_os("SystemRoot")
        .map(PathBuf::from)
        .ok_or("SystemRoot is unavailable")?
        .join("System32/icacls.exe");
    let mut command = std::process::Command::new(icacls);
    command
        .arg(root)
        .args(["/grant", "*S-1-15-2-1:(OI)(CI)(RX)", "/Q"]);
    if recursive {
        command.arg("/T");
    }
    let output = command
        .creation_flags(0x08000000)
        .output()
        .map_err(|error| format!("grant public schema read access: {error}"))?;
    if output.status.success() {
        Ok(())
    } else {
        Err(format!(
            "grant public schema read access failed: {}",
            output.status
        ))
    }
}

#[cfg(not(target_os = "windows"))]
fn grant_appcontainer_read(_root: &Path, _recursive: bool) -> Result<(), String> {
    Err("public schema ACLs require Windows".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wanxiang_custom_template_tracks_public_candidate_page_size() {
        let template = include_str!("testdata/wanxiang_pro.custom.yaml");
        let custom = Path::new("wanxiang_pro.custom.yaml");
        let settings = Path::new(keytao_core::english_mode::SETTINGS_FILE);
        let mut files = BTreeMap::from([
            (
                "wanxiang_pro.schema.yaml".into(),
                b"schema: {schema_id: wanxiang_pro}\n".to_vec(),
            ),
            (
                "custom/wanxiang_pro.custom.yaml".into(),
                template.as_bytes().to_vec(),
            ),
        ]);

        merge_public_files(&mut files, &[(settings.into(), b"{}".to_vec())]).unwrap();
        assert!(!files.contains_key(custom));
        merge_public_files(
            &mut files,
            &[(settings.into(), br#"{"candidatePageSize": 7}"#.to_vec())],
        )
        .unwrap();
        let content = std::str::from_utf8(&files[custom]).unwrap();
        assert_eq!(crate::managed_custom::strip(content).unwrap(), template);
        merge_public_files(&mut files, &[(settings.into(), b"{}".to_vec())]).unwrap();
        assert!(!files.contains_key(custom));
    }

    #[test]
    fn compiled_public_generation_must_match_the_active_package() {
        let root = tempfile::tempdir().unwrap();
        let root = root.path();
        let mut files = BTreeMap::from([(LIBRIME_VERSION_FILE.into(), b"1.0".to_vec())]);
        store_snapshot(root, &files, false).unwrap();
        assert!(!has_compiled_package_at(root, "keytao").unwrap());

        files.insert(
            keytao_core::RuntimeDirs::PUBLIC_PACKAGE_FILE.into(),
            b"local-other".to_vec(),
        );
        store_snapshot(root, &files, false).unwrap();
        assert!(!has_compiled_package_at(root, "keytao").unwrap());
        assert!(has_compiled_package_at(root, "local-other").unwrap());
    }

    #[test]
    fn public_english_settings_payload_carries_custom_and_disabled_ai_shortcuts() {
        let root = tempfile::tempdir().unwrap();
        std::fs::write(
            root.path().join(keytao_core::english_mode::SETTINGS_FILE),
            serde_json::to_vec(&serde_json::json!({
                "englishMode": "schema",
                "aiAssistantHotkey": "disabled",
                "aiLiveTranslateHotkey": "Control+Alt+k",
                "privateToken": "must-not-leak"
            }))
            .unwrap(),
        )
        .unwrap();

        let bytes = build_public_english_settings_bytes(root.path(), true).unwrap();
        let value: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(value["aiAssistantHotkey"], "disabled");
        assert_eq!(value["aiLiveTranslateHotkey"], "Control+Alt+k");
        assert!(value.get("aiLivePolishHotkey").is_none());
        assert!(value.get("voiceHotkey").is_none());
        assert!(value.get("privateToken").is_none());

        std::fs::write(
            root.path().join(keytao_core::english_mode::SETTINGS_FILE),
            serde_json::to_vec(&serde_json::json!({
                "englishMode": "schema",
                "voiceHotkey": "Control+Alt+v",
            }))
            .unwrap(),
        )
        .unwrap();
        let bytes = build_public_english_settings_bytes(root.path(), true).unwrap();
        let value: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(value["voiceHotkey"], "Control+Alt+v");

        std::fs::write(
            root.path().join(keytao_core::english_mode::SETTINGS_FILE),
            serde_json::to_vec(&serde_json::json!({
                "englishMode": "schema",
                "voiceHotkey": "disabled",
                "inputHabits": { "enabled": false },
            }))
            .unwrap(),
        )
        .unwrap();
        let bytes = build_public_english_settings_bytes(root.path(), true).unwrap();
        let value: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(value["voiceHotkey"], "disabled");
        assert_eq!(value["inputHabits"]["enabled"], false);
        assert!(!is_public_asset_for_test(Path::new(
            keytao_core::english_mode::SETTINGS_LOCK_FILE
        )));
    }

    #[test]
    fn legacy_layout_preserves_public_generations() {
        for (current, pending, pin) in [
            (Some('a'), Some('b'), true),
            (None, None, true),
            (None, None, false),
        ] {
            let root = tempfile::tempdir().unwrap();
            let root = root.path();
            let legacy = GenerationPointers {
                current: current.map(|name| name.to_string().repeat(64)),
                pending: pending.map(|name| name.to_string().repeat(64)),
            };
            for generation in legacy.generations() {
                std::fs::create_dir(root.join(generation)).unwrap();
            }
            legacy.write(root).unwrap();
            if pin {
                pin_legacy_layout(root, &legacy).unwrap();
            }
            let generation = "c".repeat(64);
            let snapshot = root.join(&generation);
            std::fs::create_dir(&snapshot).unwrap();
            std::fs::write(
                snapshot.join(keytao_core::RuntimeDirs::PUBLIC_PACKAGE_FILE),
                b"keytao",
            )
            .unwrap();
            let isolated = GenerationPointers {
                current: Some(generation),
                pending: None,
            };
            isolated.write(root).unwrap();
            if pin {
                pin_legacy_layout(root, &isolated).unwrap();
            }
            prune_snapshots(root);
            assert!(legacy
                .generations()
                .all(|generation| root.join(generation).is_dir()));
            assert!(GenerationPointers::read(root).unwrap() == isolated);
            assert!(snapshot.is_dir());
        }
    }

    #[test]
    fn public_lua_selects_new_package_before_rebuilding_old_default() {
        let _serial = crate::wanxiang::TEST_SERIAL
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let root = tempfile::tempdir().unwrap();
        let sources = tempfile::tempdir().unwrap();
        for (id, owner) in [("public_a", "A"), ("public_b", "B")] {
            let package = sources.path().join(id);
            std::fs::create_dir(&package).unwrap();
            std::fs::write(package.join(format!("{id}.schema.yaml")), format!("schema: {{schema_id: {id}}}")).unwrap();
            std::fs::write(package.join("rime.lua"), format!("owner = '{owner}'\n")).unwrap();
            std::fs::create_dir(package.join("lua")).unwrap();
            std::fs::write(package.join("lua/shared.lua"), format!("return '{owner}'")).unwrap();
            publish_activation_with_selection_at(root.path(), Some(&package), None, &BTreeMap::new(), false, Some(id)).unwrap();
            if id == "public_a" {
                let mut files = read_snapshot(root.path()).unwrap();
                files.insert("build/default.yaml".into(), b"schema_list: [{schema: public_a}]".to_vec());
                files.insert("build/public_a.schema.yaml".into(), b"compiled".to_vec());
                files.insert(LIBRIME_VERSION_FILE.into(), b"1.0".to_vec());
                store_snapshot(root.path(), &files, false).unwrap();
            }
        }
        let files = read_snapshot(root.path()).unwrap();
        assert_eq!(files[Path::new("rime.lua")], b"owner = 'B'\n");
        assert_eq!(files[Path::new("lua/shared.lua")], b"return 'B'");
        assert_eq!(files[Path::new(CURRENT_SCHEMA)], b"public_b");
        assert!(!files.contains_key(Path::new(keytao_core::SCHEMA_SWITCH_REQUEST_FILE)));
        publish_activation_at(root.path(), None, None, &BTreeMap::new(), false).unwrap();
        let files = read_snapshot(root.path()).unwrap();
        assert_eq!(files[Path::new("rime.lua")], b"owner = 'B'\n");
        assert_eq!(files[Path::new("lua/shared.lua")], b"return 'B'");
        assert_eq!(files[Path::new(CURRENT_SCHEMA)], b"public_b");
    }

    #[test]
    fn public_lua_packages_survive_publication_and_rebase_without_private_data() {
        let _serial = crate::wanxiang::TEST_SERIAL
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let root = tempfile::tempdir().unwrap();
        let sources = tempfile::tempdir().unwrap();
        for (id, lua) in [
            ("public_a", Some("A")),
            ("public_b", Some("B")),
            ("public_none", None),
        ] {
            let package = sources.path().join(id);
            std::fs::create_dir_all(package.join("lua")).unwrap();
            std::fs::write(
                package.join(format!("{id}.schema.yaml")),
                format!("schema: {{schema_id: {id}}}"),
            )
            .unwrap();
            if let Some(owner) = lua {
                std::fs::write(package.join("rime.lua"), format!("owner = '{owner}'\n")).unwrap();
                std::fs::write(package.join("lua/shared.lua"), format!("return '{owner}'"))
                    .unwrap();
            }
            std::fs::write(package.join("user.yaml"), "private: true").unwrap();
            std::fs::write(package.join(".private.json"), "private").unwrap();
            publish_activation_at(root.path(), Some(&package), None, &BTreeMap::new(), false)
                .unwrap();
        }
        let files = read_snapshot(root.path()).unwrap();
        let marker: serde_json::Value =
            serde_json::from_slice(&files[Path::new(keytao_core::ACTIVE_SCHEME_MANIFEST)]).unwrap();
        assert_eq!(marker["packages"].as_object().unwrap().len(), 3);
        assert_eq!(marker["root"], "");
        assert_eq!(files[Path::new("rime.lua")], b"owner = 'A'\n");
        assert!(!files.contains_key(Path::new("user.yaml")));
        assert!(!files.contains_key(Path::new(".private.json")));
        let runtime = tempfile::tempdir().unwrap();
        for (path, bytes) in &files {
            let output = runtime.path().join(path);
            std::fs::create_dir_all(output.parent().unwrap()).unwrap();
            std::fs::write(output, bytes).unwrap();
        }
        std::fs::create_dir(runtime.path().join("build")).unwrap();
        for id in ["public_a", "public_b", "public_none"] {
            std::fs::copy(
                runtime.path().join(format!("{id}.schema.yaml")),
                runtime.path().join(format!("build/{id}.schema.yaml")),
            )
            .unwrap();
        }
        keytao_core::rebase_active_scheme_manifest(runtime.path()).unwrap();
        std::fs::write(
            runtime.path().join("user.yaml"),
            "var: {previously_selected_schema: public_b}",
        )
        .unwrap();
        keytao_core::regenerate_active_rime_lua(runtime.path()).unwrap();
        assert_eq!(
            std::fs::read_to_string(runtime.path().join("rime.lua")).unwrap(),
            "owner = 'B'\n"
        );
        assert_eq!(
            std::fs::read_to_string(runtime.path().join("lua/shared.lua")).unwrap(),
            "return 'B'"
        );
        std::fs::write(
            runtime.path().join("user.yaml"),
            "var: {previously_selected_schema: public_none}",
        )
        .unwrap();
        assert_eq!(
            keytao_core::deployed_schema_id_from_dir(runtime.path()).as_deref(),
            Some("public_none")
        );
        keytao_core::regenerate_active_rime_lua(runtime.path()).unwrap();
        assert!(std::fs::read(runtime.path().join("rime.lua"))
            .unwrap_or_default()
            .is_empty());
        assert!(!runtime.path().join("lua/shared.lua").exists());
    }

    #[test]
    fn stored_selection_filters_public_registration_without_removing_dependencies() {
        let _serial = crate::wanxiang::TEST_SERIAL
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let root = tempfile::tempdir().unwrap();
        let package = tempfile::tempdir().unwrap();
        let sources = package.path().join("files");
        std::fs::create_dir(&sources).unwrap();
        for (name, content) in [
            (
                "default.custom.yaml",
                "patch: {schema_list: [{schema: keytao}, {schema: keytao_alt}]}",
            ),
            (
                "keytao.schema.yaml",
                "schema: {schema_id: keytao, name: Main}",
            ),
            (
                "keytao_alt.schema.yaml",
                "schema: {schema_id: keytao_alt, name: Alternate, dependencies: [reverse]}",
            ),
            (
                "reverse.schema.yaml",
                "schema: {schema_id: reverse, name: Reverse}",
            ),
        ] {
            std::fs::write(sources.join(name), content).unwrap();
        }
        std::fs::write(package.path().join("package.json"), serde_json::to_vec(&serde_json::json!({
            "key": "keytao", "origin": null, "installed_at": 0, "files": [],
            "selected_schemas": ["keytao_alt"], "scheme_key": "keytao", "version": "v1",
            "installed_at_unix": 0, "source": "official", "manifest": {}, "zip_sha256": "0".repeat(64)
        })).unwrap()).unwrap();
        publish_activation_at(root.path(), Some(&sources), None, &BTreeMap::new(), false).unwrap();
        let files = read_snapshot(root.path()).unwrap();
        assert_eq!(crate::scheme_files::parse_schema_list(std::str::from_utf8(&files[Path::new("default.custom.yaml")]).unwrap()), ["keytao_alt"]);
        assert!(files.contains_key(Path::new("reverse.schema.yaml")));
        assert!(files.contains_key(Path::new("keytao.schema.yaml")));
    }

    #[test]
    fn directory_identity_compares_resolved_paths_and_rejects_missing_paths() {
        let directory = tempfile::tempdir().unwrap();
        let child = directory.path().join("child");
        std::fs::create_dir(&child).unwrap();
        assert!(same_directory(directory.path(), &child.join("..")));
        assert!(!same_directory(directory.path(), &child));
        assert!(!same_directory(
            directory.path(),
            &directory.path().join("missing")
        ));
        #[cfg(unix)]
        {
            let link = directory.path().join("alias");
            std::os::unix::fs::symlink(&child, &link).unwrap();
            assert!(same_directory(&child, &link));
        }
    }

    #[test]
    fn main_package_overlap_preserves_installed_addon_sources_and_generated_customs() {
        let _serial = crate::wanxiang::TEST_SERIAL
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let root = tempfile::tempdir().unwrap();
        let package = tempfile::tempdir().unwrap();
        let addon = [
            (
                "easy_en.schema.yaml".into(),
                b"schema: {schema_id: easy_en, version: official}".to_vec(),
            ),
            ("easy_en.dict.yaml".into(), b"name: easy_en".to_vec()),
            ("lua/easy_en.lua".into(), b"-- official addon".to_vec()),
        ];
        let ownership: BTreeMap<String, String> = addon
            .iter()
            .map(|(path, _): &(PathBuf, Vec<u8>)| {
                (path.to_string_lossy().into_owned(), "easy_en".into())
            })
            .chain([("easy_en.custom.yaml".into(), "easy_en".into())])
            .collect();
        publish_at(root.path(), &addon, false).unwrap();
        std::fs::create_dir(package.path().join("lua")).unwrap();
        for (path, _) in &addon {
            std::fs::write(package.path().join(path), "bundled: obsolete").unwrap();
        }
        std::fs::write(
            package.path().join("easy_en.custom.yaml"),
            "patch: {bundled: obsolete}",
        )
        .unwrap();
        std::fs::write(
            package.path().join("keytao.schema.yaml"),
            "schema: {schema_id: keytao}",
        )
        .unwrap();
        std::fs::write(
            package.path().join("default.custom.yaml"),
            "patch: {schema_list: [{schema: keytao}, {schema: easy_en}]}",
        )
        .unwrap();
        publish_activation_at(root.path(), Some(package.path()), None, &ownership, false).unwrap();
        let installed = read_snapshot(root.path()).unwrap();
        for (path, bytes) in &addon {
            assert_eq!(installed[path], *bytes);
        }
        let generated = installed[Path::new("easy_en.custom.yaml")].clone();
        assert!(!std::str::from_utf8(&generated)
            .unwrap()
            .contains("obsolete"));
        publish_activation_at(root.path(), None, Some(package.path()), &ownership, false).unwrap();
        let remaining = read_snapshot(root.path()).unwrap();
        for (path, bytes) in &addon {
            assert_eq!(remaining[path], *bytes);
        }
        assert_eq!(remaining[Path::new("easy_en.custom.yaml")], generated);
        assert!(!remaining.contains_key(Path::new("keytao.schema.yaml")));
        assert_eq!(
            crate::scheme_files::parse_schema_list(
                std::str::from_utf8(&remaining[Path::new("default.custom.yaml")]).unwrap()
            ),
            ["easy_en"]
        );
    }

    #[test]
    fn durable_checkpoint_restores_pruned_generations_after_a_crash() {
        for initially_empty in [false, true] {
            let root = tempfile::tempdir().unwrap();
            let transaction = tempfile::tempdir().unwrap();
            if !initially_empty {
                let initial = BTreeMap::from([
                    (
                        "keytao.schema.yaml".into(),
                        b"schema: {schema_id: keytao}".to_vec(),
                    ),
                    ("build/keytao.schema.yaml".into(), b"compiled".to_vec()),
                    (LIBRIME_VERSION_FILE.into(), b"1.0".to_vec()),
                ]);
                store_snapshot(root.path(), &initial, false).unwrap();
                publish_at(
                    root.path(),
                    &[("extra.yaml".into(), b"pending: true".to_vec())],
                    false,
                )
                .unwrap();
            }
            let original = read_snapshot(root.path()).unwrap();
            let pointers = GenerationPointers::read(root.path()).unwrap();
            let checkpoint = checkpoint_at(root.path().into(), transaction.path()).unwrap();
            let journal = serde_json::to_vec(&checkpoint).unwrap();
            let replacement = BTreeMap::from([
                (
                    "replacement.schema.yaml".into(),
                    b"schema: {schema_id: replacement}".to_vec(),
                ),
                (LIBRIME_VERSION_FILE.into(), b"2.0".to_vec()),
            ]);
            store_snapshot(root.path(), &replacement, false).unwrap();
            prune_snapshots(root.path());
            assert!(
                pointers
                    .generations()
                    .all(|generation| !root.path().join(generation).exists())
            );
            let recovered: PublicSchemaCheckpoint = serde_json::from_slice(&journal).unwrap();
            recovered.restore(transaction.path()).unwrap();
            assert!(GenerationPointers::read(root.path()).unwrap() == pointers);
            assert_eq!(read_snapshot(root.path()).unwrap(), original);
            recovered.restore(transaction.path()).unwrap();
        }
    }

    #[test]
    fn directory_switch_and_delete_remove_all_package_sources_and_generated_customs() {
        let _serial = crate::wanxiang::TEST_SERIAL
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let root = tempfile::tempdir().unwrap();
        let first = tempfile::tempdir().unwrap();
        let second = tempfile::tempdir().unwrap();
        for (path, content) in [
            (
                "default.custom.yaml",
                "patch: {schema_list: [{schema: keytao_a}], menu/page_size: 6}",
            ),
            (
                "keytao_a.schema.yaml",
                "schema: {schema_id: keytao_a}\nengine: {filters: [lua_filter@*existing]}",
            ),
            ("keytao_a.dict.yaml", "name: keytao_a"),
            (
                "keytao_a.custom.yaml",
                "patch: {translator/dictionary: keytao_a}",
            ),
            ("unused.custom.yaml", "patch: {menu/page_size: 9}"),
            ("squirrel.custom.yaml", "frontend: macos"),
            ("weasel.custom.yaml", "frontend: windows"),
            ("keytao_a.user.yaml", "private: true"),
            ("rime.lua", "-- first package"),
        ] {
            std::fs::write(first.path().join(path), content).unwrap();
        }
        std::fs::write(
            second.path().join("other.schema.yaml"),
            "schema: {schema_id: other}",
        )
        .unwrap();
        publish_at(
            root.path(),
            &[(
                "easy_en.schema.yaml".into(),
                b"schema: {schema_id: easy_en}".to_vec(),
            )],
            false,
        )
        .unwrap();
        publish_activation_at(
            root.path(),
            Some(first.path()),
            None,
            &BTreeMap::new(),
            false,
        )
        .unwrap();
        let files = read_snapshot(root.path()).unwrap();
        for name in [
            "squirrel.custom.yaml",
            "weasel.custom.yaml",
            "keytao_a.user.yaml",
        ] {
            assert!(!files.contains_key(Path::new(name)), "{name}");
        }
        let custom = std::str::from_utf8(&files[Path::new("keytao_a.custom.yaml")]).unwrap();
        assert!(custom.contains("# keytao-generated begin v1"));
        assert!(files.contains_key(Path::new(crate::remove_filter::SCRIPT_PATH)));
        publish_activation_at(
            root.path(),
            Some(second.path()),
            Some(first.path()),
            &BTreeMap::new(),
            false,
        )
        .unwrap();
        let files = read_snapshot(root.path()).unwrap();
        for name in [
            "keytao_a.schema.yaml",
            "keytao_a.dict.yaml",
            "keytao_a.custom.yaml",
            "unused.custom.yaml",
            crate::remove_filter::SCRIPT_PATH,
        ] {
            assert!(!files.contains_key(Path::new(name)), "{name}");
        }
        assert!(files.get(Path::new("rime.lua")).is_none_or(Vec::is_empty));
        let config = std::str::from_utf8(&files[Path::new("default.custom.yaml")]).unwrap();
        assert_eq!(
            crate::scheme_files::parse_schema_list(config),
            ["easy_en", "other"]
        );
        assert!(!config.contains("menu/page_size"));
        assert!(files.contains_key(Path::new("easy_en.custom.yaml")));
        publish_activation_at(
            root.path(),
            None,
            Some(second.path()),
            &BTreeMap::new(),
            false,
        )
        .unwrap();
        let files = read_snapshot(root.path()).unwrap();
        assert!(!files.contains_key(Path::new("other.schema.yaml")));
        let config = std::str::from_utf8(&files[Path::new("default.custom.yaml")]).unwrap();
        assert_eq!(crate::scheme_files::parse_schema_list(config), ["easy_en"]);
    }

    #[cfg(unix)]
    #[test]
    fn directory_publication_rejects_symbolic_links_without_changing_pointers() {
        let _serial = crate::wanxiang::TEST_SERIAL
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let root = tempfile::tempdir().unwrap();
        let package = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        std::fs::write(outside.path().join("outside.yaml"), "outside: true").unwrap();
        std::os::unix::fs::symlink(outside.path(), package.path().join("escape")).unwrap();
        assert!(
            publish_activation_at(root.path(), Some(package.path()), None, &BTreeMap::new(), false)
                .is_err()
        );
        assert!(GenerationPointers::read(root.path()).unwrap() == GenerationPointers::default());
    }

    #[test]
    fn public_build_preserves_skipped_schemas_for_prebuilt_validation() {
        let root = tempfile::tempdir().unwrap();
        publish_at(
            root.path(),
            &[
                (
                    "default.custom.yaml".into(),
                    b"patch: {schema_list: [{schema: keytao_broken}, {schema: keytao_good}]}"
                        .to_vec(),
                ),
                (
                    "keytao_broken.schema.yaml".into(),
                    b"schema: {schema_id: keytao_broken}".to_vec(),
                ),
                (
                    "keytao_good.schema.yaml".into(),
                    b"schema: {schema_id: keytao_good}".to_vec(),
                ),
            ],
            false,
        )
        .unwrap();
        let warning = "方案 keytao_broken 编译失败，已跳过：copy on write failed; incompatible node type: commit";
        deploy_and_publish_at(root.path(), "1.0", Path::new(""), false, |stage| {
            std::fs::create_dir(stage.join("build")).unwrap();
            std::fs::write(
                stage.join("build/keytao_good.schema.yaml"),
                "schema: {schema_id: keytao_good}",
            )
            .unwrap();
            std::fs::write(
                stage.join("build/default.yaml"),
                "schema_list: [{schema: keytao_good}]",
            )
            .unwrap();
            std::fs::write(
                stage.join("build/.keytao-skipped-schemas.json"),
                serde_json::to_vec(&serde_json::json!({ "keytao_broken": warning })).unwrap(),
            )
            .unwrap();
            keytao_core::complete_deployment(stage)
        })
        .unwrap();
        let generation = read_generation(root.path()).unwrap().unwrap();
        let snapshot = root.path().join(generation);
        assert_eq!(
            keytao_core::deployment_warning(&snapshot).as_deref(),
            Some(warning)
        );
        assert!(!root.path().join(PUBLIC_BUILD_KEY_FILE).exists());
        assert!(deploy_and_publish_at(root.path(), "1.0", Path::new(""), false, |_| {
            Err("retry skipped schemas".into())
        }).is_err());
        let state = keytao_core::schema_install_state(&snapshot);
        assert!(state.installed);
        assert_eq!(state.schemas, ["keytao_good"]);
        keytao_core::complete_deployment(&snapshot).unwrap();
        assert!(keytao_core::schema_install_state(&snapshot).deployed);
        assert_eq!(
            keytao_core::deployed_schema_id_from_dir(&snapshot).as_deref(),
            Some("keytao_good")
        );
        for path in [
            "build/.other.json",
            ".private/build/.keytao-skipped-schemas.json",
            "user.yaml",
            "log/errors.txt",
        ] {
            assert!(!is_public_asset(Path::new(path)), "{path}");
        }
    }

    #[test]
    fn removing_package_clears_public_sources_and_activates_an_empty_schema_list() {
        for keep_addon in [false, true] {
            let root = tempfile::tempdir().unwrap();
            let config = format!(
                "patch:\n  schema_list:\n    - schema: keytao6\n    - schema: auxiliary\n{}",
                if keep_addon {
                    "    - schema: easy_en\n"
                } else {
                    ""
                }
            );
            let package_paths = [
                "keytao6.schema.yaml",
                "auxiliary.schema.yaml",
                "keytao.dict.yaml",
                "lua/main.lua",
            ]
            .map(PathBuf::from);
            let mut initial = BTreeMap::from([
                ("default.custom.yaml".into(), config.into_bytes()),
                ("easy_en.schema.yaml".into(), b"addon source".to_vec()),
                ("easy_en.dict.yaml".into(), b"addon dictionary".to_vec()),
                (
                    "build/keytao6.schema.yaml".into(),
                    b"compiled schema".to_vec(),
                ),
                (LIBRIME_VERSION_FILE.into(), b"1.0".to_vec()),
            ]);
            for path in &package_paths {
                initial.insert(path.clone(), b"package source".to_vec());
            }
            store_snapshot(root.path(), &initial, false).unwrap();
            let previous = GenerationPointers::read(root.path()).unwrap();
            for id in ["keytao6", "auxiliary"] {
                remove_schema_at(root.path(), id, &package_paths, false).unwrap();
            }
            let files = read_snapshot(root.path()).unwrap();
            let config = std::str::from_utf8(&files[Path::new("default.custom.yaml")]).unwrap();
            assert_eq!(
                crate::scheme_files::parse_schema_list(config),
                if keep_addon { vec!["easy_en"] } else { vec![] }
            );
            for path in &package_paths {
                assert!(!files.contains_key(path), "{path:?}");
            }
            assert_eq!(files[Path::new("easy_en.schema.yaml")], b"addon source");
            assert_eq!(files[Path::new("easy_en.dict.yaml")], b"addon dictionary");
            assert!(!files.keys().any(|path| path.starts_with("build")));
            let pointers = GenerationPointers::read(root.path()).unwrap();
            if keep_addon {
                assert_eq!(pointers.current, previous.current);
                assert!(pointers.pending.is_some());
            } else {
                assert_ne!(pointers.current, previous.current);
                assert!(pointers.pending.is_none());
            }
        }
    }

    #[test]
    fn runtime_error_details_preserve_long_unicode_messages_without_string_truncation() {
        let error = format!("compile: {} dictionary failed", "词典🦀".repeat(130));
        let details = public_error_details(&error);
        assert!(details.iter().all(|chunk| chunk.chars().count() <= 128));
        assert_eq!(details.concat(), error);
        if let Some(home) = dirs::home_dir() {
            let error = format!("{}{} dictionary failed", "x".repeat(127), home.display());
            let details = public_error_details(&error).concat();
            assert_eq!(
                details,
                format!("{}<user> dictionary failed", "x".repeat(127))
            );
        }
    }

    #[test]
    fn updated_main_sources_wait_for_compile_without_replacing_the_previous_generation() {
        let root = tempfile::tempdir().unwrap();
        let previous = BTreeMap::from([
            (
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao}".to_vec(),
            ),
            (
                "build/keytao.schema.yaml".into(),
                b"previous compiled schema".to_vec(),
            ),
            (LIBRIME_VERSION_FILE.into(), b"1.0".to_vec()),
        ]);
        store_snapshot(root.path(), &previous, false).unwrap();
        let current = std::fs::read(root.path().join("current.txt")).unwrap();
        let current_snapshot = root.path().join(std::str::from_utf8(&current).unwrap());
        publish_at(
            root.path(),
            &[(
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao, version: '2'}".to_vec(),
            )],
            false,
        )
        .unwrap();
        let pending = std::fs::read(root.path().join("pending.txt")).unwrap();
        let result = deploy_and_publish_at(root.path(), "1.0", Path::new(""), false, |_| {
            Err("new main scheme compile failed".into())
        });
        assert_eq!(result, Err("compile: new main scheme compile failed".into()));
        assert_eq!(
            std::fs::read(root.path().join("current.txt")).unwrap(),
            current
        );
        assert_eq!(
            std::fs::read(root.path().join("pending.txt")).unwrap(),
            pending
        );
        for (path, bytes) in previous {
            assert_eq!(std::fs::read(current_snapshot.join(path)).unwrap(), bytes);
        }
        assert!(
            !read_snapshot(root.path())
                .unwrap()
                .contains_key(Path::new(LIBRIME_VERSION_FILE))
        );
    }

    #[test]
    fn dependency_escape_is_rejected_before_compile_and_keeps_current_generation() {
        let root = tempfile::tempdir().unwrap();
        let initial = BTreeMap::from([
            (
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao}".to_vec(),
            ),
            (
                "build/keytao.schema.yaml".into(),
                b"previous compiled schema".to_vec(),
            ),
            (LIBRIME_VERSION_FILE.into(), b"1.0".to_vec()),
        ]);
        store_snapshot(root.path(), &initial, false).unwrap();
        let current = std::fs::read(root.path().join("current.txt")).unwrap();
        publish_at(
            root.path(),
            &[(
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao, dependencies: ['../secret']}".to_vec(),
            )],
            false,
        )
        .unwrap();
        let result = deploy_and_publish_at(root.path(), "1.0", Path::new(""), false, |_| {
            panic!("invalid dependency must not reach librime")
        });
        assert_eq!(
            result,
            Err("prepare-dependencies: invalid public schema path: ../secret.schema.yaml".into())
        );
        assert_eq!(
            std::fs::read(root.path().join("current.txt")).unwrap(),
            current
        );
    }

    #[test]
    fn public_build_omits_only_dependencies_absent_from_its_sources() {
        let root = tempfile::tempdir().unwrap();
        publish_at(
            root.path(),
            &[
                (
                    "default.custom.yaml".into(),
                    b"patch: {schema_list: [{schema: keytao}]}".to_vec(),
                ),
                (
                    "keytao.schema.yaml".into(),
                    b"schema:\n  schema_id: keytao\n  dependencies: [luna_quanpin, easy_en]\n"
                        .to_vec(),
                ),
                (
                    "easy_en.schema.yaml".into(),
                    b"schema: {schema_id: easy_en}".to_vec(),
                ),
            ],
            false,
        )
        .unwrap();
        deploy_and_publish_at(root.path(), "1.0", Path::new(""), false, |stage| {
            let schema: serde_yaml::Value =
                serde_yaml::from_slice(&std::fs::read(stage.join("keytao.schema.yaml")).unwrap())
                    .unwrap();
            assert_eq!(
                schema["schema"]["dependencies"],
                serde_yaml::from_str::<serde_yaml::Value>("[easy_en]").unwrap()
            );
            assert!(!stage.join("luna_quanpin.schema.yaml").exists());
            std::fs::create_dir(stage.join("build")).unwrap();
            std::fs::write(
                stage.join("build/keytao.schema.yaml"),
                "compiled public schema",
            )
            .unwrap();
            Ok(())
        })
        .unwrap();
        assert!(
            read_snapshot(root.path())
                .unwrap()
                .contains_key(Path::new("build/keytao.schema.yaml"))
        );
    }

    #[cfg(not(target_os = "windows"))]
    #[test]
    fn public_acl_failure_preserves_the_protected_generation() {
        let root = tempfile::tempdir().unwrap();
        publish_at(
            root.path(),
            &[(
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao}".to_vec(),
            )],
            false,
        )
        .unwrap();
        let generation = read_generation(root.path()).unwrap();
        let result = deploy_and_publish_at(root.path(), "1.0", Path::new(""), true, |stage| {
            std::fs::create_dir(stage.join("build")).unwrap();
            std::fs::write(
                stage.join("build/keytao.schema.yaml"),
                "compiled public schema",
            )
            .unwrap();
            Ok(())
        });
        assert_eq!(
            result,
            Err("publish: public schema ACLs require Windows".into())
        );
        assert_eq!(read_generation(root.path()).unwrap(), generation);
    }

    #[test]
    fn lssp_repeated_patch_keys_survive_public_dependency_preparation() {
        let root = tempfile::tempdir().unwrap();
        let source = "schema: {schema_id: triple_pinyin_lssp, dependencies: [lssp_stroke]}\npreedit:\n  __patch: {__append: [one]}\n  __patch: {__append: [two]}\n";
        std::fs::write(root.path().join("triple_pinyin_lssp.schema.yaml"), source).unwrap();
        std::fs::write(
            root.path().join("lssp_stroke.schema.yaml"),
            "schema: {schema_id: lssp_stroke}",
        )
        .unwrap();
        trim_missing_dependencies(root.path()).unwrap();
        assert_eq!(
            std::fs::read_to_string(root.path().join("triple_pinyin_lssp.schema.yaml")).unwrap(),
            source
        );
    }

    #[test]
    fn publishing_addon_dependencies_registers_only_the_main_schema() {
        let root = tempfile::tempdir().unwrap();
        publish_at(
            root.path(),
            &[(
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao}".to_vec(),
            )],
            false,
        )
        .unwrap();
        publish_at(
            root.path(),
            &[
                (
                    "rime_ice.schema.yaml".into(),
                    b"schema: {schema_id: rime_ice, dependencies: [melt_eng, radical_pinyin]}"
                        .to_vec(),
                ),
                (
                    "melt_eng.schema.yaml".into(),
                    b"schema: {schema_id: melt_eng}".to_vec(),
                ),
                (
                    "radical_pinyin.schema.yaml".into(),
                    b"schema: {schema_id: radical_pinyin}".to_vec(),
                ),
                (
                    "lua/rime_ice/lunar.db".into(),
                    b"public lunar database".to_vec(),
                ),
                (
                    "rime_mint.schema.yaml".into(),
                    b"schema: {schema_id: rime_mint, dependencies: [rime_mint_melt_eng]}".to_vec(),
                ),
                (
                    "rime_mint_melt_eng.schema.yaml".into(),
                    b"schema: {schema_id: rime_mint_melt_eng}".to_vec(),
                ),
                (
                    "rime_frost.schema.yaml".into(),
                    b"schema: {schema_id: rime_frost, dependencies: [rime_frost_melt_eng]}"
                        .to_vec(),
                ),
                (
                    "rime_frost_melt_eng.schema.yaml".into(),
                    b"schema: {schema_id: rime_frost_melt_eng}".to_vec(),
                ),
                ("zh-moqi.gram".into(), b"public grammar model".to_vec()),
                (
                    "triple_pinyin_lssp.schema.yaml".into(),
                    b"schema: {schema_id: triple_pinyin_lssp, dependencies: [lssp_stroke]}\npreedit:\n  __patch: {__append: [one]}\n  __patch: {__append: [two]}\n".to_vec(),
                ),
                (
                    "lssp_stroke.schema.yaml".into(),
                    b"schema: {schema_id: lssp_stroke}".to_vec(),
                ),
            ],
            false,
        )
        .unwrap();
        let files = read_snapshot(root.path()).unwrap();
        let config = std::str::from_utf8(&files[Path::new("default.custom.yaml")]).unwrap();
        assert_eq!(
            crate::scheme_files::parse_schema_list(config),
            [
                "keytao",
                "rime_ice",
                "rime_mint",
                "rime_frost",
                "triple_pinyin_lssp"
            ]
        );
        for dependency in [
            "melt_eng.schema.yaml",
            "radical_pinyin.schema.yaml",
            "rime_mint_melt_eng.schema.yaml",
            "rime_frost_melt_eng.schema.yaml",
            "lssp_stroke.schema.yaml",
        ] {
            assert!(files.contains_key(Path::new(dependency)));
        }
        assert_eq!(
            files[Path::new("lua/rime_ice/lunar.db")],
            b"public lunar database"
        );
        assert_eq!(files[Path::new("zh-moqi.gram")], b"public grammar model");
    }

    #[test]
    fn repeated_deploys_reuse_generation_and_prune_old_snapshots() {
        let root = tempfile::tempdir().unwrap();
        publish_at(
            root.path(),
            &[(
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao}".to_vec(),
            )],
            false,
        )
        .unwrap();
        let sources = read_generation(root.path()).unwrap().unwrap();
        let unrelated = root.path().join("unrelated");
        std::fs::create_dir(&unrelated).unwrap();
        let mut generation = None;
        for _ in 0..3 {
            deploy_and_publish_at(root.path(), "1.0", Path::new(""), false, |stage| {
                let modified = std::fs::metadata(stage.join("keytao.schema.yaml"))
                    .unwrap()
                    .modified()
                    .unwrap();
                assert_eq!(
                    modified,
                    std::time::UNIX_EPOCH + std::time::Duration::from_secs(1)
                );
                std::fs::create_dir(stage.join("build")).unwrap();
                std::fs::write(
                    stage.join("build/keytao.schema.yaml"),
                    format!("__build_info: {{timestamps: {{keytao: {modified:?}}}}}"),
                )
                .unwrap();
                Ok(())
            })
            .unwrap();
            let current = read_generation(root.path()).unwrap();
            if let Some(previous) = &generation {
                assert_eq!(previous, &current);
            }
            generation = Some(current);
            assert!(!root.path().join(&sources).exists());
            assert_eq!(std::fs::read_dir(root.path()).unwrap().count(), 4);
            assert!(unrelated.is_dir());
        }
    }

    #[test]
    fn pruning_keeps_live_rollback_backups_and_reclaims_abandoned_ones() {
        let root = tempfile::tempdir().unwrap();
        publish_at(
            root.path(),
            &[("first.txt".into(), b"first".to_vec())],
            false,
        )
        .unwrap();
        let previous = read_generation(root.path()).unwrap().unwrap();
        let backup = tempfile::Builder::new()
            .prefix(".rollback-")
            .tempdir_in(root.path())
            .unwrap();
        let lease = std::fs::File::create(backup.path().join("lease")).unwrap();
        lease.lock().unwrap();
        GenerationPointers::read(root.path())
            .unwrap()
            .write(backup.path())
            .unwrap();
        let abandoned = tempfile::Builder::new()
            .prefix(".rollback-")
            .tempdir_in(root.path())
            .unwrap();
        std::fs::write(abandoned.path().join("lease"), b"").unwrap();
        let abandoned = abandoned.keep();
        publish_at(
            root.path(),
            &[("second.txt".into(), b"second".to_vec())],
            false,
        )
        .unwrap();
        assert!(backup.path().is_dir());
        assert!(root.path().join(&previous).is_dir());
        assert!(!abandoned.exists());
        drop(lease);
        drop(backup);
        prune_snapshots(root.path());
        assert!(!root.path().join(previous).exists());
    }

    #[test]
    fn existing_public_snapshot_is_reused_and_partial_writes_are_repaired() {
        let root = tempfile::tempdir().unwrap();
        let files = BTreeMap::from([
            ("keytao.schema.yaml".into(), b"schema source".to_vec()),
            (
                "build/keytao.schema.yaml".into(),
                b"compiled schema".to_vec(),
            ),
            (LIBRIME_VERSION_FILE.into(), b"1.0".to_vec()),
        ]);
        store_snapshot(root.path(), &files, false).unwrap();
        let generation = read_generation(root.path()).unwrap().unwrap();
        let snapshot = root.path().join(&generation);
        for path in files.keys() {
            std::fs::File::options()
                .write(true)
                .open(snapshot.join(path))
                .unwrap()
                .set_modified(std::time::UNIX_EPOCH)
                .unwrap();
        }
        store_snapshot(root.path(), &files, false).unwrap();
        for path in files.keys() {
            assert_eq!(
                std::fs::metadata(snapshot.join(path))
                    .unwrap()
                    .modified()
                    .unwrap(),
                std::time::UNIX_EPOCH
            );
        }
        std::fs::remove_file(snapshot.join("build/keytao.schema.yaml")).unwrap();
        store_snapshot(root.path(), &files, false).unwrap();
        assert_eq!(read_snapshot(root.path()).unwrap(), files);
        assert_eq!(
            read_generation(root.path()).unwrap().as_deref(),
            Some(generation.as_str())
        );
    }

    #[test]
    fn compiled_publication_uses_only_clean_public_sources_and_fails_closed() {
        let root = tempfile::tempdir().unwrap();
        let mut files = BTreeMap::from([
            (
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao}".to_vec(),
            ),
            ("build/old.table.bin".into(), b"obsolete artifact".to_vec()),
            (LIBRIME_VERSION_FILE.into(), b"old version".to_vec()),
        ]);
        store_snapshot(root.path(), &files, false).unwrap();
        let before = std::fs::read(root.path().join("current.txt")).unwrap();
        let failure = deploy_and_publish_at(root.path(), "1.0", Path::new(""), false, |stage| {
            assert!(!stage.join("build").exists());
            assert!(!stage.join("keytao.userdb").exists());
            assert_eq!(
                std::fs::read(stage.join("keytao.schema.yaml")).unwrap(),
                files[Path::new("keytao.schema.yaml")]
            );
            Err("public compile failed".into())
        });
        assert_eq!(failure, Err("compile: public compile failed".into()));
        assert_eq!(
            std::fs::read(root.path().join("current.txt")).unwrap(),
            before
        );
        deploy_and_publish_at(root.path(), "1.0", Path::new(""), false, |stage| {
            assert!(!stage.join("build").exists());
            std::fs::create_dir(stage.join("build")).unwrap();
            std::fs::write(
                stage.join("build/keytao.schema.yaml"),
                "compiled public schema",
            )
            .unwrap();
            std::fs::write(
                stage.join("build/keytao.table.bin"),
                "compiled public words",
            )
            .unwrap();
            std::fs::create_dir(stage.join("build/private.userdb")).unwrap();
            std::fs::write(stage.join("build/private.userdb/LOG"), "private").unwrap();
            Ok(())
        })
        .unwrap();
        files = read_snapshot(root.path()).unwrap();
        assert_eq!(files[Path::new(LIBRIME_VERSION_FILE)], b"1.0");
        assert_eq!(
            files[Path::new("build/keytao.table.bin")],
            b"compiled public words"
        );
        assert!(!files.contains_key(Path::new("build/old.table.bin")));
        assert!(!files.contains_key(Path::new("build/private.userdb/LOG")));
        assert!(
            !root
                .path()
                .join(std::str::from_utf8(&before).unwrap())
                .exists()
        );

        publish_at(
            root.path(),
            &[(
                keytao_core::SCHEMA_SWITCH_REQUEST_FILE.into(),
                b"{}".to_vec(),
            )],
            false,
        )
        .unwrap();
        assert!(
            read_snapshot(root.path())
                .unwrap()
                .contains_key(Path::new(LIBRIME_VERSION_FILE))
        );
        publish_at(
            root.path(),
            &[(
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao, version: '2'}".to_vec(),
            )],
            false,
        )
        .unwrap();
        assert!(
            !read_snapshot(root.path())
                .unwrap()
                .keys()
                .any(|path| path.starts_with("build"))
        );
    }

    fn compile_public_fixture(stage: &Path) -> Result<(), String> {
        assert!(!stage.join("build").exists());
        std::fs::create_dir(stage.join("build")).unwrap();
        std::fs::write(stage.join("build/keytao.schema.yaml"), "compiled schema").unwrap();
        Ok(())
    }

    #[test]
    fn public_build_key_covers_sources_versions_shared_data_and_selection() {
        let shared = tempfile::tempdir().unwrap();
        let other_shared = tempfile::tempdir().unwrap();
        let mut files = BTreeMap::from([
            (
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao}".to_vec(),
            ),
            (
                "default.custom.yaml".into(),
                b"patch: {schema_list: [{schema: keytao}]}".to_vec(),
            ),
        ]);
        let key = public_build_key(&files, "1.0", shared.path(), "2.0").unwrap();
        assert_eq!(
            public_build_key(&files, "1.0", shared.path(), "2.0").unwrap(),
            key
        );
        for (rime, app, dir) in [
            ("1.1", "2.0", shared.path()),
            ("1.0", "2.1", shared.path()),
            ("1.0", "2.0", other_shared.path()),
        ] {
            assert_ne!(public_build_key(&files, rime, dir, app).unwrap(), key);
        }
        for path in [
            "keytao.schema.yaml",
            "lua/helper.lua",
            "keytao-ime.json",
            "default.custom.yaml",
        ] {
            let mut changed = files.clone();
            changed.insert(
                path.into(),
                b"patch: {schema_list: [{schema: another}]}".to_vec(),
            );
            assert_ne!(
                public_build_key(&changed, "1.0", shared.path(), "2.0").unwrap(),
                key,
                "{path}"
            );
        }
        files.insert("build/keytao.schema.yaml".into(), b"output".to_vec());
        assert_eq!(
            public_build_key(&files, "1.0", shared.path(), "2.0").unwrap(),
            key
        );
        std::fs::create_dir(shared.path().join("nested")).unwrap();
        let path = shared.path().join("nested/.version");
        std::fs::write(&path, "one").unwrap();
        let first = public_build_key(&files, "1.0", shared.path(), "2.0").unwrap();
        assert_ne!(first, key);
        let modified = std::fs::metadata(&path).unwrap().modified().unwrap();
        std::fs::write(&path, "two").unwrap();
        std::fs::File::options()
            .write(true)
            .open(&path)
            .unwrap()
            .set_modified(modified)
            .unwrap();
        assert_ne!(
            public_build_key(&files, "1.0", shared.path(), "2.0").unwrap(),
            first
        );
        std::fs::remove_file(path).unwrap();
        assert_eq!(
            public_build_key(&files, "1.0", shared.path(), "2.0").unwrap(),
            key
        );
    }

    #[test]
    fn public_build_cache_requires_success_without_pending_and_rebuilds_changed_inputs() {
        let root = tempfile::tempdir().unwrap();
        let shared = tempfile::tempdir().unwrap();
        let calls = std::cell::Cell::new(0);
        let compile = |stage: &Path| {
            calls.set(calls.get() + 1);
            compile_public_fixture(stage)
        };
        publish_at(
            root.path(),
            &[(
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao}".to_vec(),
            )],
            false,
        )
        .unwrap();
        deploy_and_publish_at(root.path(), "1.0", shared.path(), false, &compile).unwrap();
        let receipt = std::fs::read(root.path().join(PUBLIC_BUILD_KEY_FILE)).unwrap();
        deploy_and_publish_at(root.path(), "1.0", shared.path(), false, |_| {
            panic!("unchanged inputs must skip compile")
        })
        .unwrap();
        assert_eq!(
            std::fs::read(root.path().join(PUBLIC_BUILD_KEY_FILE)).unwrap(),
            receipt
        );

        let mut pointers = GenerationPointers::read(root.path()).unwrap();
        pointers.pending = pointers.current.clone();
        pointers.write(root.path()).unwrap();
        assert!(
            deploy_and_publish_at(root.path(), "1.0", shared.path(), false, |_| Err(
                "pending compile failed".into()
            ))
            .is_err()
        );
        assert!(!root.path().join(PUBLIC_BUILD_KEY_FILE).exists());
        pointers.pending = None;
        pointers.write(root.path()).unwrap();
        deploy_and_publish_at(root.path(), "1.0", shared.path(), false, &compile).unwrap();
        assert_eq!(calls.get(), 2);

        // Even a restored old success cannot hide a failed attempt with new inputs.
        assert!(
            deploy_and_publish_at(root.path(), "2.0", shared.path(), false, |_| Err(
                "compile failed".into()
            ))
            .is_err()
        );
        deploy_and_publish_at(root.path(), "1.0", shared.path(), false, &compile).unwrap();
        assert_eq!(calls.get(), 3);
        std::fs::write(shared.path().join("default.yaml"), "config_version: '2'").unwrap();
        deploy_and_publish_at(root.path(), "1.0", shared.path(), false, &compile).unwrap();
        assert_eq!(calls.get(), 4);
        deploy_and_publish_at(root.path(), "2.0", shared.path(), false, |stage| {
            std::fs::write(shared.path().join("default.yaml"), "config_version: '3'").unwrap();
            compile_public_fixture(stage)
        })
        .unwrap();
        assert!(!root.path().join(PUBLIC_BUILD_KEY_FILE).exists());
        publish_at(
            root.path(),
            &[(
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao, version: '2'}".to_vec(),
            )],
            false,
        )
        .unwrap();
        deploy_and_publish_at(root.path(), "1.0", shared.path(), false, |stage| {
            assert!(
                std::fs::read_to_string(stage.join("keytao.schema.yaml"))
                    .unwrap()
                    .contains("version: '2'")
            );
            compile(stage)
        })
        .unwrap();
        assert_eq!(calls.get(), 5);
        let generation = read_generation(root.path()).unwrap().unwrap();
        std::fs::remove_file(
            root.path()
                .join(generation)
                .join("build/keytao.schema.yaml"),
        )
        .unwrap();
        deploy_and_publish_at(root.path(), "1.0", shared.path(), false, &compile).unwrap();
        assert_eq!(calls.get(), 6);
    }

    #[cfg(not(target_os = "windows"))]
    #[test]
    fn failed_public_publish_cannot_seed_the_build_cache() {
        let root = tempfile::tempdir().unwrap();
        publish_at(
            root.path(),
            &[(
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao}".to_vec(),
            )],
            false,
        )
        .unwrap();
        assert!(
            deploy_and_publish_at(
                root.path(),
                "1.0",
                Path::new(""),
                true,
                compile_public_fixture
            )
            .is_err()
        );
        assert!(!root.path().join(PUBLIC_BUILD_KEY_FILE).exists());
        deploy_and_publish_at(
            root.path(),
            "1.0",
            Path::new(""),
            false,
            compile_public_fixture,
        )
        .unwrap();
    }

    #[test]
    fn incoming_builds_cannot_forge_a_stamp_and_candidate_changes_invalidate_builds() {
        let root = tempfile::tempdir().unwrap();
        publish_at(
            root.path(),
            &[
                (
                    "keytao.schema.yaml".into(),
                    b"schema: {schema_id: keytao}".to_vec(),
                ),
                (LIBRIME_VERSION_FILE.into(), b"forged".to_vec()),
            ],
            false,
        )
        .unwrap();
        let mut files = read_snapshot(root.path()).unwrap();
        assert!(!files.contains_key(Path::new(LIBRIME_VERSION_FILE)));
        files.insert(LIBRIME_VERSION_FILE.into(), b"1.0".to_vec());
        store_snapshot(root.path(), &files, false).unwrap();
        publish_at(
            root.path(),
            &[(
                "keytao-ime.json".into(),
                br#"{"candidatePageSize":7}"#.to_vec(),
            )],
            false,
        )
        .unwrap();
        let files = read_snapshot(root.path()).unwrap();
        assert!(files.contains_key(Path::new("keytao.custom.yaml")));
        assert!(!files.contains_key(Path::new(LIBRIME_VERSION_FILE)));

        let empty = tempfile::tempdir().unwrap();
        publish_at(
            empty.path(),
            &[("keytao-ime.json".into(), b"{}".to_vec())],
            false,
        )
        .unwrap();
        deploy_and_publish_at(empty.path(), "1.0", Path::new(""), false, |_| {
            panic!("no public schemas to compile")
        })
        .unwrap();
    }

    #[test]
    fn public_packages_reject_escape_paths_and_never_publish_private_runtime_files() {
        for path in [
            "../secret.yaml",
            "C:\\secret.yaml",
            "\\secret.yaml",
            "config.yaml:stream",
        ] {
            assert!(checked_relative(Path::new(path)).is_err(), "{path}");
        }
        for path in [
            "user.yaml",
            "installation.yaml",
            "keytao.userdb/LOG",
            "log/host.txt",
            ".private.yaml",
            "plugin.dll",
        ] {
            assert!(!is_public_asset(Path::new(path)), "{path}");
        }
        assert!(is_public_asset(Path::new("lua/english.lua")));
        assert!(is_public_asset(Path::new("zh-moqi.gram")));
        assert!(!is_public_asset(Path::new("private.gram")));
        assert!(is_public_asset(Path::new("build/keytao.table.bin")));
        assert!(is_public_asset(Path::new(
            keytao_core::SCHEMA_SWITCH_REQUEST_FILE
        )));
        assert!(!is_public_asset(Path::new(
            keytao_core::SCHEMA_SWITCH_APPLIED_FILE
        )));
    }

    #[test]
    fn publishing_an_addon_keeps_the_prior_public_schema_and_excludes_userdb() {
        let root = std::env::temp_dir().join(format!(
            "keytao-public-schema-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        publish_at(
            &root,
            &[
                (
                    "default.custom.yaml".into(),
                    b"patch:\n  schema_list:\n    - schema: keytao\n".to_vec(),
                ),
                (
                    "keytao.schema.yaml".into(),
                    b"schema: {schema_id: keytao}".to_vec(),
                ),
                ("keytao.userdb/LOG".into(), b"private".to_vec()),
                (
                    keytao_core::SCHEMA_SWITCH_REQUEST_FILE.into(),
                    br#"{"generation":1,"options":{"mars":false}}"#.to_vec(),
                ),
                (
                    keytao_core::SCHEMA_SWITCH_APPLIED_FILE.into(),
                    b"1".to_vec(),
                ),
            ],
            false,
        )
        .unwrap();
        let first = std::fs::read_to_string(root.join("current.txt")).unwrap();
        publish_at(
            &root,
            &[(
                "easy_en.schema.yaml".into(),
                b"schema: {schema_id: easy_en}".to_vec(),
            )],
            false,
        )
        .unwrap();
        let files = read_snapshot(&root).unwrap();
        assert!(files.contains_key(Path::new("keytao.schema.yaml")));
        assert!(files.contains_key(Path::new("easy_en.schema.yaml")));
        assert!(!files.contains_key(Path::new("keytao.userdb/LOG")));
        assert_eq!(
            files[Path::new(keytao_core::SCHEMA_SWITCH_REQUEST_FILE)],
            br#"{"generation":1,"options":{"mars":false}}"#
        );
        assert!(!files.contains_key(Path::new(keytao_core::SCHEMA_SWITCH_APPLIED_FILE)));
        assert!(!root.join(first).exists());
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn public_activation_preserves_sanitized_user_dict_headers_and_stubs_missing_user_imports() {
        let root = tempfile::tempdir().unwrap();
        let package = tempfile::tempdir().unwrap();
        let sources = package.path().join("files");
        std::fs::create_dir(&sources).unwrap();
        std::fs::write(
            sources.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: keytao\n    - schema: keytao-dz\n",
        )
        .unwrap();
        std::fs::write(
            sources.join("keytao.schema.yaml"),
            "schema: {schema_id: keytao, name: 键道6}\ntranslator: {dictionary: keytao.extended}\n",
        )
        .unwrap();
        std::fs::write(
            sources.join("keytao-dz.schema.yaml"),
            "schema: {schema_id: keytao-dz, name: 键道6单字}\ntranslator: {dictionary: keytao-dz.extended}\n",
        )
        .unwrap();
        std::fs::write(
            sources.join("keytao.extended.dict.yaml"),
            "---\nname: keytao.extended\nimport_tables:\n  - keytao.user\n...\n",
        )
        .unwrap();
        std::fs::write(
            sources.join("keytao-dz.extended.dict.yaml"),
            "---\nname: keytao-dz.extended\nimport_tables:\n  - keytao.user\n  - extra.user\n...\n",
        )
        .unwrap();
        std::fs::write(
            sources.join("keytao.user.dict.yaml"),
            "---\nname: keytao.user\nversion: \"1\"\n...\n私密词\tsmc\t100\n",
        )
        .unwrap();

        let activated = public_activation_files(
            BTreeMap::new(),
            Some(&sources),
            None,
            &BTreeMap::new(),
            None,
        )
        .unwrap();
        let sanitized = std::str::from_utf8(&activated[Path::new("keytao.user.dict.yaml")]).unwrap();
        assert!(sanitized.contains("name: keytao.user"));
        assert!(!sanitized.contains("私密词"), "personal entries must never enter public stage");

        store_snapshot(root.path(), &activated, false).unwrap();
        deploy_and_publish_at(root.path(), "1.0", Path::new(""), false, |stage| {
            assert!(stage.join("keytao.user.dict.yaml").is_file());
            assert!(stage.join("extra.user.dict.yaml").is_file());
            std::fs::create_dir(stage.join("build")).unwrap();
            std::fs::write(stage.join("build/keytao.schema.yaml"), "compiled").unwrap();
            Ok(())
        })
        .unwrap();
    }

    #[test]
    fn windows_public_package_keeps_prebuilt_tables_without_dictionaries() {
        let root = tempfile::tempdir().unwrap();
        let pkg = tempfile::tempdir().unwrap();
        let sources = pkg.path().join("files");
        std::fs::create_dir_all(sources.join("build")).unwrap();
        std::fs::write(
            sources.join("kagiroi.schema.yaml"),
            "schema:\n  schema_id: kagiroi\n  name: カギロイ\n",
        )
        .unwrap();
        std::fs::write(
            sources.join("kagiroi_flick.schema.yaml"),
            "schema:\n  schema_id: kagiroi_flick\n  name: カギロイ~フリック\n",
        )
        .unwrap();
        // Prebuilt tables with NO *.dict.yaml source files
        std::fs::write(sources.join("build/kagiroi.table.bin"), b"prebuilt-table").unwrap();
        std::fs::write(sources.join("build/kagiroi.prism.bin"), b"prebuilt-prism").unwrap();
        std::fs::write(
            sources.join("build/kagiroi_matrix.reverse.bin"),
            b"prebuilt-matrix-reverse",
        )
        .unwrap();
        // Non-bin file in build/ must still be excluded
        std::fs::write(sources.join("build/kagiroi.schema.yaml"), b"stale-compiled").unwrap();

        let activated = public_activation_files(
            BTreeMap::new(),
            Some(&sources),
            None,
            &BTreeMap::new(),
            None,
        )
        .unwrap();
        assert_eq!(
            activated.get(Path::new("build/kagiroi.table.bin")).map(Vec::as_slice),
            Some(b"prebuilt-table".as_slice())
        );
        assert_eq!(
            activated
                .get(Path::new("build/kagiroi_matrix.reverse.bin"))
                .map(Vec::as_slice),
            Some(b"prebuilt-matrix-reverse".as_slice())
        );
        assert!(!activated.contains_key(Path::new("build/kagiroi.schema.yaml")));
        assert!(activated.contains_key(Path::new(PREBUILT_TABLES_FILE)));

        store_snapshot(root.path(), &activated, false).unwrap();
        deploy_and_publish_at(root.path(), "1.19.0", Path::new(""), false, |stage| {
            // Stage must contain the prebuilt tables so librime can deploy without *.dict.yaml
            assert_eq!(
                std::fs::read(stage.join("build/kagiroi.table.bin")).unwrap(),
                b"prebuilt-table"
            );
            assert_eq!(
                std::fs::read(stage.join("build/kagiroi_matrix.reverse.bin")).unwrap(),
                b"prebuilt-matrix-reverse"
            );
            // Simulate librime writing compiled schema + rebuilt prism, and build_prune dropping unreferenced matrix reverse
            std::fs::write(stage.join("build/kagiroi.schema.yaml"), b"compiled-kagiroi").unwrap();
            std::fs::write(stage.join("build/kagiroi.prism.bin"), b"rebuilt-prism").unwrap();
            std::fs::remove_file(stage.join("build/kagiroi_matrix.reverse.bin")).unwrap();
            Ok(())
        })
        .unwrap();

        let published = read_snapshot(root.path()).unwrap();
        assert_eq!(
            published.get(Path::new("build/kagiroi.schema.yaml")).map(Vec::as_slice),
            Some(b"compiled-kagiroi".as_slice())
        );
        assert_eq!(
            published.get(Path::new("build/kagiroi.table.bin")).map(Vec::as_slice),
            Some(b"prebuilt-table".as_slice())
        );
        assert_eq!(
            published.get(Path::new("build/kagiroi.prism.bin")).map(Vec::as_slice),
            Some(b"rebuilt-prism".as_slice())
        );
        assert_eq!(
            published
                .get(Path::new("build/kagiroi_matrix.reverse.bin"))
                .map(Vec::as_slice),
            Some(b"prebuilt-matrix-reverse".as_slice())
        );
    }

    #[test]
    fn public_source_stats_fast_check_skips_unchanged_and_catches_edits_and_backward_clock() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("public");
        let cache = root.join("cache");
        let pkg_dir = dir.path().join("pkg");
        let shared = dir.path().join("shared");
        std::fs::create_dir_all(&cache).unwrap();
        std::fs::create_dir_all(&pkg_dir).unwrap();
        std::fs::create_dir_all(&shared).unwrap();
        std::fs::write(pkg_dir.join("keytao.schema.yaml"), b"schema: {schema_id: keytao}\n")
            .unwrap();
        std::fs::write(shared.join("default.yaml"), b"config_version: '1'\n").unwrap();

        // Populate a compiled snapshot generation in `cache` and `root`.
        let mut files = BTreeMap::new();
        files.insert(
            PathBuf::from("keytao.schema.yaml"),
            b"schema: {schema_id: keytao}\n".to_vec(),
        );
        files.insert(
            PathBuf::from(keytao_core::RuntimeDirs::PUBLIC_PACKAGE_FILE),
            b"keytao".to_vec(),
        );
        files.insert(
            public_staging_dir().join("keytao.schema.yaml"),
            b"compiled".to_vec(),
        );
        files.insert(
            public_staging_dir().join("keytao-librime-version.txt"),
            b"1.19.0".to_vec(),
        );
        store_snapshot(&cache, &files, false).unwrap();
        store_snapshot(&root, &files, false).unwrap();

        // Wait past the 2s stat cacheability cutoff so stats are cacheable.
        std::thread::sleep(std::time::Duration::from_secs(3));
        let pre = compute_public_source_stats_digest(&pkg_dir, None, &shared);
        write_public_source_stats(&cache, &pkg_dir, None, &shared, "1.19.0", "4.0.0", pre);

        let t = std::time::Instant::now();
        assert!(public_cache_up_to_date_fast(
            &root, &cache, &pkg_dir, None, &shared, "1.19.0", "4.0.0", "keytao", true,
        ));
        assert!(t.elapsed() < std::time::Duration::from_millis(50));

        // Backward clock (recorded_at in the future) must immediately invalidate the cache.
        let stats_path = cache.join(PUBLIC_SOURCE_STATS_FILE);
        let mut stats: PublicSourceStats =
            serde_json::from_slice(&std::fs::read(&stats_path).unwrap()).unwrap();
        stats.recorded_at += 3600;
        std::fs::write(&stats_path, serde_json::to_vec(&stats).unwrap()).unwrap();
        assert!(!public_cache_up_to_date_fast(
            &root, &cache, &pkg_dir, None, &shared, "1.19.0", "4.0.0", "keytao", true,
        ));
        // Restore valid recorded_at.
        stats.recorded_at -= 3600;
        std::fs::write(&stats_path, serde_json::to_vec(&stats).unwrap()).unwrap();
        assert!(public_cache_up_to_date_fast(
            &root, &cache, &pkg_dir, None, &shared, "1.19.0", "4.0.0", "keytao", true,
        ));

        // Modifying a source file (even keeping exact same size & mtime) must invalidate.
        let target = pkg_dir.join("keytao.schema.yaml");
        let old_mtime = std::fs::metadata(&target).unwrap().modified().unwrap();
        std::fs::write(&target, b"schema: {schema_id: keytaX}\n").unwrap();
        let f = std::fs::File::options().write(true).open(&target).unwrap();
        let _ = f.set_modified(old_mtime);
        assert!(!public_cache_up_to_date_fast(
            &root, &cache, &pkg_dir, None, &shared, "1.19.0", "4.0.0", "keytao", true,
        ));
    }

    #[test]
    fn singleflight_public_deploy_joins_running_worker_instead_of_spawning_second() {
        use std::sync::{
            Arc,
            atomic::{AtomicBool, AtomicUsize, Ordering},
        };

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_path_buf();
        let ready = Arc::new(AtomicBool::new(false));
        let worker_runs = Arc::new(AtomicUsize::new(0));
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();

        let t1 = std::thread::spawn({
            let root = root.clone();
            let ready = ready.clone();
            let worker_runs = worker_runs.clone();
            move || {
                singleflight_public_deploy(
                    &root,
                    "keytao",
                    std::time::Duration::from_secs(5),
                    || ready.load(Ordering::SeqCst),
                    || Ok(false),
                    |lock_path| {
                        let worker_lock = open_lock_file(lock_path)?;
                        keytao_core::lock_file(&worker_lock, true)
                            .map_err(|e| e.to_string())?;
                        worker_runs.fetch_add(1, Ordering::SeqCst);
                        started_tx.send(()).unwrap();
                        release_rx.recv().unwrap();
                        ready.store(true, Ordering::SeqCst);
                        drop(worker_lock);
                        Ok(())
                    },
                )
            }
        });

        started_rx.recv().unwrap();

        let t2 = std::thread::spawn({
            let root = root.clone();
            let ready = ready.clone();
            let worker_runs = worker_runs.clone();
            move || {
                singleflight_public_deploy(
                    &root,
                    "keytao",
                    std::time::Duration::from_secs(5),
                    || ready.load(Ordering::SeqCst),
                    || Ok(false),
                    |_lock_path| {
                        worker_runs.fetch_add(1, Ordering::SeqCst);
                        Err("second worker must not be spawned when joining".into())
                    },
                )
            }
        });

        std::thread::sleep(std::time::Duration::from_millis(80));
        assert_eq!(worker_runs.load(Ordering::SeqCst), 1);
        release_tx.send(()).unwrap();

        assert_eq!(t1.join().unwrap().unwrap(), SingleflightOutcome::Completed);
        assert_eq!(t2.join().unwrap().unwrap(), SingleflightOutcome::Completed);
        assert_eq!(worker_runs.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn singleflight_joined_caller_with_different_selection_runs_own_worker() {
        use std::sync::{
            Arc, Mutex,
            atomic::{AtomicUsize, Ordering},
        };

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_path_buf();
        let published_selection = Arc::new(Mutex::new(String::new()));
        let worker_runs = Arc::new(AtomicUsize::new(0));
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();

        // Worker 1 publishes selection "a".
        let t1 = std::thread::spawn({
            let root = root.clone();
            let published = published_selection.clone();
            let worker_runs = worker_runs.clone();
            move || {
                singleflight_public_deploy(
                    &root,
                    "keytao",
                    std::time::Duration::from_secs(5),
                    || *published.lock().unwrap() == "a",
                    || Ok(false),
                    |lock_path| {
                        let lock = open_lock_file(lock_path)?;
                        keytao_core::lock_file(&lock, true).map_err(|e| e.to_string())?;
                        worker_runs.fetch_add(1, Ordering::SeqCst);
                        started_tx.send(()).unwrap();
                        release_rx.recv().unwrap();
                        *published.lock().unwrap() = "a".into();
                        drop(lock);
                        Ok(())
                    },
                )
            }
        });

        started_rx.recv().unwrap();

        // Caller 2 joins Worker 1, but wants selection "b"; when Worker 1 finishes with "a",
        // Caller 2 must re-check its own selection and run its own worker for "b".
        let t2 = std::thread::spawn({
            let root = root.clone();
            let published = published_selection.clone();
            let worker_runs = worker_runs.clone();
            move || {
                singleflight_public_deploy(
                    &root,
                    "keytao",
                    std::time::Duration::from_secs(5),
                    || *published.lock().unwrap() == "b",
                    || Ok(false),
                    |lock_path| {
                        let lock = open_lock_file(lock_path)?;
                        keytao_core::lock_file(&lock, true).map_err(|e| e.to_string())?;
                        worker_runs.fetch_add(1, Ordering::SeqCst);
                        *published.lock().unwrap() = "b".into();
                        drop(lock);
                        Ok(())
                    },
                )
            }
        });

        std::thread::sleep(std::time::Duration::from_millis(80));
        assert_eq!(worker_runs.load(Ordering::SeqCst), 1);
        release_tx.send(()).unwrap();

        assert_eq!(t1.join().unwrap().unwrap(), SingleflightOutcome::Completed);
        assert_eq!(t2.join().unwrap().unwrap(), SingleflightOutcome::Completed);
        assert_eq!(worker_runs.load(Ordering::SeqCst), 2);
        assert_eq!(*published_selection.lock().unwrap(), "b");
    }

    #[test]
    fn singleflight_wait_respects_timeout_limit() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let lock_path = public_deploy_lock_path(root, "keytao");
        let held = open_lock_file(&lock_path).unwrap();
        keytao_core::lock_file(&held, true).unwrap();

        let started = std::time::Instant::now();
        let mut ran = false;
        let outcome = singleflight_public_deploy(
            root,
            "keytao",
            std::time::Duration::from_millis(150),
            || false,
            || Ok(false),
            |_| {
                ran = true;
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(outcome, SingleflightOutcome::TimedOut);
        assert!(!ran, "timed-out caller must not spawn a competing worker");
        assert!(started.elapsed() >= std::time::Duration::from_millis(120));
        assert!(started.elapsed() < std::time::Duration::from_secs(2));
        drop(held);
    }

    #[test]
    fn public_fast_check_detects_package_json_selection_change() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("public");
        let cache = root.join(".package-cache/keytao");
        let pkg_parent = dir.path().join("pkg");
        let pkg_dir = pkg_parent.join("files");
        let eng_parent = dir.path().join("eng");
        let eng_dir = eng_parent.join("files");
        let shared = dir.path().join("shared");
        std::fs::create_dir_all(&pkg_dir).unwrap();
        std::fs::create_dir_all(&eng_dir).unwrap();
        std::fs::create_dir_all(&shared).unwrap();
        std::fs::write(pkg_dir.join("a.schema.yaml"), b"schema: {schema_id: a}\n").unwrap();
        std::fs::write(pkg_dir.join("b.schema.yaml"), b"schema: {schema_id: b}\n").unwrap();
        std::fs::write(eng_dir.join("easy_en.schema.yaml"), b"schema: {schema_id: easy_en}\n")
            .unwrap();
        std::fs::write(shared.join("default.yaml"), b"config_version: '1'\n").unwrap();
        let write_pkg_json = |parent: &Path, key: &str, selected: &[&str]| {
            std::fs::write(
                parent.join("package.json"),
                serde_json::to_vec(&serde_json::json!({
                    "key": key, "origin": null, "installed_at": 0, "files": [],
                    "selected_schemas": selected, "scheme_key": key, "version": "v1",
                    "installed_at_unix": 0, "source": "official", "manifest": {}, "zip_sha256": "0".repeat(64)
                }))
                .unwrap(),
            )
            .unwrap();
        };
        write_pkg_json(&pkg_parent, "keytao", &["a"]);
        write_pkg_json(&eng_parent, "easy_en", &["easy_en"]);

        let mut files = BTreeMap::new();
        files.insert(PathBuf::from("a.schema.yaml"), b"schema: {schema_id: a}\n".to_vec());
        files.insert(
            PathBuf::from(keytao_core::RuntimeDirs::PUBLIC_PACKAGE_FILE),
            b"keytao".to_vec(),
        );
        files.insert(public_staging_dir().join("a.schema.yaml"), b"compiled-a".to_vec());
        files.insert(
            public_staging_dir().join("keytao-librime-version.txt"),
            b"1.19.0".to_vec(),
        );
        store_snapshot(&cache, &files, false).unwrap();
        store_snapshot(&root, &files, false).unwrap();

        std::thread::sleep(std::time::Duration::from_secs(3));
        let pre = compute_public_source_stats_digest(&pkg_dir, Some(&eng_dir), &shared);
        write_public_source_stats(&cache, &pkg_dir, Some(&eng_dir), &shared, "1.19.0", "4.0.0", pre);
        assert!(public_cache_up_to_date_fast(
            &root, &cache, &pkg_dir, Some(&eng_dir), &shared, "1.19.0", "4.0.0", "keytao", true,
        ));

        // Change selected_schemas in main package.json.
        write_pkg_json(&pkg_parent, "keytao", &["b"]);
        assert!(
            !public_cache_up_to_date_fast(
                &root, &cache, &pkg_dir, Some(&eng_dir), &shared, "1.19.0", "4.0.0", "keytao", true,
            ),
            "changing selected_schemas in package.json must invalidate .public-source-stats.json"
        );

        // Re-record with current package.json, then verify English package.json edits also invalidate.
        std::thread::sleep(std::time::Duration::from_secs(3));
        let pre2 = compute_public_source_stats_digest(&pkg_dir, Some(&eng_dir), &shared);
        write_public_source_stats(&cache, &pkg_dir, Some(&eng_dir), &shared, "1.19.0", "4.0.0", pre2);
        assert!(public_cache_up_to_date_fast(
            &root, &cache, &pkg_dir, Some(&eng_dir), &shared, "1.19.0", "4.0.0", "keytao", true,
        ));
        write_pkg_json(&eng_parent, "easy_en", &["easy_en_v2"]);
        assert!(
            !public_cache_up_to_date_fast(
                &root, &cache, &pkg_dir, Some(&eng_dir), &shared, "1.19.0", "4.0.0", "keytao", true,
            ),
            "changing English package.json must also invalidate .public-source-stats.json"
        );
    }

    #[test]
    fn public_source_stats_toctou_does_not_poison_cache_on_concurrent_edit() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("public");
        let cache = root.join(".package-cache/keytao");
        let pkg_dir = dir.path().join("pkg/files");
        let shared = dir.path().join("shared");
        std::fs::create_dir_all(&pkg_dir).unwrap();
        std::fs::create_dir_all(&shared).unwrap();
        std::fs::write(pkg_dir.join("keytao.schema.yaml"), b"schema: {schema_id: keytao, name: V1}\n")
            .unwrap();
        std::fs::write(shared.join("default.yaml"), b"config_version: '1'\n").unwrap();

        // Settle V1 so pre_digest is Some(v1_digest) before reading sources.
        std::thread::sleep(std::time::Duration::from_secs(3));
        let pre_digest = compute_public_source_stats_digest(&pkg_dir, None, &shared);
        assert!(pre_digest.is_some());

        // Worker compiles V1 into `cache` and `root`.
        let mut v1_files = BTreeMap::new();
        v1_files.insert(
            PathBuf::from("keytao.schema.yaml"),
            b"schema: {schema_id: keytao, name: V1}\n".to_vec(),
        );
        v1_files.insert(
            PathBuf::from(keytao_core::RuntimeDirs::PUBLIC_PACKAGE_FILE),
            b"keytao".to_vec(),
        );
        v1_files.insert(
            public_staging_dir().join("keytao.schema.yaml"),
            b"compiled-V1".to_vec(),
        );
        v1_files.insert(
            public_staging_dir().join("keytao-librime-version.txt"),
            b"1.19.0".to_vec(),
        );
        store_snapshot(&cache, &v1_files, false).unwrap();
        store_snapshot(&root, &v1_files, false).unwrap();

        // While worker compiled V1, package sources on disk changed to V2 and settled >2s.
        std::fs::write(
            pkg_dir.join("keytao.schema.yaml"),
            b"schema: {schema_id: keytao, name: V2}\n",
        )
        .unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));

        // Post-publish write_public_source_stats sees digest changed (V2 != V1) and refuses to write.
        write_public_source_stats(&cache, &pkg_dir, None, &shared, "1.19.0", "4.0.0", pre_digest);

        let snapshot = read_snapshot(&cache).unwrap();
        assert_eq!(
            snapshot.get(&PathBuf::from("keytao.schema.yaml")).unwrap(),
            b"schema: {schema_id: keytao, name: V1}\n"
        );
        assert!(
            !public_cache_up_to_date_fast(
                &root, &cache, &pkg_dir, None, &shared, "1.19.0", "4.0.0", "keytao", true,
            ),
            "post-compile write_public_source_stats must not pair V2 source stats with a V1 build generation"
        );
    }

    #[test]
    fn review2_q2_singleflight_must_not_spawn_two_workers_during_child_startup_gap() {
        use std::sync::{
            Arc,
            atomic::{AtomicBool, AtomicUsize, Ordering},
        };

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_path_buf();
        let ready = Arc::new(AtomicBool::new(false));
        let worker_runs = Arc::new(AtomicUsize::new(0));
        let (entered_tx, entered_rx) = std::sync::mpsc::channel();

        let t1 = std::thread::spawn({
            let root = root.clone();
            let ready = ready.clone();
            let worker_runs = worker_runs.clone();
            move || {
                singleflight_public_deploy(
                    &root,
                    "keytao",
                    std::time::Duration::from_secs(5),
                    || ready.load(Ordering::SeqCst),
                    || Ok(false),
                    |lock_path| {
                        worker_runs.fetch_add(1, Ordering::SeqCst);
                        let _ = entered_tx.send(());
                        // Simulate Windows process startup latency before child acquires lock.
                        std::thread::sleep(std::time::Duration::from_millis(120));
                        let lock = open_lock_file(lock_path)?;
                        keytao_core::lock_file(&lock, true).map_err(|e| e.to_string())?;
                        std::thread::sleep(std::time::Duration::from_millis(80));
                        ready.store(true, Ordering::SeqCst);
                        drop(lock);
                        Ok(())
                    },
                )
            }
        });

        // Wait until Caller 1 has dropped its probe lock and entered `run_worker`
        // (before the child process has had time to acquire `lock_path`).
        entered_rx.recv().unwrap();

        let t2 = std::thread::spawn({
            let root = root.clone();
            let ready = ready.clone();
            let worker_runs = worker_runs.clone();
            move || {
                singleflight_public_deploy(
                    &root,
                    "keytao",
                    std::time::Duration::from_secs(5),
                    || ready.load(Ordering::SeqCst),
                    || Ok(false),
                    |lock_path| {
                        worker_runs.fetch_add(1, Ordering::SeqCst);
                        let lock = open_lock_file(lock_path)?;
                        keytao_core::lock_file(&lock, true).map_err(|e| e.to_string())?;
                        ready.store(true, Ordering::SeqCst);
                        drop(lock);
                        Ok(())
                    },
                )
            }
        });

        assert_eq!(t1.join().unwrap().unwrap(), SingleflightOutcome::Completed);
        assert_eq!(t2.join().unwrap().unwrap(), SingleflightOutcome::Completed);
        assert_eq!(
            worker_runs.load(Ordering::SeqCst),
            1,
            "second caller arriving during child startup gap must join, not spawn a second worker"
        );
    }
}
