use crate::{
    Core, CoreError,
    addon::EASY_EN_ADDON_ID,
    managed_custom,
    package_store::{PackageFile, PackageStore, StoredPackage},
    packages::{safe_path, sha256_reader},
};
use keytao_core::{
    RuntimeDirs,
    isolated_deploy::{
        InputStat, PackageDeployTarget, STAGED_INPUTS_MANIFEST, STAGED_INPUTS_PREFIX, StagedInput,
        current_librime_version, dir_keeps_ctime, input_stat_cutoff_secs, input_stat_for_cache,
        load_cached_user_file_hex_hashes, preserves_runtime_data,
    },
    runtime_log::AppOperation,
};
use serde::{Deserialize, Serialize};
use serde_yaml::Value;
use sha2::{Digest, Sha256};
use std::{
    borrow::Cow,
    collections::{BTreeMap, BTreeSet},
    fs,
    io::{self, BufRead, BufReader, ErrorKind, Read, Write},
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

const MANIFEST: &str = RuntimeDirs::MANIFEST_FILE;
const CONVERTED_MANIFEST: &str = ".keytao-materialize-converted.json";
const PENDING: &str = ".keytao-runtime.pending.json";
const COPY_STAGE: &str = ".keytao-materialize-copy";
const STAT_CACHE_FILE: &str = ".keytao-materialize-stat-cache.json";
const STAT_CACHE_VERSION: u32 = 2;
const FAST_CACHE_FILE: &str = ".keytao-materialize-fast.json";
const FAST_CACHE_VERSION: u32 = 6;
const DEFAULT_CUSTOM: [&str; 2] = ["default.custom.yaml", "default-custom.yaml"];
const COMMON: [&str; 6] = [
    "default.yaml",
    "key_bindings.yaml",
    "punctuation.yaml",
    "symbols.yaml",
    "essay.txt",
    "opencc",
];

type Files = BTreeMap<String, Vec<u8>>;
type RuntimeFiles = BTreeMap<String, RuntimeFile>;

#[derive(Clone)]
enum RuntimeFile {
    Bytes(Vec<u8>),
    Disk {
        path: PathBuf,
        size: u64,
        sha256: String,
    },
}

impl RuntimeFile {
    fn disk(path: &Path) -> Result<Self, CoreError> {
        let file = fs::File::open(path)?;
        let mut hash = Sha256::new();
        let size = io::copy(&mut BufReader::new(file), &mut hash)?;
        Ok(Self::Disk {
            path: path.to_owned(),
            size,
            sha256: format!("{:x}", hash.finalize()),
        })
    }

    fn sha256(&self) -> Result<Cow<'_, str>, CoreError> {
        match self {
            Self::Bytes(bytes) => Ok(Cow::Owned(sha256_reader(bytes.as_slice())?)),
            Self::Disk { sha256, .. } => Ok(Cow::Borrowed(sha256)),
        }
    }

    fn read(&self) -> Result<Cow<'_, [u8]>, CoreError> {
        match self {
            Self::Bytes(bytes) => Ok(Cow::Borrowed(bytes)),
            source => {
                let mut bytes = Vec::new();
                source.copy_to(&mut bytes)?;
                Ok(Cow::Owned(bytes))
            }
        }
    }

    fn dictionary_header_fast(&self) -> Result<Cow<'_, [u8]>, CoreError> {
        let Self::Disk { path, size, .. } = self else { return self.read() };
        if !fs::symlink_metadata(path).is_ok_and(|m| m.is_file() && m.len() == *size) {
            return self.dictionary_header();
        }
        let mut input = BufReader::new(fs::File::open(path)?.take(size.saturating_add(1)));
        let (mut header, mut line) = (Vec::new(), String::new());
        while input.read_line(&mut line)? > 0 {
            if header.len().saturating_add(line.len()) > 2 * 1024 * 1024 {
                return self.dictionary_header();
            }
            header.extend_from_slice(line.as_bytes());
            if line.trim() == "..." { break; }
            line.clear();
        }
        Ok(Cow::Owned(header))
    }

    fn dictionary_header(&self) -> Result<Cow<'_, [u8]>, CoreError> {
        let Self::Disk { path, size, sha256 } = self else {
            return self.read();
        };
        let mut input = BufReader::new(fs::File::open(path)?.take(size.saturating_add(1)));
        let mut hash = Sha256::new();
        let mut header = Vec::new();
        let mut line = String::new();
        let mut length = 0;
        loop {
            let read = input.read_line(&mut line)?;
            if read == 0 {
                break;
            }
            hash.update(line.as_bytes());
            length += read as u64;
            header.extend_from_slice(line.as_bytes());
            if line.trim() == "..." {
                break;
            }
            line.clear();
        }
        let mut buffer = [0u8; 16 * 1024];
        let mut carry = 0;
        loop {
            let read = match input.read(&mut buffer[carry..]) {
                Err(error) if error.kind() == ErrorKind::Interrupted => continue,
                result => result?,
            };
            if read == 0 {
                utf8(&buffer[..carry])?;
                break;
            }
            let end = carry + read;
            hash.update(&buffer[carry..end]);
            length += read as u64;
            carry = match std::str::from_utf8(&buffer[..end]) {
                Ok(_) => 0,
                Err(error) if error.error_len().is_none() => {
                    let start = error.valid_up_to();
                    buffer.copy_within(start..end, 0);
                    end - start
                }
                Err(error) => return Err(CoreError::Other(error.to_string())),
            };
        }
        Self::check_digest(path, *size, sha256, length, hash)?;
        Ok(Cow::Owned(header))
    }

    fn copy_to(&self, output: &mut impl Write) -> Result<(), CoreError> {
        match self {
            Self::Bytes(bytes) => output.write_all(bytes)?,
            Self::Disk { path, size, sha256 } => {
                let mut input = BufReader::new(fs::File::open(path)?.take(size.saturating_add(1)));
                let mut hash = Sha256::new();
                let mut length = 0;
                loop {
                    let bytes = input.fill_buf()?;
                    if bytes.is_empty() {
                        break;
                    }
                    hash.update(bytes);
                    output.write_all(bytes)?;
                    let read = bytes.len();
                    length += read as u64;
                    input.consume(read);
                }
                Self::check_digest(path, *size, sha256, length, hash)?;
            }
        }
        Ok(())
    }

    fn check_digest(
        path: &Path,
        size: u64,
        sha256: &str,
        length: u64,
        hash: Sha256,
    ) -> Result<(), CoreError> {
        if length != size || format!("{:x}", hash.finalize()) != sha256 {
            return Err(CoreError::Other(format!(
                "Runtime source fingerprint mismatch: {}",
                path.display()
            )));
        }
        Ok(())
    }

    fn write_staged(&self, path: &Path) -> Result<(), CoreError> {
        let parent = path.parent().unwrap();
        fs::create_dir_all(parent)?;

        #[cfg(target_os = "macos")]
        if let Self::Disk { path: source, size, sha256 } = self {
            use std::{
                ffi::CString,
                os::{
                    fd::AsRawFd,
                    unix::{
                        ffi::OsStrExt,
                        fs::{OpenOptionsExt, PermissionsExt},
                    },
                },
            };
            const CLONE_NOOWNERCOPY: u32 = 0x0002;

            let input = fs::File::options()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                .open(source)?;
            if !input.metadata()?.is_file() {
                return Err(io::Error::other("Runtime source is not a regular file").into());
            }
            let directory = fs::File::open(parent)?;
            let name = CString::new(path.file_name().unwrap().as_bytes())
                .map_err(|_| io::Error::from(ErrorKind::InvalidInput))?;
            // The destination is a fresh name in the caller's private staging directory.
            if unsafe {
                libc::fclonefileat(
                    input.as_raw_fd(),
                    directory.as_raw_fd(),
                    name.as_ptr(),
                    CLONE_NOOWNERCOPY,
                )
            } == 0
            {
                let cloned = fs::File::open(path)?;
                let mut hash = Sha256::new();
                let length = io::copy(
                    &mut BufReader::new(&cloned).take(size.saturating_add(1)),
                    &mut hash,
                )?;
                Self::check_digest(source, *size, sha256, length, hash)?;
                cloned.set_permissions(fs::Permissions::from_mode(0o600))?;
                keytao_core::sync_open_file(&cloned)?;
                return Ok(());
            }
        }

        let mut options = fs::File::options();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut staged = options.open(path)?;
        self.copy_to(&mut staged)?;
        keytao_core::sync_open_file(&staged)?;
        Ok(())
    }
}

pub(crate) fn current_unix_secs() -> Option<i64> {
    SystemTime::now().duration_since(UNIX_EPOCH).ok().and_then(|d| i64::try_from(d.as_secs()).ok())
}

#[derive(Default, Deserialize, Serialize)]
struct MaterializeStatCacheData {
    version: u32,
    recorded_at: i64,
    app_version: String,
    entries: BTreeMap<String, (InputStat, String)>,
}

struct MaterializeStatCache {
    cutoff: Option<i64>,
    app_version: String,
    entries: BTreeMap<String, (InputStat, String)>,
    dirty: bool,
}

impl MaterializeStatCache {
    fn new() -> Self {
        Self {
            cutoff: input_stat_cutoff_secs(),
            app_version: String::new(),
            entries: BTreeMap::new(),
            dirty: false,
        }
    }

    fn load(runtime: &Path, ctime_roots: &[&Path], app_version: &str) -> Self {
        if !ctime_roots.iter().all(|d| d.as_os_str().is_empty() || !d.is_dir() || dir_keeps_ctime(d)) {
            return Self {
                cutoff: None,
                app_version: app_version.to_owned(),
                entries: BTreeMap::new(),
                dirty: false,
            };
        }
        let mut entries = BTreeMap::new();
        if runtime.is_dir() && let Some(now) = current_unix_secs() {
            if let Ok(Some(bytes)) = read_optional(&runtime.join(STAT_CACHE_FILE))
                && let Ok(data) = serde_json::from_slice::<MaterializeStatCacheData>(&bytes)
                && data.version == STAT_CACHE_VERSION
                && data.recorded_at > 0
                && now >= data.recorded_at
                && data.app_version == app_version
            {
                entries = data.entries;
            }
            for (k, v) in load_cached_user_file_hex_hashes(runtime) {
                entries.entry(k).or_insert(v);
            }
        }
        Self {
            cutoff: input_stat_cutoff_secs(),
            app_version: app_version.to_owned(),
            entries,
            dirty: false,
        }
    }

    fn save_if_dirty(&mut self, runtime: &Path) {
        if !self.dirty || self.cutoff.is_none() || !runtime.is_dir() || !dir_keeps_ctime(runtime) {
            return;
        }
        let Some(recorded_at) = current_unix_secs() else { return };
        let data = MaterializeStatCacheData {
            version: STAT_CACHE_VERSION,
            recorded_at,
            app_version: self.app_version.clone(),
            entries: self.entries.clone(),
        };
        if let Ok(bytes) = serde_json::to_vec(&data)
            && keytao_core::write_file_atomic(&runtime.join(STAT_CACHE_FILE), &bytes).is_ok()
        {
            self.dirty = false;
        }
    }

    fn cacheable_stat(&self, path: &Path) -> Option<InputStat> {
        let (stat, true) = input_stat_for_cache(path, Some(self.cutoff?)).ok()? else { return None };
        Some(stat)
    }

    fn store_if_stable(&mut self, key: String, path: &Path, stat: InputStat, sha: String) {
        if input_stat_for_cache(path, self.cutoff).is_ok_and(|(after, ok)| ok && after == stat) {
            self.entries.insert(key, (stat, sha));
            self.dirty = true;
        }
    }

    fn hit(&self, key: &str, stat: Option<&InputStat>) -> Option<&str> {
        let (cached_stat, cached_sha) = self.entries.get(key)?;
        (stat == Some(cached_stat)).then_some(cached_sha.as_str())
    }

    fn sha256_of(&mut self, path: &Path) -> Result<String, CoreError> {
        let (key, stat) = (path.to_string_lossy().into_owned(), self.cacheable_stat(path));
        if let Some(sha) = self.hit(&key, stat.as_ref()) {
            return Ok(sha.to_owned());
        }
        let digest = sha256_reader(fs::File::open(path)?)?;
        if let Some(stat) = stat { self.store_if_stable(key, path, stat, digest.clone()); }
        Ok(digest)
    }

    fn optional_sha256(&mut self, path: &Path) -> Result<Option<String>, CoreError> {
        match fs::symlink_metadata(path) {
            Ok(_) => Ok(Some(self.sha256_of(path)?)),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    fn verify_package_file(&mut self, path: &Path, file: &PackageFile) -> Result<(), CoreError> {
        let key = path.to_string_lossy().into_owned();
        let stat = self.cacheable_stat(path).filter(|s| s.length() == file.size);
        if self.hit(&key, stat.as_ref()) == Some(file.sha256.as_str()) {
            return Ok(());
        }
        PackageStore::verify_file(path, file)?;
        if let Some(stat) = stat { self.store_if_stable(key, path, stat, file.sha256.clone()); }
        Ok(())
    }

    fn runtime_file_disk(&mut self, path: &Path) -> Result<RuntimeFile, CoreError> {
        let (key, stat) = (path.to_string_lossy().into_owned(), self.cacheable_stat(path));
        if let (Some(stat), Some(sha)) = (stat.as_ref(), self.hit(&key, stat.as_ref())) {
            return Ok(RuntimeFile::Disk { path: path.to_owned(), size: stat.length(), sha256: sha.to_owned() });
        }
        let rf = RuntimeFile::disk(path)?;
        if let (Some(stat), RuntimeFile::Disk { sha256, .. }) = (stat, &rf) {
            self.store_if_stable(key, path, stat, sha256.clone());
        }
        Ok(rf)
    }
}

fn is_non_empty_expected_file(rel: &str) -> bool {
    let lower = rel.to_ascii_lowercase();
    lower.ends_with(".yaml") || lower.ends_with(".yml") || lower.ends_with(".lua")
        || lower.ends_with(".gram") || lower == "essay.txt"
}

#[derive(Clone, Copy)]
enum FastIgnore { TopLevelName, AnyDepthName, TopLevelPrefix, Contains, ControlDir }

/// Single allowlist of names excluded from `compute_materialize_fast_digest`; everything else
/// counts as an input. Every entry was checked with `rg` not to affect deployment outputs.
const FAST_DIGEST_IGNORED: &[(FastIgnore, &[&str], &str)] = &[
    (
        FastIgnore::TopLevelName,
        &["user.yaml", ".keytao-current-schema"],
        "librime/IME active-schema state; legacy model migration runs before fast cache exists",
    ),
    (
        FastIgnore::TopLevelName,
        &["installation.yaml"],
        "librime installation UUID and sync_dir; excluded from isolated deploy",
    ),
    (
        FastIgnore::Contains,
        &[".userdb", ".leveldb"],
        "librime user dictionary and LevelDB state updated while typing/learning",
    ),
    (
        FastIgnore::TopLevelName,
        &["build", "previous-build"],
        "compiled Rime build output folders at top level, never inputs",
    ),
    (
        FastIgnore::TopLevelPrefix,
        &[".keytao-build-"],
        "Windows versioned build folders and .keytao-build-current pointer",
    ),
    (
        FastIgnore::TopLevelPrefix,
        &[keytao_core::isolated_deploy::LEARNED_RESTORE_PREFIX],
        "crash leftovers from repair backup learned-data restore",
    ),
    (
        FastIgnore::AnyDepthName,
        &["log", "sync"],
        "runtime/librime log folders and Rime sync output excluded at all depths",
    ),
    (
        FastIgnore::TopLevelName,
        &["logs"],
        "top-level runtime log folder, never a deploy input",
    ),
    (
        FastIgnore::TopLevelName,
        &[
            keytao_core::input_habits::HABITS_FILE,
            keytao_core::input_habits::HABITS_LOCK_FILE,
        ],
        "typing habits store and lock updated on commits",
    ),
    (
        FastIgnore::TopLevelName,
        &[
            FAST_CACHE_FILE,
            STAT_CACHE_FILE,
            ".keytao-package-input-cache.json",
            ".keytao-package-input-files.json",
        ],
        "stat cache files of this branch",
    ),
    (
        FastIgnore::TopLevelName,
        &[
            ".keytao-materialize.lock",
            ".keytao-package-deploy.lock",
            ".keytao-deploy-plan.lock",
            ".keytao-migration.lock",
            keytao_core::user_words::USER_WORDS_LOCK_FILE,
            keytao_core::english_mode::SETTINGS_LOCK_FILE,
            ".keytao-library-usage.lock",
            ".keytao-user-data-sync.lock",
            ".keytao-rime-installation.lock",
            ".keytao-wanxiang-stage.lock",
            ".theme-store.lock",
            ".keyboard-store.lock",
            ".rime-data.lock",
            "keytao-librime-upgrade.lock",
            ".keytao-engine-enabled.lock",
            ".keytao-macos-engine-control.lock",
            ".keytao-windows-engine-control.lock",
        ],
        "advisory lock files",
    ),
    (
        FastIgnore::TopLevelName,
        &[
            ".keytao-deploy-progress.json",
            ".keytao-conversion-progress.json",
        ],
        "ephemeral deploy and conversion progress snapshots",
    ),
    (
        FastIgnore::TopLevelName,
        &[
            keytao_core::RELOAD_STAMP_FILE_NAME,
            keytao_core::SCHEMA_SWITCH_REQUEST_FILE,
            keytao_core::SCHEMA_SWITCH_APPLIED_FILE,
            ".keytao-live-switches.json",
            ".keytao-library-usage.json",
            "keytao-ime-engine.json",
            ".keytao-ime-accessibility.json",
            "keytao-librime.version",
        ],
        "IME reload stamp, runtime switch IPC, status files, and usage history",
    ),
    (
        FastIgnore::TopLevelName,
        &[
            keytao_core::USER_DATA_SYNC_REQUEST_FILE,
            keytao_core::USER_DATA_SYNC_RESULT_FILE,
            ".keytao-user-data-sync.applied",
            keytao_core::lua_action::ACTION_REQUEST_FILE,
            keytao_core::lua_action::PENDING_APP_ACTION_FILE,
        ],
        "user-data sync and Lua UI action IPC files",
    ),
    (
        FastIgnore::TopLevelPrefix,
        &[".keytao-sync-base-"],
        "cloud account sync base snapshots directly in control_root",
    ),
    (
        FastIgnore::TopLevelName,
        &[
            "app-state.json",
            "auth-tokens.json",
            crate::account::CLOUD_PREDICTION_AUTH,
            keytao_core::runtime_log::SETTINGS_FILE,
            "android_ime.json",
            "ios_ime.json",
        ],
        "App state, auth tokens, log verbosity, and mobile IME UI settings",
    ),
    (
        FastIgnore::TopLevelName,
        &[
            "theme.yaml",
            "keyboard.yaml",
            "keyboard.yaml.bak",
            ".keyboard.seed",
            ".keyboard.last-good.json",
            "keyboard-layout.yaml",
        ],
        "UI theme and virtual keyboard config files",
    ),
    (
        FastIgnore::AnyDepthName,
        &[".ds_store", "thumbs.db", "desktop.ini"],
        "OS folder metadata files",
    ),
    (
        FastIgnore::ControlDir,
        &["runtime", "models", "scheme-packages", "rime-data"],
        "control_root subdirs hashed separately (runtime/<key>/, models/, PackageStore, bundled)",
    ),
    (
        FastIgnore::ControlDir,
        &[
            ".keytao-logo",
            "themes",
            "theme-backgrounds",
            "fonts",
            "keyboards",
            "key-sounds",
            "speech-models",
            "clipboard",
            "engines",
            "libjd",
            "no_backup",
            "backups",
            "migrations",
            "trash",
            "cache",
            "app-state",
            "resources",
            "shared",
        ],
        "non-Rime-deploy App/UI directories directly in control_root",
    ),
];

fn is_fast_ignored_entry(name: &str, rel: Option<&str>, is_control_dir: bool, top_level: bool) -> bool {
    let lower = name.to_ascii_lowercase();
    FAST_DIGEST_IGNORED.iter().any(|(kind, patterns, _)| {
        patterns.iter().any(|p| match kind {
            FastIgnore::TopLevelName => top_level && lower == *p,
            FastIgnore::AnyDepthName => lower == *p,
            FastIgnore::TopLevelPrefix => top_level && lower.starts_with(*p),
            FastIgnore::Contains => lower.contains(*p),
            FastIgnore::ControlDir => is_control_dir && lower == *p,
        })
    }) || rel.is_some_and(|r| keytao_core::isolated_deploy::LUA_RUNTIME_STATE.contains(&r))
}

/// Walk `root` strictly for fast-digest checks: any entry that cannot be read or is neither
/// a plain file nor a plain directory returns `None` ("changed"). When `recursive` is false,
/// any non-ignored subdirectory also returns `None` ("changed").
pub(crate) fn collect_plain_dir_stats(
    root: &Path,
    cutoff: i64,
    recursive: bool,
    ignore_entry: impl Fn(&str, &str, bool) -> bool + Copy,
) -> Option<BTreeMap<String, InputStat>> {
    fn visit(
        dir: &Path, prefix: &str, cutoff: i64, recursive: bool,
        ignore_entry: impl Fn(&str, &str, bool) -> bool + Copy,
        out: &mut BTreeMap<String, InputStat>,
    ) -> Option<()> {
        let entries = match fs::read_dir(dir) {
            Ok(entries) => entries,
            Err(error) if error.kind() == ErrorKind::NotFound => return Some(()),
            Err(_) => return None,
        };
        for entry in entries {
            let entry = entry.ok()?;
            let name = entry.file_name();
            let name = name.to_str()?;
            let rel = if prefix.is_empty() { name.to_owned() } else { format!("{prefix}/{name}") };
            let (path, kind) = (entry.path(), entry.file_type().ok()?);
            if kind.is_dir() {
                if crate::package_fs::is_link(&fs::symlink_metadata(&path).ok()?) { return None; }
                if ignore_entry(name, &rel, true) { continue; }
                if !recursive { return None; }
                visit(&path, &rel, cutoff, true, ignore_entry, out)?;
            } else if kind.is_file() {
                if ignore_entry(name, &rel, false) { continue; }
                let (stat, true) = input_stat_for_cache(&path, Some(cutoff)).ok()? else { return None };
                if stat.length() == 0 && is_non_empty_expected_file(&rel) { return None; }
                out.insert(rel, stat);
            } else {
                return None;
            }
        }
        Some(())
    }
    let mut out = BTreeMap::new();
    visit(root, "", cutoff, recursive, ignore_entry, &mut out)?;
    Some(out)
}

fn collect_other_runtime_grams(
    control_root: &Path, current_runtime: &Path, cutoff: i64,
) -> Option<BTreeMap<String, InputStat>> {
    let runtime_root = control_root.join("runtime");
    match fs::symlink_metadata(&runtime_root) {
        Ok(m) if !crate::package_fs::is_link(&m) && m.is_dir() => {}
        Err(e) if e.kind() == ErrorKind::NotFound => return Some(BTreeMap::new()),
        _ => return None,
    }
    let mut out = BTreeMap::new();
    let mut pending = vec![(runtime_root.clone(), true)];
    while let Some((dir, allow_builtin)) = pending.pop() {
        for entry in fs::read_dir(&dir).ok()? {
            let entry = entry.ok()?;
            let (path, kind) = (entry.path(), entry.file_type().ok()?);
            if !kind.is_dir() {
                if !kind.is_file() { return None; }
                continue;
            }
            if crate::package_fs::is_link(&fs::symlink_metadata(&path).ok()?) { return None; }
            if allow_builtin && entry.file_name() == "builtin" {
                pending.push((path, false));
                continue;
            }
            if path == current_runtime { continue; }
            let rel_dir = path.strip_prefix(&runtime_root).ok()?.to_string_lossy().replace('\\', "/");
            for item in fs::read_dir(&path).ok()? {
                let item = item.ok()?;
                let name = item.file_name();
                let name = name.to_str()?;
                if !name.to_ascii_lowercase().ends_with(".gram") { continue; }
                if !item.file_type().ok()?.is_file() || !dir_keeps_ctime(&path) { return None; }
                let (stat, true) = input_stat_for_cache(&item.path(), Some(cutoff)).ok()? else { return None };
                if stat.length() == 0 { return None; }
                out.insert(format!("{rel_dir}/{name}"), stat);
            }
        }
    }
    Some(out)
}

#[derive(Deserialize, Serialize)]
struct MaterializeFastCache {
    version: u32,
    recorded_at: i64,
    digest: [u8; 32],
}

fn load_materialize_fast_cache(runtime: &Path) -> Option<MaterializeFastCache> {
    if !dir_keeps_ctime(runtime) { return None; }
    let now = current_unix_secs()?;
    let cached: MaterializeFastCache = serde_json::from_slice(&read_optional(&runtime.join(FAST_CACHE_FILE)).ok()??).ok()?;
    (cached.version == FAST_CACHE_VERSION && cached.recorded_at > 0 && now >= cached.recorded_at).then_some(cached)
}

#[allow(clippy::too_many_arguments)]
fn compute_materialize_fast_digest(
    control_root: &Path, bundled: &Path, runtime: &Path, key: &str, sources: &RuntimeFiles,
    selection: Option<&[String]>, source_generation: Option<&str>, overlay: Option<&RuntimeFiles>,
    windows_lua: bool, account_files_follow_control_root: bool, app_version: &str,
) -> Option<[u8; 32]> {
    let bundled_present = !bundled.as_os_str().is_empty() && bundled.is_dir();
    let models_dir = control_root.join("models");
    let models_present = match fs::symlink_metadata(&models_dir) {
        Ok(m) if !crate::package_fs::is_link(&m) && m.is_dir() => true,
        Err(e) if e.kind() == ErrorKind::NotFound => false,
        _ => return None,
    };
    if !dir_keeps_ctime(runtime) || !dir_keeps_ctime(control_root)
        || (bundled_present && !dir_keeps_ctime(bundled))
        || (models_present && !dir_keeps_ctime(&models_dir))
    {
        return None;
    }
    let cutoff = input_stat_cutoff_secs()?;
    if runtime.join(PENDING).try_exists().ok() != Some(false)
        || runtime.join(crate::dictionary_editor::DIRECTORY).try_exists().ok() != Some(false)
        || !matches!(input_stat_for_cache(&runtime.join(MANIFEST), Some(cutoff)).ok(), Some((s, true)) if s.length() > 0)
    {
        return None;
    }
    let mut hash = Sha256::new();
    for s in [
        "keytao-materialize-fast/v6", key, app_version, env!("CARGO_PKG_VERSION"),
        &current_librime_version().unwrap_or_default(),
        keytao_core::engine_choice::read(control_root, Some(key)).as_str(),
    ] {
        hash.update(s.as_bytes());
        hash.update([0]);
    }
    hash.update([
        u8::from(keytao_core::engine_choice::is_enabled(control_root)),
        u8::from(windows_lua), u8::from(account_files_follow_control_root),
        u8::from(crate::grammar_models::hold_back_relative_model_paths()),
    ]);
    hash.update(serde_json::to_vec(&selection).ok()?);
    hash.update(serde_json::to_vec(&source_generation).ok()?);
    for (tag, files) in [(1u8, Some(sources)), (2u8, overlay)] {
        if let Some(files) = files {
            hash.update([tag]);
            for (rel, rf) in files {
                hash.update(rel.as_bytes());
                hash.update([0]);
                hash.update(rf.sha256().ok()?.as_bytes());
                hash.update([0]);
            }
        }
    }
    match read_optional(&control_root.join("rime-data/.bundled-version")) {
        Ok(Some(bytes)) => { hash.update([1]); hash.update((bytes.len() as u64).to_le_bytes()); hash.update(&bytes); }
        Ok(None) => hash.update([0]),
        Err(_) => return None,
    }
    let control_stats = collect_plain_dir_stats(control_root, cutoff, false, |n, _, is_dir| is_fast_ignored_entry(n, None, is_dir, true))?;
    let model_stats = if models_present {
        collect_plain_dir_stats(&models_dir, cutoff, true, |n, _, _| is_fast_ignored_entry(n, None, false, false))?
    } else { BTreeMap::new() };
    let other_grams = collect_other_runtime_grams(control_root, runtime, cutoff)?;
    let bundled_stats = if bundled_present {
        collect_plain_dir_stats(bundled, cutoff, true, |_, rel, _| private_path(rel))?
    } else { BTreeMap::new() };
    let runtime_stats = collect_plain_dir_stats(runtime, cutoff, true, |n, rel, _| is_fast_ignored_entry(n, Some(rel), false, !rel.contains('/')))?;
    for (tag, stats) in [(3u8, &control_stats), (4, &model_stats), (5, &other_grams), (6, &bundled_stats), (7, &runtime_stats)] {
        hash.update([tag]);
        hash.update(serde_json::to_vec(stats).ok()?);
    }
    Some(hash.finalize().into())
}

fn verified_sources(
    stored: StoredPackage,
    paths: Vec<PathBuf>,
    stat_cache: &mut MaterializeStatCache,
) -> Result<(RuntimeFiles, Option<Vec<String>>, Option<String>), CoreError> {
    let files = stored.files.into_iter().zip(paths).map(|(file, path)| {
        stat_cache.verify_package_file(&path, &file)?;
        Ok((file.path, RuntimeFile::Disk {
            path,
            size: file.size,
            sha256: file.sha256,
        }))
    }).collect::<Result<_, CoreError>>()?;
    Ok((files, stored.selected_schemas, stored.import_id))
}

#[derive(Default, Deserialize, Serialize)]
pub(crate) struct Manifest {
    package: String,
    pub(crate) owned: BTreeMap<String, String>,
    pub(crate) generated: BTreeMap<String, String>,
    pub(crate) user_owned: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) source_generation: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    user_default: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    runtime_overrides: BTreeSet<String>,
}

#[derive(Deserialize, Serialize)]
struct Pending {
    previous: Manifest,
    next: Manifest,
}

impl Manifest {
    pub(crate) fn manually_edited(&self, path: &str) -> bool {
        self.runtime_overrides.contains(path)
    }

    pub(crate) fn fingerprint(&self, path: &str) -> Option<&String> {
        self.generated
            .get(path)
            .or_else(|| self.owned.get(path))
            .or_else(|| self.user_owned.get(path))
    }

    fn validate(&mut self, key: &str) -> Result<(), CoreError> {
        if !self.package.is_empty() && self.package != key {
            return Err(CoreError::Other("Invalid runtime manifest".into()));
        }
        for path in self
            .owned
            .keys()
            .chain(self.generated.keys())
            .chain(self.user_owned.keys())
        {
            crate::packages::validate_relative(path).map_err(|_| {
                CoreError::Other("Invalid runtime manifest".into())
            })?;
        }
        let mut dropped = Vec::new();
        // Package-owned maps must not retain paths excluded from packages (e.g. legacy 3.0.4
        // installation.yaml or weasel.custom.yaml); dropping them here also prevents write_runtime
        // from deleting existing files on disk.
        for map in [&mut self.owned, &mut self.generated] {
            map.retain(|path, _| {
                if materialized_path(path) && !crate::generic_rime::is_excluded_path(path) {
                    true
                } else {
                    dropped.push(path.clone());
                    false
                }
            });
        }
        // User-owned files (such as a user's own squirrel.custom.yaml) stay allowed as long as
        // they are not private runtime/userdb/sync paths.
        self.user_owned.retain(|path, _| {
            if materialized_path(path) {
                true
            } else {
                dropped.push(path.clone());
                false
            }
        });
        for path in dropped {
            self.runtime_overrides.remove(&path);
            crate::generic_rime::log_skipped_file(key, &path, "legacy_excluded");
        }
        if self
            .runtime_overrides
            .iter()
            .any(|path| !self.user_owned.contains_key(path))
        {
            return Err(CoreError::Other("Invalid runtime manifest".into()));
        }
        Ok(())
    }
}

mod model_settings;
mod filter_list;
pub(crate) use filter_list::translator_namespaces;
pub(crate) use model_settings::{
    ModelChoices, choices_for, preferred_schema, resolve_model_settings, set_choices,
    available_schema_ids, pending_model_deployments, finish_model_migration, forget_uninstalled_model,
    pending_english_refresh, set_pending_english_refresh,
};
pub use model_settings::{all_package_grammar_models, package_grammar_model, wanxiang_grammar_enabled, wanxiang_grammar_packages};
use model_settings::packages_with_model;
pub(crate) use model_settings::reranker_packages;
#[cfg(test)]
pub(crate) use model_settings::{update_package_grammar_model, update_reranker};

pub(crate) fn package_installed(core: &Core, root: &Path, key: &str) -> Result<bool, CoreError> {
    let shared = crate::deploy::deploy_shared_data_dir(core, root);
    let installed = isolated_package_keys(core, root, &shared)?;
    Ok(installed.contains(key)
        || (key == "builtin/keytao"
            && shared.join("default.yaml").is_file()
            && RuntimeDirs::isolated_user_data_dir(root, key)
                .is_some_and(|path| path.is_dir())))
}

pub(crate) fn installed_packages_using_grammar_model(
    core: &Core,
    root: &Path,
    model_id: &str,
) -> Result<Vec<String>, CoreError> {
    let keys = packages_with_model(root, model_id)?;
    if keys.is_empty() {
        return Ok(Vec::new());
    }
    let shared = crate::deploy::deploy_shared_data_dir(core, root);
    let installed = isolated_package_keys(core, root, &shared)?;
    Ok(keys
        .into_iter()
        .filter(|key| {
            key != EASY_EN_ADDON_ID
                && (installed.contains(key)
                    || (key == "builtin/keytao"
                        && shared.join("default.yaml").is_file()
                        && RuntimeDirs::isolated_user_data_dir(root, key)
                            .is_some_and(|path| path.is_dir())))
        })
        .collect())
}
pub fn isolated_packages(
    core: &Core,
    root: &Path,
) -> Result<Vec<keytao_core::switcher_model::Package>, CoreError> {
    let shared = crate::deploy::deploy_shared_data_dir(core, root);
    let installed: BTreeMap<_, _> = isolated_package_keys(core, root, &shared)?
        .into_iter()
        .map(|key| {
            let name = package_name(core, &key);
            (key, name)
        })
        .collect();
    let list = keytao_core::switcher_model::packages_in_store(
        root,
        &shared,
        Some(&core.env().data_dir),
        installed,
    );
    #[cfg(any(target_os = "android", target_os = "ios"))]
    publish_ime_package_catalog_entries(root, &list)?;
    Ok(list)
}

pub(crate) fn isolated_package_keys(
    core: &Core,
    root: &Path,
    shared: &Path,
) -> Result<BTreeSet<String>, CoreError> {
    let store = PackageStore::new(core);
    let mut keys: BTreeSet<_> = core.lock_state().installed_packages.keys().cloned().collect();
    keys.extend(
        installed_addons(&store)?
            .into_iter()
            .map(str::to_owned),
    );
    if let Some(active) =
        RuntimeDirs::active_package_key(root).filter(|key| key.starts_with("builtin/"))
    {
        keys.insert(active);
    }
    if (keys.is_empty() && shared.join("default.yaml").is_file())
        || keytao_core::switcher_model::has_deployed_builtin(root, shared)
    {
        keys.insert("builtin/keytao".into());
    }
    Ok(keys)
}

#[cfg(any(target_os = "android", target_os = "ios"))]
fn publish_ime_package_catalog(
    core: &Core,
    root: &Path,
    shared: &Path,
    packages: &BTreeMap<String, String>,
) -> Result<(), CoreError> {
    let list = keytao_core::switcher_model::packages_in_store(
        root,
        shared,
        Some(&core.env().data_dir),
        packages.clone(),
    );
    publish_ime_package_catalog_entries(root, &list)
}

#[cfg(any(target_os = "android", target_os = "ios"))]
fn publish_ime_package_catalog_entries(
    root: &Path,
    packages: &[keytao_core::switcher_model::Package],
) -> Result<(), CoreError> {
    // The keyboard can access the shared control root, but not the app's package store.
    let relative = keytao_core::switcher_model::MOBILE_PACKAGE_CATALOG;
    let catalog: BTreeMap<_, _> = packages
        .iter()
        .map(|pkg| {
            (
                pkg.package_key.clone(),
                keytao_core::switcher_model::CatalogEntry {
                    display_name: pkg.display_name.clone(),
                    schemas: pkg.schemas.clone(),
                },
            )
        })
        .collect();
    let bytes = serde_json::to_vec(&catalog)?;
    if read_optional(&safe(root, relative)?)?.as_deref() != Some(bytes.as_slice()) {
        write_file(&safe(root, relative)?, &bytes)?;
    }
    Ok(())
}

pub fn materialize_all_installed_packages(
    core: &Core,
    control_root: &Path,
    bundled: &Path,
) -> Result<(), CoreError> {
    let _plan = crate::deploy::isolated_plan_lock(control_root).map_err(CoreError::Other)?;
    for target in prepare_targets(core, control_root, bundled, false, None)?.0 {
        if let Some(error) = target.materialize_error {
            return Err(CoreError::Other(error));
        }
    }
    Ok(())
}

pub(crate) fn materialize_installed_package(
    core: &Core,
    root: &Path,
    bundled: &Path,
    key: &str,
) -> Result<(), CoreError> {
    let _plan = crate::deploy::isolated_plan_lock(root).map_err(CoreError::Other)?;
    for target in prepare_targets(core, root, bundled, false, Some(key))?.0 {
        if let Some(error) = target.materialize_error {
            return Err(CoreError::Other(error));
        }
    }
    Ok(())
}

/// Prepare isolated librime inputs for the installed packages when isolation is enabled.
/// `bundled` is the platform's resolved bundled rime-data directory.
pub(crate) fn prepare_deploy_targets(
    core: &Core,
    control_root: &Path,
    bundled: &Path,
    package_key: Option<&str>,
) -> Result<(Vec<PackageDeployTarget>, Vec<tempfile::TempDir>), CoreError> {
    prepare_targets(core, control_root, bundled, true, package_key)
}

fn prepare_targets(
    core: &Core,
    control_root: &Path,
    bundled: &Path,
    stage: bool,
    package_key: Option<&str>,
) -> Result<(Vec<PackageDeployTarget>, Vec<tempfile::TempDir>), CoreError> {
    AppOperation::run("materialize_runtime", || {
        prepare_targets_inner(core, control_root, bundled, stage, package_key)
    })
}

fn prepare_targets_inner(
    core: &Core,
    control_root: &Path,
    bundled: &Path,
    stage: bool,
    package_key: Option<&str>,
) -> Result<(Vec<PackageDeployTarget>, Vec<tempfile::TempDir>), CoreError> {
    let store = PackageStore::new(core);
    let addons: BTreeSet<_> = installed_addons(&store)?
        .into_iter()
        .map(str::to_owned)
        .collect();
    let load_addon = |id: &str, stat_cache: &mut MaterializeStatCache| -> Result<_, CoreError> {
        let package = store.checked_addon_path(id)?;
        let (stored, paths) = crate::addon_store::file_inventory(&package, id)?;
        verified_sources(stored, paths, stat_cache)
    };
    let english = std::cell::OnceCell::new();
    let overlay_for = |key: &str, stat_cache: &mut MaterializeStatCache| {
        if key == EASY_EN_ADDON_ID || !addons.contains(EASY_EN_ADDON_ID) {
            return Ok(None);
        }
        english
            .get_or_init(|| load_addon(EASY_EN_ADDON_ID, stat_cache).map(|(files, _, _)| files))
            .as_ref()
            .map(Some)
            .map_err(|error| CoreError::Other(error.to_string()))
    };
    let installed = installed_main_packages(core);
    let active = RuntimeDirs::active_package_key(control_root);
    let mut keys = installed
        .union(&addons)
        .cloned()
        .collect::<Vec<_>>();
    let builtin = "builtin/keytao".to_owned();
    if !keys.contains(&builtin)
        && keytao_core::switcher_model::has_deployed_builtin(control_root, bundled)
    {
        keys.push(builtin);
    }
    if let Some(active) = &active {
        if !keys.contains(active) {
            keys.push(active.clone());
        }
        keys.sort_by_key(|key| key != active);
    }
    if keys.is_empty() && bundled.join("default.yaml").is_file() {
        keys.push("builtin/keytao".into());
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    publish_ime_package_catalog(
        core,
        control_root,
        bundled,
        &keys.iter().map(|key| (key.clone(), package_name(core, key))).collect(),
    )?;
    if let Some(key) = package_key {
        keys.retain(|candidate| candidate == key);
        if key == "builtin/keytao" && keys.is_empty() && bundled.join("default.yaml").is_file() {
            keys.push(key.into());
        }
    } else if stage {
        use keytao_core::engine_choice::{self, PackageEngine};
        keys.retain(|candidate| match engine_choice::read(control_root, Some(candidate)) {
            PackageEngine::Rime => true,
            PackageEngine::Libjd => false,
            PackageEngine::LibjdEngine => !crate::libjd::imported_package_ready(core, candidate),
        });
    }
    let mut stages = Vec::new();
    let targets = keys
        .into_iter()
        .map(|key| {
            let name = package_name(core, &key);
            let result: Result<Option<String>, CoreError> = (|| {
                let runtime_dir = RuntimeDirs::isolated_user_data_dir(control_root, &key);
                let mut stat_cache = runtime_dir
                    .as_deref()
                    .map(|rt| {
                        MaterializeStatCache::load(
                            rt,
                            &[control_root, rt, bundled, core.env().data_dir.as_path()],
                            &core.env().app_version,
                        )
                    })
                    .unwrap_or_else(MaterializeStatCache::new);
                let (files, selection, source_generation) = if key.starts_with("builtin/") {
                    let mut files = RuntimeFiles::new();
                    walk_files(bundled, "", private_path, &mut |source, name| {
                        files.insert(name.to_owned(), stat_cache.runtime_file_disk(source)?);
                        Ok(())
                    })?;
                    (files, None, None)
                } else if installed.contains(&key) {
                    let _guard = core.pending_package.lock()
                        .unwrap_or_else(|error| error.into_inner());
                    let (stored, paths) = PackageStore::file_inventory_at(
                        &store.checked_package_path(&key)?, &key, false,
                    )?;
                    verified_sources(stored, paths, &mut stat_cache)?
                } else if addons.contains(&key) {
                    load_addon(&key, &mut stat_cache)?
                } else {
                    return Err(CoreError::Other(format!(
                        "Missing package source for {key}"
                    )));
                };
                if core.env().data_dir != control_root && !key.starts_with("builtin/") {
                    let (namespace, package) = if installed.contains(&key) {
                        let namespace = if crate::scheme::is_local_scheme_key(&key) {
                            "local"
                        } else {
                            "cloud"
                        };
                        (namespace, store.checked_package_path(&key)?)
                    } else {
                        ("addons", store.checked_addon_path(&key)?)
                    };
                    let source = package.join("files");
                    if RuntimeDirs::for_package(control_root, bundled, &key)
                        .is_none_or(|dirs| !same_existing_dir(&dirs.shared_data_dir, &source))
                    {
                        publish_package_sources(
                            control_root,
                            namespace,
                            &key,
                            &name,
                            &files,
                            &mut stat_cache,
                        )?;
                    }
                }
                let hans = crate::grammar_models::WANXIANG_HANS_ID;
                if key == crate::wanxiang::SCHEMA_ID
                    || (wanxiang_grammar_enabled(control_root, &key)?
                        && crate::grammar_models::model_path(control_root, hans).is_none())
                {
                    crate::wanxiang::migrate_isolated_grammar(core, control_root).map_err(CoreError::Other)?;
                }
                crate::packages::restore_uninstalled_runtime(core, control_root, &key)
                    .map_err(CoreError::Other)?;
                crate::packages::restore_repaired_runtime(control_root, &key)
                    .map_err(CoreError::Other)?;
                let overlay = overlay_for(&key, &mut stat_cache)?;
                let prepared = prepare_runtime_with_cache(
                    control_root,
                    bundled,
                    &key,
                    files,
                    selection.as_deref(),
                    source_generation,
                    overlay,
                    stage,
                    core.env().platform == crate::Platform::Windows,
                    matches!(
                        core.env().platform,
                        crate::Platform::Android | crate::Platform::Ios
                    ),
                    &core.env().app_version,
                    &mut stat_cache,
                )?;
                if let Some(ref runtime) = runtime_dir {
                    stat_cache.save_if_dirty(runtime);
                }
                Ok(prepared.map(|prepared| {
                    let name = prepared
                        .path()
                        .file_name()
                        .unwrap()
                        .to_string_lossy()
                        .into_owned();
                    stages.push(prepared);
                    name
                }))
            })();
            let (staged_inputs, materialize_error) = match result {
                Ok(name) => (name, None),
                Err(error) => (None, Some(error.to_string())),
            };
            PackageDeployTarget {
                package_key: key,
                package_name: name,
                materialize_error,
                staged_inputs,
            }
        })
        .collect();
    Ok((targets, stages))
}

pub(crate) fn installed_main_packages(core: &Core) -> BTreeSet<String> {
    core.lock_state()
        .installed_packages
        .keys()
        .cloned()
        .collect()
}

pub(crate) fn installed_addons(store: &PackageStore<'_>) -> Result<Vec<&'static str>, CoreError> {
    let mut addons = Vec::new();
    for &id in crate::addon_store::IDS {
        if store.checked_addon_path(id)?.try_exists()? {
            addons.push(id);
        }
    }
    Ok(addons)
}

fn same_existing_dir(a: &Path, b: &Path) -> bool {
    if a == b {
        return true;
    }
    match (fs::canonicalize(a), fs::canonicalize(b)) {
        (Ok(a), Ok(b)) => a == b,
        _ => false,
    }
}

fn publish_package_sources(
    root: &Path,
    namespace: &str,
    key: &str,
    display_name: &str,
    files: &RuntimeFiles,
    stat_cache: &mut MaterializeStatCache,
) -> Result<(), CoreError> {
    let destination = safe(root, &format!("scheme-packages/{namespace}/{key}/files"))?;
    let parent = destination.parent().unwrap();
    let previous = safe(root, &format!("scheme-packages/{namespace}/{key}/.old-files"))?;
    let owner = safe(root, &format!("scheme-packages/{namespace}/{key}/.keytao-source-projection"))?;
    if (destination.try_exists()? || previous.try_exists()?)
        && read_optional(&owner)?.as_deref() != Some(b"1\n")
    {
        return Err(CoreError::Other(format!(
            "方案包来源目录已存在：{display_name}"
        )));
    }
    write_file(&owner, b"1\n")?;
    if previous.try_exists()? {
        if destination.try_exists()? {
            fs::remove_dir_all(&previous)?;
        } else {
            fs::rename(&previous, &destination)?;
        }
    }
    if destination.is_dir() {
        let mut actual = BTreeSet::new();
        if crate::package_store::collect_files(&destination, &destination, &mut actual, false).is_ok()
            && actual.iter().eq(files.keys())
            && files.iter().all(|(name, expected)| {
                safe(&destination, name)
                    .ok()
                    .and_then(|path| stat_cache.optional_sha256(&path).ok().flatten())
                    .is_some_and(|digest| expected.sha256().is_ok_and(|sha256| digest == sha256))
            })
        {
            return Ok(());
        }
    }
    let stage = tempfile::Builder::new().prefix(".sources-").tempdir_in(parent)?;
    let mut written_dirs = BTreeSet::from([stage.path().to_path_buf()]);
    for (relative, source) in files {
        let target = safe(stage.path(), relative)?;
        source.write_staged(&target)?;
        keytao_core::push_ancestor_dirs(&mut written_dirs, stage.path(), &target);
    }
    keytao_core::flush_and_commit_note(written_dirs, parent, CoreError::from, || {
        crate::package_store::publish_directory(&destination, stage.path(), crate::package_fs::rename)
    })?;
    Ok(())
}

pub(crate) fn in_use_package(
    root: &Path,
    activations: &BTreeMap<String, crate::package_activation::Activation>,
) -> Option<String> {
    let schema = keytao_core::current_schema_id_from_dir(root)?;
    let source = format!("{schema}.schema.yaml");
    activations
        .iter()
        .find_map(|(key, record)| record.manifest.contains_key(&source).then(|| key.clone()))
}

pub(crate) fn package_name(core: &Core, key: &str) -> String {
    let key = key.strip_prefix("builtin/").unwrap_or(key);
    PackageStore::new(core)
        .read_meta(key)
        .ok()
        .flatten()
        .and_then(|meta| meta.display_name)
        .filter(|name| !name.trim().is_empty())
        .unwrap_or_else(|| keytao_core::switcher_model::default_package_name(key).into())
}

fn safe(root: &Path, path: &str) -> Result<PathBuf, CoreError> {
    safe_path(root, path).map_err(CoreError::Other)
}

fn read_optional(path: &Path) -> Result<Option<Vec<u8>>, CoreError> {
    match fs::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn user_path(path: &str) -> bool {
    let name = path.rsplit('/').next().unwrap_or(path).to_ascii_lowercase();
    path != crate::account::USER_DICTIONARY
        && (path.ends_with(".custom.yaml")
            || path.ends_with(".dict.yaml")
            || name == "custom_phrase.txt"
            || (name.contains("custom_phrase") && name.ends_with(".txt"))
            || path == DEFAULT_CUSTOM[1])
}

pub(crate) fn legacy_sync_dir(root: &Path) -> Result<PathBuf, CoreError> {
    let settings = crate::rime_sync::read_settings(root).map_err(CoreError::Other)?;
    let path = if settings.sync_dir.is_empty() {
        root.join("sync")
    } else {
        root.join(settings.sync_dir)
    };
    match path.canonicalize() {
        Ok(sync) => {
            let canonical_root = root.canonicalize()?;
            Ok(sync.strip_prefix(canonical_root).map_or_else(|_| sync.clone(), |suffix| root.join(suffix)))
        }
        Err(error) if error.kind() == ErrorKind::NotFound => {
            let mut normalized = PathBuf::new();
            for part in path.components() {
                if part == std::path::Component::ParentDir {
                    normalized.pop();
                } else {
                    normalized.push(part);
                }
            }
            Ok(normalized)
        }
        Err(error) => Err(error.into()),
    }
}

pub(crate) fn private_path(path: &str) -> bool {
    path.split('/').enumerate().any(|(index, part)| {
        keytao_core::isolated_deploy::reserved_package_input_component(part, index == 0)
    })
}

#[cfg(test)]
fn user_files(
    root: &Path,
    owners: &BTreeMap<String, BTreeSet<String>>,
    sync_dir: &Path,
) -> Result<Files, CoreError> {
    let mut result = Files::new();
    let skip = |path: &str| private_path(path) || root.join(path).starts_with(sync_dir);
    walk_files(root, "", skip, &mut |path, relative| {
        if user_path(relative) {
            let bytes = strip_generated(relative, fs::read(path)?)?;
            let digest = sha256_reader(bytes.as_slice())?;
            if !bytes.is_empty()
                && !owners
                    .get(relative)
                    .is_some_and(|hashes| hashes.contains(&digest))
            {
                result.insert(relative.to_owned(), bytes);
            }
        }
        Ok(())
    })?;
    Ok(result)
}

#[cfg(test)]
fn restore_user_default(
    current: &[u8],
    applied: &serde_yaml::Value,
    original: Option<&[u8]>,
) -> Result<Vec<u8>, CoreError> {
    use serde_yaml::{Mapping, Value};

    let parse = |bytes| {
        match serde_yaml::from_slice(bytes).map_err(|error| CoreError::Other(error.to_string()))? {
            Value::Mapping(mapping) => Ok(mapping),
            Value::Null => Ok(Mapping::new()),
            _ => Err(CoreError::Other("Default custom must be a mapping".into())),
        }
    };
    let empty = Mapping::new();
    let patch_key = Value::String("patch".into());
    let current = parse(current)?;
    let applied = applied.as_mapping().unwrap_or(&empty);
    let mut original = original.map(parse).transpose()?.unwrap_or_default();
    for key in current
        .keys()
        .chain(applied.keys())
        .filter(|key| *key != &patch_key)
    {
        restore_user_key(&mut original, &current, applied, key);
    }

    let current_patch = current
        .get(&patch_key)
        .and_then(Value::as_mapping)
        .unwrap_or(&empty);
    let applied_patch = applied
        .get(&patch_key)
        .and_then(Value::as_mapping)
        .unwrap_or(&empty);
    let mut patch = original
        .remove(&patch_key)
        .and_then(|value| value.as_mapping().cloned())
        .unwrap_or_default();
    for key in current_patch.keys().chain(applied_patch.keys()) {
        restore_user_key(&mut patch, current_patch, applied_patch, key);
    }
    patch.retain(|key, _| !is_schema_list_key(key));
    if !patch.is_empty() {
        original.insert(patch_key, Value::Mapping(patch));
    }
    if original.is_empty() {
        return Ok(Vec::new());
    }
    serde_yaml::to_string(&original)
        .map(String::into_bytes)
        .map_err(|error| CoreError::Other(error.to_string()))
}

#[cfg(test)]
fn restore_user_key(
    original: &mut serde_yaml::Mapping,
    current: &serde_yaml::Mapping,
    applied: &serde_yaml::Mapping,
    key: &serde_yaml::Value,
) {
    let value = current.get(key);
    if value != applied.get(key) {
        if let Some(value) = value {
            original.insert(key.clone(), value.clone());
        } else {
            original.remove(key);
        }
    }
}

fn is_schema_list_key(key: &serde_yaml::Value) -> bool {
    key.as_str()
        .is_some_and(|key| key == "schema_list" || key.starts_with("schema_list/"))
}

pub(crate) fn walk_files(
    root: &Path,
    prefix: &str,
    skip: impl Fn(&str) -> bool + Copy,
    visit: &mut impl FnMut(&Path, &str) -> Result<(), CoreError>,
) -> Result<(), CoreError> {
    let entries = match fs::read_dir(root) {
        Ok(entries) => entries,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error.into()),
    };
    for entry in entries {
        let entry = entry?;
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        let relative = if prefix.is_empty() {
            name.to_owned()
        } else {
            format!("{prefix}/{name}")
        };
        if skip(&relative) {
            continue;
        }
        let kind = entry.file_type()?;
        if kind.is_dir() {
            walk_files(&entry.path(), &relative, skip, visit)?;
        } else if kind.is_file() {
            visit(&entry.path(), &relative)?;
        }
    }
    Ok(())
}

fn strip_generated(path: &str, bytes: Vec<u8>) -> Result<Vec<u8>, CoreError> {
    if path.ends_with(".custom.yaml") || path == DEFAULT_CUSTOM[1] {
        return managed_custom::strip(utf8(&bytes)?)
            .map(String::into_bytes)
            .map_err(CoreError::Other);
    }
    Ok(bytes)
}

fn utf8(bytes: &[u8]) -> Result<&str, CoreError> {
    std::str::from_utf8(bytes).map_err(|error| CoreError::Other(error.to_string()))
}

pub(crate) fn materialized_path(path: &str) -> bool {
    path == ".nomedia" || !private_path(path.strip_suffix("/.nomedia").unwrap_or(path))
}

pub(crate) fn lock_runtime(runtime: &Path, wait: bool) -> Result<fs::File, CoreError> {
    Ok(crate::package_fs::file_lease(&runtime.join(".keytao-materialize.lock"), wait)?)
}

fn backup_runtime_file(
    root: &Path,
    key: &str,
    backup: &mut Option<PathBuf>,
    path: &Path,
    relative: &str,
) -> Result<String, CoreError> {
    let backup = match backup {
        Some(backup) => backup,
        None => backup.insert(
            crate::packages::unique_migration_dir(root, &format!("removed-{key}"))
                .map_err(CoreError::Other)?,
        ),
    };
    let destination = safe(backup, relative)?;
    fs::create_dir_all(destination.parent().unwrap())?;
    let mut copy = fs::File::create_new(&destination)?;
    io::copy(&mut fs::File::open(path)?, &mut copy)?;
    copy.sync_all()?;
    let digest = sha256_reader(fs::File::open(&destination)?)?;
    keytao_core::rt_log!(
        keytao_core::runtime_log::Level::Info,
        "app",
        "runtime_source_override_backed_up",
        package = key,
        path = relative,
        backup = destination.display().to_string()
    );
    Ok(digest)
}

fn sync_backup_dir(root: &Path, backup: Option<PathBuf>) -> Result<(), CoreError> {
    if let Some(backup) = backup {
        crate::package_store::sync_package_directories(&backup)?;
        crate::package_store::sync_directory(backup.parent().unwrap())?;
        crate::package_store::sync_directory(root)?;
    }
    Ok(())
}

/// On phones, the two account files (`keytao.user.dict.yaml` and `keytao.user.remove.txt`)
/// always follow the control root. For devices already in a detached v3.0.4 state where the
/// runtime copy diverged or was recorded as a runtime override, merge runtime-only entries
/// into the control root under `UserWordsLock`, back up the old runtime file, and mark it for
/// reset so the control root copy replaces it cleanly.
fn heal_runtime_account_overrides(
    control_root: &Path,
    runtime: &Path,
    key: &str,
    previous: &Manifest,
    resets: &mut BTreeMap<String, String>,
) -> Result<(), CoreError> {
    let mut backup = None;
    for relative in [
        crate::account::USER_DICTIONARY,
        crate::account::USER_WORD_REMOVALS,
    ] {
        let path = safe(runtime, relative)?;
        let metadata = match fs::symlink_metadata(&path) {
            Ok(metadata) if metadata.is_file() => metadata,
            Ok(_) => continue,
            Err(error) if error.kind() == ErrorKind::NotFound => continue,
            Err(error) => return Err(error.into()),
        };
        if crate::package_fs::is_link(&metadata) {
            continue;
        }
        let runtime_bytes = fs::read(&path)?;
        let digest = sha256_reader(runtime_bytes.as_slice())?;
        let has_record = previous.manually_edited(relative)
            || previous.user_owned.contains_key(relative)
            || previous.fingerprint(relative).is_some();
        let diverged = !has_record
            || previous.manually_edited(relative)
            || previous.user_owned.contains_key(relative)
            || previous.fingerprint(relative) != Some(&digest);
        if !diverged {
            continue;
        }
        let root_path = safe(control_root, relative)?;
        let root_bytes = read_optional(&root_path)?;
        if root_bytes.as_deref() != Some(runtime_bytes.as_slice()) {
            if has_record {
                if relative == crate::account::USER_DICTIONARY {
                    crate::user_words::merge_runtime_user_dictionary_into_root(
                        control_root,
                        &runtime_bytes,
                    )?;
                } else {
                    crate::user_words::merge_runtime_removals_into_root(
                        control_root,
                        &runtime_bytes,
                    )?;
                }
            }
            let backed_digest = backup_runtime_file(control_root, key, &mut backup, &path, relative)?;
            resets.insert(relative.to_owned(), backed_digest);
        } else {
            resets.insert(relative.to_owned(), digest);
        }
    }
    sync_backup_dir(control_root, backup)
}

pub(crate) fn backup_source_overrides<'a>(
    root: &Path,
    runtime: &Path,
    key: &str,
    sources: impl Iterator<Item = &'a String>,
    source_generation: Option<&str>,
    previous: &Manifest,
) -> Result<BTreeMap<String, String>, CoreError> {
    let mut resets = BTreeMap::new();
    if source_generation.is_none() || source_generation == previous.source_generation.as_deref() {
        return Ok(resets);
    }
    let mut backup = None;
    for relative in sources {
        let name = relative.rsplit('/').next().unwrap().to_ascii_lowercase();
        if !materialized_path(relative)
            || crate::generic_rime::is_excluded_path(relative)
            || crate::packages::excluded_from_manifest(relative)
            || name.starts_with("custom_phrase")
            || (name.contains("custom_phrase") && name.ends_with(".txt"))
            || name.ends_with(".user.dict.yaml")
            || name.ends_with("_user.txt")
            || matches!(
                name.as_str(),
                "user_dict.txt" | "user.yaml" | "default.custom.yaml" | "default-custom.yaml"
            )
        {
            continue;
        }
        let path = safe(runtime, relative)?;
        let metadata = match fs::symlink_metadata(&path) {
            Ok(metadata) if metadata.is_file() => metadata,
            Ok(_) => continue,
            Err(error) if error.kind() == ErrorKind::NotFound => continue,
            Err(error) => return Err(error.into()),
        };
        if crate::package_fs::is_link(&metadata) {
            continue;
        }
        let digest = sha256_reader(fs::File::open(&path)?)?;
        if !previous.manually_edited(relative) && previous.fingerprint(relative) == Some(&digest) {
            continue;
        }
        let digest = backup_runtime_file(root, key, &mut backup, &path, relative)?;
        resets.insert(relative.clone(), digest);
    }
    sync_backup_dir(root, backup)?;
    Ok(resets)
}

pub(crate) fn commit_converted_source<'a>(
    runtime: &Path,
    key: &str,
    mut manifest: Manifest,
    generation: String,
    resets: &BTreeMap<String, String>,
    source: impl Fn(&str) -> (&'a Path, &'a PackageFile),
) -> Result<(), CoreError> {
    let stage = if resets.is_empty() {
        None
    } else {
        Some(tempfile::tempdir_in(runtime)?)
    };
    let mut target_dirs = BTreeSet::from([runtime.to_path_buf()]);
    if let Some(stage) = &stage {
        let mut written_dirs = BTreeSet::from([stage.path().to_path_buf()]);
        for relative in resets.keys() {
            let (path, file) = source(relative);
            let target = stage.path().join(relative);
            RuntimeFile::Disk {
                path: path.to_owned(),
                size: file.size,
                sha256: file.sha256.clone(),
            }
            .write_staged(&target)?;
            keytao_core::push_ancestor_dirs(&mut written_dirs, stage.path(), &target);
            manifest.owned.insert(relative.clone(), file.sha256.clone());
            manifest.generated.remove(relative);
            manifest.user_owned.remove(relative);
            manifest.runtime_overrides.remove(relative);
        }
        keytao_core::sync_dirs(written_dirs)?;
        for (relative, digest) in resets {
            let path = safe(runtime, relative)?;
            if optional_sha256(&path)?.as_ref() != Some(digest) {
                return Err(CoreError::Other(format!(
                    "Modified runtime file: {relative}"
                )));
            }
            crate::package_fs::rename(&stage.path().join(relative), &path)?;
            keytao_core::push_ancestor_dirs(&mut target_dirs, runtime, &path);
        }
    }
    manifest.package = key.to_owned();
    manifest.source_generation = Some(generation);
    let materialized_manifest = safe(runtime, MANIFEST)?;
    // Dictionary editing uses the Rime manifest as its readiness marker.
    let manifest_path = if materialized_manifest.try_exists()? {
        materialized_manifest
    } else {
        safe(runtime, CONVERTED_MANIFEST)?
    };
    let pending = safe(runtime, PENDING)?;
    keytao_core::flush_and_commit_note(target_dirs, runtime, CoreError::from, || {
        write_file(&manifest_path, &serde_json::to_vec(&manifest)?)?;
        if pending.try_exists()? {
            fs::remove_file(&pending)?;
        }
        Ok(())
    })?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn prepare_runtime_with_cache(
    control_root: &Path,
    bundled: &Path,
    key: &str,
    sources: RuntimeFiles,
    selection: Option<&[String]>,
    source_generation: Option<String>,
    overlay: Option<&RuntimeFiles>,
    stage: bool,
    windows_lua: bool,
    account_files_follow_control_root: bool,
    app_version: &str,
    stat_cache: &mut MaterializeStatCache,
) -> Result<Option<tempfile::TempDir>, CoreError> {
    let runtime = RuntimeDirs::isolated_user_data_dir(control_root, key)
        .ok_or_else(|| CoreError::Other("Invalid runtime package key".into()))?;
    safe(control_root, &format!("runtime/{key}"))?;
    fs::create_dir_all(&runtime)?;
    let _lock = lock_runtime(&runtime, true)?;
    match fs::remove_dir_all(safe(&runtime, COPY_STAGE)?) {
        Ok(()) => {}
        Err(error) if error.kind() == ErrorKind::NotFound => {}
        Err(error) => return Err(error.into()),
    }
    let fast_cache_path = runtime.join(FAST_CACHE_FILE);
    let fast_digest = if stage {
        compute_materialize_fast_digest(
            control_root,
            bundled,
            &runtime,
            key,
            &sources,
            selection,
            source_generation.as_deref(),
            overlay,
            windows_lua,
            account_files_follow_control_root,
            app_version,
        )
    } else {
        None
    };
    if stage && let Some(digest) = fast_digest {
        if load_materialize_fast_cache(&runtime).is_some_and(|cached| cached.digest == digest) {
            return Ok(None);
        }
    }
    let previous = current_manifest(&runtime, key)?;
    let mut resets = backup_source_overrides(
        control_root,
        &runtime,
        key,
        sources.keys(),
        source_generation.as_deref(),
        &previous,
    )?;
    if account_files_follow_control_root {
        heal_runtime_account_overrides(control_root, &runtime, key, &previous, &mut resets)?;
    }

    let mut selected = selected_schemas(key, &sources, selection)?;
    let mut choices = choices_for(control_root, key, &selected)?;
    let mut stored_models: BTreeMap<String, PathBuf> = BTreeMap::new();
    let mut held_back_models: BTreeMap<String, String> = BTreeMap::new();
    for id in &selected {
        if let Some(model) = choices.models.get(id)
            && model != crate::grammar_models::IMPORTED_MODEL_OFF
            && !stored_models.contains_key(model)
            && !held_back_models.contains_key(model)
            && let Some(spec) = crate::grammar_models::find_spec(model)
        {
            match crate::grammar_models::ensure_model_in_store(control_root, spec, Some(&runtime)) {
                crate::grammar_models::ModelStoreStatus::Stored(path) => {
                    stored_models.insert(model.clone(), path);
                }
                crate::grammar_models::ModelStoreStatus::HeldBackInRuntime(file_name) => {
                    held_back_models.insert(model.clone(), file_name);
                }
                crate::grammar_models::ModelStoreStatus::Unavailable => {}
            }
        }
        if let Some(model) = choices.rerankers.get(id)
            && !stored_models.contains_key(model)
            && !held_back_models.contains_key(model)
            && let Some(spec) = crate::grammar_models::reranker_spec(model)
        {
            match crate::grammar_models::ensure_model_in_store(control_root, spec, Some(&runtime)) {
                crate::grammar_models::ModelStoreStatus::Stored(path) => {
                    stored_models.insert(model.clone(), path);
                }
                crate::grammar_models::ModelStoreStatus::HeldBackInRuntime(file_name) => {
                    held_back_models.insert(model.clone(), file_name);
                }
                crate::grammar_models::ModelStoreStatus::Unavailable => {}
            }
        }
    }
    choices.models.retain(|id, model| {
        selected.contains(id)
            && (model == crate::grammar_models::IMPORTED_MODEL_OFF
                || stored_models.contains_key(model)
                || held_back_models.contains_key(model))
    });
    choices.rerankers.retain(|id, model| {
        selected.contains(id)
            && (stored_models.contains_key(model) || held_back_models.contains_key(model))
    });
    for (id, model) in choices.models.iter().chain(&choices.rerankers) {
        if let Some(parameters) = choices.parameters_for(id, model)
            && let Some(spec) = crate::grammar_models::downloadable_spec(model) {
            spec.validate_parameters(parameters)?;
        }
    }
    let mut generated = Files::new();
    let mut owned = RuntimeFiles::new();
    let mut schema_sources = Files::new();
    let mut bundled_files = RuntimeFiles::new();
    add_common_files(bundled, &sources, &mut bundled_files, stat_cache)?;
    if let Some(overlay) = overlay {
        for (path, source) in overlay.iter().filter(|(path, _)| {
            materialized_path(path)
                && !crate::generic_rime::is_excluded_path(path)
                && crate::addon::is_package_file(path)
        }) {
            // A package may already ship its own English translator or dictionary.
            if !sources.contains_key(path) {
                owned.insert(path.clone(), source.clone());
            }
        }
        if let Some(source) = owned.get("easy_en.schema.yaml") {
            schema_sources.insert("easy_en.schema.yaml".into(), source.read()?.into_owned());
        }
    }
    for (path, mut source) in sources {
        if !materialized_path(&path) || crate::generic_rime::is_excluded_path(&path) {
            crate::generic_rime::log_skipped_file(key, &path, "not_materialized");
            continue;
        }
        if path == "default.yaml" && !has_preset_default(source.read()?.as_ref()) {
            continue;
        }
        if path.ends_with(".schema.yaml") && !path.contains('/') {
            let mut bytes = source.read()?.into_owned();
            if key == crate::wanxiang::SCHEMA_ID && path == "wanxiang.schema.yaml"
                && let Some(updated) = crate::wanxiang::with_flypy_custom_patch(utf8(&bytes)?)
            {
                bytes = updated.into_bytes();
                source = RuntimeFile::Bytes(bytes.clone());
            }
            schema_sources.insert(path.clone(), bytes);
        }
        owned.insert(path, source);
    }
    if overlay.is_some() {
        if !schema_sources.contains_key("easy_en.schema.yaml") {
            return Err(CoreError::Other("Easy English has no schema source".into()));
        }
        if !selected.iter().any(|id| id == EASY_EN_ADDON_ID) {
            selected.push(EASY_EN_ADDON_ID.into());
        }
    }
    if let Some(entry) = owned.remove("rime.lua") {
        if let Some(lua) = crate::install::prepare_rime_lua_install(Some(utf8(&entry.read()?)?), &[]) {
            generated.insert("rime.lua".into(), lua.into_bytes());
        }
    }
    if !key.starts_with("builtin/") {
        add_bundled_dependencies(
            bundled,
            None,
            None,
            None,
            &owned,
            &Files::new(),
            &generated,
            &mut bundled_files,
        )?;
    }

    let mut user = Files::new();
    let mut runtime_overrides = previous.runtime_overrides.clone();
    if account_files_follow_control_root {
        runtime_overrides.remove(crate::account::USER_DICTIONARY);
        runtime_overrides.remove(crate::account::USER_WORD_REMOVALS);
    }
    let mut disk_hashes = BTreeMap::new();
    walk_files(&runtime, "", private_path, &mut |path, relative| {
        if resets.contains_key(relative) {
            runtime_overrides.remove(relative);
            return Ok(());
        }
        let tracked = previous.fingerprint(relative);
        let preserve = preserves_runtime_data(Path::new(relative));
        let is_account_user_file = relative == crate::account::USER_DICTIONARY
            || relative == crate::account::USER_WORD_REMOVALS;
        let seeds_file = owned.contains_key(relative)
            || bundled_files.contains_key(relative)
            || generated.contains_key(relative)
            || is_account_user_file
            || relative == crate::remove_filter::SCRIPT_PATH
            || relative == crate::grammar_hint::SCRIPT_PATH;
        if relative == keytao_core::english_mode::SETTINGS_FILE
            || relative == keytao_core::input_habits::HABITS_FILE
            || relative == keytao_core::input_habits::HABITS_LOCK_FILE
            || (tracked.is_none() && !user_path(relative) && !seeds_file)
        {
            return Ok(());
        }
        let digest = stat_cache.sha256_of(path)?;
        let changed = tracked != Some(&digest);
        disk_hashes.insert(relative.to_owned(), digest.clone());
        // If an untouched owned/generated YAML or Lua file became 0 bytes (e.g. power loss),
        // repair it from sources instead of treating the empty file as a user override.
        let lower = relative.to_ascii_lowercase();
        let is_empty_corrupt = changed
            && tracked.is_some()
            && !previous.runtime_overrides.contains(relative)
            && !previous.user_owned.contains_key(relative)
            && fs::symlink_metadata(path).is_ok_and(|m| m.is_file() && m.len() == 0)
            && (lower.ends_with(".yaml") || lower.ends_with(".yml") || lower.ends_with(".lua"))
            && (owned.contains_key(relative)
                || bundled_files.contains_key(relative)
                || generated.contains_key(relative));
        if is_empty_corrupt {
            resets.insert(relative.to_owned(), digest);
            return Ok(());
        }
        if changed {
            runtime_overrides.insert(relative.to_owned());
        }
        if relative == DEFAULT_CUSTOM[0]
            && !runtime_overrides.contains(relative)
            && let Some(default) = &previous.user_default
        {
            user.entry(relative.to_owned())
                .or_insert_with(|| default.as_bytes().to_vec());
            return Ok(());
        }
        if runtime_overrides.contains(relative)
            || (previous.user_owned.contains_key(relative) && !user.contains_key(relative))
        {
            let bytes = fs::read(path)?;
            if preserve {
                disk_hashes.insert(relative.to_owned(), sha256_reader(bytes.as_slice())?);
                user.insert(relative.to_owned(), bytes);
            } else {
                let bytes = strip_generated(relative, bytes)?;
                if !bytes.is_empty() || runtime_overrides.contains(relative) {
                    user.insert(relative.to_owned(), bytes);
                }
            }
        }
        Ok(())
    })?;

    let incoming = take_default_custom(&mut owned);
    let incoming = incoming.as_ref().map(RuntimeFile::read).transpose()?;
    let existing = take_default_custom(&mut user);
    let default = default_custom(
        incoming.as_deref(),
        existing.as_deref().filter(|bytes| !bytes.is_empty()),
        &selected,
    )?;
    if let Some(existing) = existing {
        if runtime_overrides.remove(DEFAULT_CUSTOM[1]) {
            runtime_overrides.insert(DEFAULT_CUSTOM[0].into());
        }
        user.insert(DEFAULT_CUSTOM[0].into(), existing);
    }
    generated.insert(DEFAULT_CUSTOM[0].into(), default);
    for (path, bytes) in &user {
        bundled_files.remove(path);
        if path != DEFAULT_CUSTOM[0] {
            generated.remove(path);
        }
        if path.ends_with(".schema.yaml") && !path.contains('/') {
            schema_sources.insert(path.clone(), bytes.clone());
        }
    }

    if crate::grammar_models::hold_back_relative_model_paths() {
        let is_local_pkg = crate::scheme::is_local_scheme_key(key);
        for model_id in choices.models.values().collect::<BTreeSet<_>>() {
            if let Some(spec) = crate::grammar_models::find_spec(model_id)
                && let Some(stored) = stored_models.get(model_id.as_str())
            {
                let link_name = if is_local_pkg {
                    format!("{}.gram", crate::grammar_models::imported_override_language(spec.id))
                } else {
                    spec.file_name.to_owned()
                };
                let _ = crate::wanxiang::link_or_copy_into_runtime(stored, &runtime.join(link_name));
            }
        }
    }
    regenerate_custom(
        &runtime,
        key,
        &selected,
        crate::ime_settings::read_candidate_page_size(control_root),
        &choices,
        &held_back_models,
        &mut owned,
        &mut generated,
        &user,
        &bundled_files,
    )?;
    if !key.starts_with("builtin/") && (!user.is_empty() || !generated.is_empty()) {
        add_bundled_dependencies(
            bundled,
            Some(&runtime),
            Some(&disk_hashes),
            Some(&resets),
            &owned,
            &user,
            &generated,
            &mut bundled_files,
        )?;
    }
    let schema_custom = |path: &str| {
        path.strip_suffix(".custom.yaml")
            .is_some_and(|schema| schema_sources.contains_key(&format!("{schema}.schema.yaml")))
    };
    let owned_custom = owned.iter()
        .filter(|(path, _)| schema_custom(path))
        .map(|(_, source)| source.read())
        .collect::<Result<Vec<_>, _>>()?;
    let user_and_generated_custom = user.iter().chain(&generated)
        .filter(|(path, _)| schema_custom(path))
        .map(|(_, bytes)| bytes.as_slice());
    let schema_configs = schema_sources.values().map(Vec::as_slice)
        .chain(owned_custom.iter().map(Cow::as_ref))
        .chain(user_and_generated_custom);
    let used = crate::account::runtime_dictionary_usage(schema_configs, |name| {
        if let Some(bytes) = user.get(name) {
            return Ok(Some(Cow::Borrowed(bytes.as_slice())));
        }
        owned.get(name).map(RuntimeFile::dictionary_header_fast).transpose()
    })?;
    crate::account::add_runtime_user_dictionary(
        control_root,
        |name| {
            if let Some(bytes) = user.get(name) {
                return Ok(Some(Cow::Borrowed(bytes.as_slice())));
            }
            owned.get(name).map(RuntimeFile::read).transpose()
        },
        &used,
        &user,
        &mut generated,
    )?;
    if runtime
        .join(crate::dictionary_editor::DIRECTORY)
        .try_exists()?
    {
        for id in &selected {
            let Some(schema) = schema_sources.get(&format!("{id}.schema.yaml")) else {
                continue;
            };
            let custom_file = format!("{id}.custom.yaml");
            let source = |relative: &str| -> Result<Option<Vec<u8>>, CoreError> {
                if let Some(bytes) = generated.get(relative).or_else(|| user.get(relative)) {
                    return Ok(Some(bytes.clone()));
                }
                owned
                    .get(relative)
                    .or_else(|| bundled_files.get(relative))
                    .map(|source| source.read().map(Cow::into_owned))
                    .transpose()
            };
            let (custom, _) = managed_custom::custom_base(&custom_file, source)?;
            let custom = custom.unwrap_or_default();
            if let Some((patched, tables)) = crate::dictionary_editor::project(
                &runtime,
                id,
                schema,
                utf8(&custom)?,
                |relative| {
                    source(relative)?
                        .ok_or_else(|| CoreError::Other(format!("缺少 Rime 词库：{relative}")))
                },
            )? {
                for (name, bytes) in tables {
                    if owned.contains_key(&name)
                        || user.contains_key(&name)
                        || bundled_files.contains_key(&name)
                        || generated.contains_key(&name)
                    {
                        return Err(CoreError::Other(format!("词库名称冲突：{name}")));
                    }
                    generated.insert(name, bytes);
                }
                generated.insert(custom_file, patched.into_bytes());
            }
        }
    }
    if windows_lua
        && let Some(entry) = user.get("rime.lua").or_else(|| generated.get("rime.lua"))
    {
        // Publish the same Lua inputs that the deployment receipt covers.
        let compatibility = keytao_core::WindowsLuaCompatibility::new(utf8(entry)?);
        for (path, source) in &mut owned {
            if (path.eq_ignore_ascii_case("lua/helpers.lua") || (path.ends_with(".schema.yaml") && !path.contains('/')))
                && let Some(patched) = compatibility.patch_source(path, &source.read()?)
            {
                *source = RuntimeFile::Bytes(patched.into_bytes());
            }
        }
        for (path, bytes) in generated.iter_mut().chain(&mut user) {
            if let Some(patched) = compatibility.patch_source(path, bytes) {
                *bytes = patched.into_bytes();
            }
        }
    }
    runtime_overrides.retain(|path| user.contains_key(path));
    bundled_files.extend(generated.into_iter().map(|(path, bytes)| (path, RuntimeFile::Bytes(bytes))));
    let prepared = write_runtime(
        &runtime,
        key,
        previous,
        owned,
        bundled_files,
        user,
        runtime_overrides,
        source_generation,
        &resets,
        &disk_hashes,
        stage,
    )?;
    if stage && prepared.is_none() {
        if let (Some(digest), Some(recorded_at)) = (fast_digest, current_unix_secs()) {
            let cache = MaterializeFastCache {
                version: FAST_CACHE_VERSION,
                recorded_at,
                digest,
            };
            if let Ok(bytes) = serde_json::to_vec(&cache) {
                let _ = keytao_core::write_file_atomic(&fast_cache_path, &bytes);
            }
        }
    } else {
        let _ = fs::remove_file(&fast_cache_path);
    }
    Ok(prepared)
}

fn selected_schemas(
    key: &str,
    sources: &RuntimeFiles,
    selection: Option<&[String]>,
) -> Result<Vec<String>, CoreError> {
    let configs: Vec<_> = sources
        .iter()
        .filter(|(path, _)| {
            DEFAULT_CUSTOM.contains(&path.as_str())
                || *path == "default.yaml"
                || (!path.contains('/') && path.ends_with(".schema.yaml"))
        })
        .map(|(path, source)| Ok((path.clone(), source.read()?.into_owned())))
        .collect::<Result<_, CoreError>>()?;
    let available = |id: &str| sources.contains_key(&format!("{id}.schema.yaml"));
    let mut schemas: Vec<_> = crate::package_schemas::enumerate(key, &configs, selection)?
        .into_iter()
        .filter(|schema| schema.selected && available(&schema.id))
        .map(|schema| schema.id)
        .collect();
    if schemas.is_empty() {
        schemas.extend(sources.keys().filter_map(|path| {
            (!path.contains('/'))
                .then(|| path.strip_suffix(".schema.yaml"))
                .flatten()
                .map(str::to_owned)
        }));
    }
    if schemas.is_empty() {
        return Err(CoreError::Other(format!(
            "Package {key} has no schema sources"
        )));
    }
    Ok(schemas)
}

fn has_preset_default(bytes: &[u8]) -> bool {
    serde_yaml::from_slice::<serde_yaml::Value>(bytes)
        .ok()
        .and_then(|value| value.as_mapping().cloned())
        .is_some_and(|map| map.contains_key(serde_yaml::Value::String("punctuator".into())))
}

fn add_common_files(
    bundled: &Path,
    sources: &RuntimeFiles,
    generated: &mut RuntimeFiles,
    stat_cache: &mut MaterializeStatCache,
) -> Result<(), CoreError> {
    if bundled.as_os_str().is_empty() && !sources.contains_key("default.yaml") {
        return Ok(());
    }
    for path in COMMON {
        if path == "opencc" {
            if bundled.as_os_str().is_empty() {
                continue;
            }
            walk_files(
                &bundled.join(path),
                path,
                private_path,
                &mut |source, relative| {
                    if !sources.contains_key(relative) {
                        generated.insert(relative.to_owned(), stat_cache.runtime_file_disk(source)?);
                    }
                    Ok(())
                },
            )?;
        } else if path == "default.yaml" {
            if !sources.get("default.yaml").map(RuntimeFile::read).transpose()?
                .is_some_and(|bytes| has_preset_default(&bytes))
            {
                if !bundled.as_os_str().is_empty()
                    && let Some(source) = optional_source_cached(&bundled.join(path), stat_cache)?
                {
                    generated.insert(path.to_owned(), source);
                } else if sources.contains_key("default.yaml") {
                    generated.insert(path.to_owned(), RuntimeFile::Bytes(include_bytes!("addon-default.yaml").to_vec()));
                }
            }
        } else if !sources.contains_key(path) && !bundled.as_os_str().is_empty() {
            if let Some(source) = optional_source_cached(&bundled.join(path), stat_cache)? {
                generated.insert(path.to_owned(), source);
            }
        }
    }
    Ok(())
}

fn is_runtime_config(path: &str) -> bool {
    (path.ends_with(".yaml") || path.ends_with(".yml"))
        && !path.ends_with(".dict.yaml")
        && !path.ends_with(".dict.yml")
        && !path.starts_with("opencc/")
}

fn is_dictionary_file(path: &str) -> bool {
    path.ends_with(".dict.yaml") || path.ends_with(".dict.yml")
}

fn collect_bundled_reference(value: &Value, preset: bool, groups: &mut Vec<Vec<String>>) {
    match value {
        Value::String(reference) => {
            let id = if preset {
                reference.as_str()
            } else {
                reference.split_once(':').map_or("", |(id, _)| id)
            };
            if id.is_empty() {
                return;
            }
            if id.ends_with(".yaml") || id.ends_with(".yml") {
                groups.push(vec![id.to_owned()]);
            } else if preset {
                groups.push(vec![format!("{id}.yaml"), format!("{id}.symbols.yaml")]);
            } else {
                groups.push(vec![format!("{id}.yaml")]);
            }
        }
        Value::Sequence(items) => {
            for item in items {
                collect_bundled_reference(item, preset, groups);
            }
        }
        Value::Mapping(_) => collect_bundled_candidates(value, groups),
        Value::Tagged(tagged) => collect_bundled_reference(&tagged.value, preset, groups),
        _ => {}
    }
}

fn collect_bundled_candidates(value: &Value, groups: &mut Vec<Vec<String>>) {
    match value {
        Value::Mapping(map) => {
            for (key, value) in map {
                let key = key
                    .as_str()
                    .unwrap_or("")
                    .rsplit('/')
                    .find(|part| !part.starts_with('@'))
                    .unwrap_or("");
                match key {
                    "dependencies" => {
                        let mut push_schema = |id: &str| {
                            if !id.is_empty() {
                                groups.push(vec![format!("{id}.schema.yaml")]);
                            }
                        };
                        match value {
                            Value::String(id) => push_schema(id),
                            Value::Sequence(items) => {
                                for item in items {
                                    if let Some(id) = item.as_str() {
                                        push_schema(id);
                                    }
                                }
                            }
                            _ => {}
                        }
                    }
                    "dictionary" | "packs" | "import_tables" => {
                        let mut push_dict = |id: &str| {
                            if !id.is_empty() {
                                groups.push(vec![
                                    format!("{id}.dict.yaml"),
                                    format!("{id}.dict.yml"),
                                ]);
                            }
                        };
                        match value {
                            Value::String(id) => push_dict(id),
                            Value::Sequence(items) => {
                                for item in items {
                                    if let Some(id) = item.as_str() {
                                        push_dict(id);
                                    }
                                }
                            }
                            _ => {}
                        }
                    }
                    "__include" | "__patch" | "import_preset" => {
                        collect_bundled_reference(value, key == "import_preset", groups);
                    }
                    _ => collect_bundled_candidates(value, groups),
                }
            }
        }
        Value::Sequence(items) => {
            for item in items {
                collect_bundled_candidates(item, groups);
            }
        }
        Value::Tagged(tagged) => collect_bundled_candidates(&tagged.value, groups),
        _ => {}
    }
}

/// Transitively pull librime built-in schemas, dictionaries, and presets from `bundled`
/// when referenced by package or user configs, without overriding package/user files.
fn add_bundled_dependencies(
    bundled: &Path,
    runtime: Option<&Path>,
    disk_hashes: Option<&BTreeMap<String, String>>,
    resets: Option<&BTreeMap<String, String>>,
    owned: &RuntimeFiles,
    user: &Files,
    generated: &Files,
    bundled_files: &mut RuntimeFiles,
) -> Result<(), CoreError> {
    let skip_runtime_disk = |path: &str| {
        disk_hashes.is_some_and(|hashes| hashes.contains_key(path))
            || resets.is_some_and(|entries| entries.contains_key(path))
    };
    if bundled.as_os_str().is_empty() || !bundled.is_dir() {
        return Ok(());
    }
    let mut pending: Vec<String> = owned
        .keys()
        .chain(user.keys())
        .chain(generated.keys())
        .chain(bundled_files.keys())
        .filter(|path| is_runtime_config(path))
        .cloned()
        .collect();
    let mut visited = BTreeSet::new();
    while let Some(path) = pending.pop() {
        if !visited.insert(path.clone()) {
            continue;
        }
        let bytes = if let Some(bytes) = generated.get(&path).or_else(|| user.get(&path)) {
            Cow::Borrowed(bytes.as_slice())
        } else if let Some(source) = owned.get(&path).or_else(|| bundled_files.get(&path)) {
            if is_dictionary_file(&path) {
                source.dictionary_header_fast()?
            } else {
                source.read()?
            }
        } else if let Some(runtime_dir) = runtime
            && !skip_runtime_disk(&path)
            && let Ok(on_disk) = safe(runtime_dir, &path)
            && fs::symlink_metadata(&on_disk).is_ok_and(|meta| meta.is_file())
        {
            let source = RuntimeFile::disk(&on_disk)?;
            let data = if is_dictionary_file(&path) {
                source.dictionary_header_fast()?.into_owned()
            } else {
                source.read()?.into_owned()
            };
            Cow::Owned(data)
        } else {
            continue;
        };
        let Ok(value) = crate::upload_bundle::yaml(&bytes, &path) else {
            continue;
        };
        let mut groups = Vec::new();
        collect_bundled_candidates(&value, &mut groups);
        for candidates in groups {
            let existing = candidates.iter().find(|candidate| {
                let candidate = candidate.as_str();
                owned.contains_key(candidate)
                    || user.contains_key(candidate)
                    || generated.contains_key(candidate)
                    || bundled_files.contains_key(candidate)
                    || runtime.is_some_and(|runtime_dir| {
                        !skip_runtime_disk(candidate)
                            && safe(runtime_dir, candidate)
                                .is_ok_and(|p| fs::symlink_metadata(&p).is_ok_and(|m| m.is_file()))
                    })
            });
            if let Some(existing) = existing {
                if !visited.contains(existing) {
                    pending.push(existing.clone());
                }
                continue;
            }
            for candidate in candidates {
                if private_path(&candidate) {
                    continue;
                }
                let Ok(source_path) = safe(bundled, &candidate) else {
                    continue;
                };
                if fs::symlink_metadata(&source_path).is_ok_and(|meta| meta.is_file()) {
                    bundled_files.insert(candidate.clone(), RuntimeFile::disk(&source_path)?);
                    if !visited.contains(&candidate) {
                        pending.push(candidate);
                    }
                    break;
                }
            }
        }
    }
    Ok(())
}

#[derive(Default)]
struct CommonUsage {
    dictionaries: BTreeMap<String, bool>,
    essay: bool,
    opencc: BTreeSet<String>,
    opencc_fallback: bool,
}

impl CommonUsage {
    fn scan(&mut self, value: &Value, files: &BTreeMap<&str, &RuntimeFile>) -> Option<()> {
        match value {
            Value::Mapping(map) => {
                for (key, value) in map {
                    let key = key.as_str().unwrap_or("").rsplit('/')
                        .find(|part| !part.starts_with('@'))
                        .unwrap_or("");
                    match key {
                        "dictionary" | "packs" | "import_tables" => {
                            let mut add = |name: &str| {
                                *self.dictionaries.entry(name.into()).or_default() |=
                                    key != "import_tables";
                            };
                            match value {
                                Value::String(name) if !name.is_empty() => {
                                    add(name);
                                }
                                Value::Sequence(names) => {
                                    for name in names {
                                        add(name.as_str()?);
                                    }
                                }
                                Value::String(_) | Value::Null => {}
                                _ => return None,
                            }
                        }
                        "__include" | "__patch" | "import_preset" => {
                            self.reference(value, key == "import_preset", files)?;
                        }
                        "dependencies" => {
                            let schemas = value.as_sequence()?;
                            for schema in schemas {
                                let name = format!("{}.schema.yaml", schema.as_str()?);
                                if !files.contains_key(name.as_str()) {
                                    return None;
                                }
                            }
                        }
                        "opencc_config" => {
                            let name = value.as_str()?;
                            if !name.is_empty() {
                                self.opencc.insert(format!("opencc/{name}"));
                            }
                        }
                        _ => self.scan(value, files)?,
                    }
                }
            }
            Value::Sequence(items) => {
                for item in items {
                    self.scan(item, files)?;
                }
            }
            Value::String(text) => {
                self.essay |= text == "essay.txt";
                if text.split('@').next() == Some("simplifier")
                    && files.contains_key("opencc/t2s.json")
                {
                    self.opencc.insert("opencc/t2s.json".into());
                }
                if text.starts_with("opencc/") {
                    self.opencc.insert(text.clone());
                }
            }
            Value::Tagged(_) => return None,
            _ => {}
        }
        Some(())
    }

    fn reference(
        &mut self,
        value: &Value,
        preset: bool,
        files: &BTreeMap<&str, &RuntimeFile>,
    ) -> Option<()> {
        match value {
            Value::String(reference) => {
                let id = if preset {
                    reference.as_str()
                } else {
                    reference.split_once(':').map_or("", |(id, _)| id)
                };
                if id.is_empty()
                    || (is_runtime_config(id) && files.contains_key(id))
                    || files.contains_key(format!("{id}.yaml").as_str())
                    || (preset && files.contains_key(format!("{id}.symbols.yaml").as_str()))
                {
                    return Some(());
                }
                None
            }
            Value::Sequence(items) => {
                for item in items {
                    self.reference(item, preset, files)?;
                }
                Some(())
            }
            Value::Mapping(_) => self.scan(value, files),
            _ => None,
        }
    }
}

fn common_usage(files: &BTreeMap<&str, &RuntimeFile>) -> Result<CommonUsage, CoreError> {
    let mut usage = CommonUsage::default();
    for (&path, source) in files {
        if path.ends_with(".lua") {
            // Lua can choose OpenCC data at runtime.
            usage.opencc_fallback = true;
        }
        if !is_runtime_config(path) {
            continue;
        }
        let config = crate::upload_bundle::yaml(&source.read()?, path);
        if config
            .ok()
            .and_then(|value| usage.scan(&value, files))
            .is_none()
        {
            usage.essay = true;
            usage.opencc_fallback = true;
            return Ok(usage);
        }
    }

    let mut checked = BTreeMap::new();
    while !usage.essay && let Some((id, primary)) = usage.dictionaries.pop_first() {
        if checked.get(&id).is_some_and(|&was_primary| was_primary || !primary) {
            continue;
        }
        checked.insert(id.clone(), primary);
        let name = format!("{id}.dict.yaml");
        let Some(source) = files.get(name.as_str()) else {
            usage.essay = true;
            break;
        };
        let header = crate::upload_bundle::yaml(&source.dictionary_header_fast()?, &name);
        let Some(header) = header.ok().filter(|header| {
            header.get("name").and_then(Value::as_str)
                .is_some_and(|name| !primary || name == id)
        }) else {
            usage.essay = true;
            break;
        };
        if usage.scan(&header, files).is_none() {
            usage.essay = true;
            usage.opencc_fallback = true;
            break;
        }
        usage.essay |= match header.get("vocabulary") {
            Some(value) => value.as_str().is_none_or(|name| {
                name.is_empty() || name.rsplit(['/', '\\']).next()
                    .is_some_and(|name| name.eq_ignore_ascii_case("essay"))
            }),
            None => match &header["use_preset_vocabulary"] {
                Value::Null | Value::Bool(false) => false,
                Value::String(value) => !value.eq_ignore_ascii_case("false"),
                _ => true,
            },
        };
    }
    Ok(usage)
}

fn opencc_assets(
    usage: CommonUsage,
    files: &BTreeMap<&str, &RuntimeFile>,
) -> Result<Option<BTreeSet<String>>, CoreError> {
    fn dependencies<'a>(value: &'a serde_json::Value, names: &mut Vec<&'a str>) -> Option<()> {
        match value {
            serde_json::Value::Object(map) => {
                for (key, value) in map {
                    if key == "file" {
                        names.push(value.as_str()?);
                    } else {
                        dependencies(value, names)?;
                    }
                }
            }
            serde_json::Value::Array(items) => {
                for item in items {
                    dependencies(item, names)?;
                }
            }
            _ => {}
        }
        Some(())
    }

    if usage.opencc_fallback {
        return Ok(None);
    }
    let mut pending = usage.opencc;
    let mut used = BTreeSet::new();
    while let Some(path) = pending.pop_first() {
        if used.contains(&path) {
            continue;
        }
        let Some(source) = files.get(path.as_str()) else {
            return Ok(None);
        };
        if path.ends_with(".json") {
            let Ok(config) = serde_json::from_slice(&source.read()?) else {
                return Ok(None);
            };
            let mut names = Vec::new();
            if dependencies(&config, &mut names).is_none() {
                return Ok(None);
            }
            for name in names {
                let name = name.trim_start_matches("./");
                let (parent, _) = path.rsplit_once('/').unwrap();
                let paths = [format!("{parent}/{name}"), format!("opencc/{name}")];
                let mut found = false;
                for path in paths {
                    if files.contains_key(path.as_str()) {
                        pending.insert(path);
                        found = true;
                    }
                }
                if !found {
                    return Ok(None);
                }
            }
        }
        used.insert(path);
    }
    Ok(Some(used))
}

fn optional_source_cached(
    path: &Path,
    stat_cache: &mut MaterializeStatCache,
) -> Result<Option<RuntimeFile>, CoreError> {
    if path.try_exists()? {
        Ok(Some(stat_cache.runtime_file_disk(path)?))
    } else {
        Ok(None)
    }
}

fn take_default_custom<T>(files: &mut BTreeMap<String, T>) -> Option<T> {
    let current = files.remove(DEFAULT_CUSTOM[0]);
    let legacy = files.remove(DEFAULT_CUSTOM[1]);
    current.or(legacy)
}

pub(crate) fn default_custom(
    package: Option<&[u8]>,
    user: Option<&[u8]>,
    schemas: &[String],
) -> Result<Vec<u8>, CoreError> {
    let mut package: serde_yaml::Value = serde_yaml::from_slice(package.unwrap_or(b"{}"))
        .map_err(|error| CoreError::Other(error.to_string()))?;
    if package.is_null() {
        package = serde_yaml::Mapping::new().into();
    }
    let mapping = package
        .as_mapping_mut()
        .ok_or_else(|| CoreError::Other("Package default custom must be a mapping".into()))?;
    let patch = crate::scheme_files::yaml_child_mapping(mapping, "patch", "Invalid default patch")
        .map_err(CoreError::Other)?;
    patch.insert(
        "schema_list".into(),
        serde_yaml::Value::Sequence(Vec::new()),
    );
    let package = serde_yaml::to_string(&package).map_err(|e| CoreError::Other(e.to_string()))?;
    let (merged, _) =
        crate::install::merge_local_default_custom(user.map(utf8).transpose()?, &package)
            .map_err(CoreError::Other)?;
    let mut merged: serde_yaml::Mapping =
        serde_yaml::from_str(&merged).map_err(|error| CoreError::Other(error.to_string()))?;
    let patch =
        crate::scheme_files::yaml_child_mapping(&mut merged, "patch", "Invalid default patch")
            .map_err(CoreError::Other)?;
    patch.retain(|key, _| !is_schema_list_key(key));
    let entries: Vec<_> = schemas
        .iter()
        .map(|id| BTreeMap::from([("schema", id)]))
        .collect();
    patch.insert(
        "schema_list".into(),
        serde_yaml::to_value(entries).map_err(|error| CoreError::Other(error.to_string()))?,
    );
    serde_yaml::to_string(&merged)
        .map(String::into_bytes)
        .map_err(|error| CoreError::Other(error.to_string()))
}

fn is_managed_lua_script(path: &str) -> bool {
    path == crate::remove_filter::SCRIPT_PATH || path == crate::grammar_hint::SCRIPT_PATH
}

fn is_stageable_config_yaml(path: &str) -> bool {
    path.ends_with(".custom.yaml")
        || is_managed_lua_script(path)
        || (!path.contains('/')
            && (path.ends_with(".yaml") || path.ends_with(".yml"))
            && !path.ends_with(".dict.yaml")
            && !path.ends_with(".dict.yml"))
}

#[allow(clippy::too_many_arguments)]
fn regenerate_custom(
    runtime: &Path,
    key: &str,
    schemas: &[String],
    page_size: Option<u8>,
    choices: &ModelChoices,
    held_back_models: &BTreeMap<String, String>,
    owned: &mut RuntimeFiles,
    generated: &mut Files,
    user: &Files,
    bundled: &RuntimeFiles,
) -> Result<(), CoreError> {
    let staging = tempfile::Builder::new()
        .prefix(".keytao-materialize-")
        .tempdir_in(runtime)?;
    let stage = staging.path();
    // Strip any KeyTao-generated blocks or hint scripts that leaked into an
    // earlier cloud archive so downloading and deploying it works cleanly.
    let strip_keys: Vec<String> = owned
        .keys()
        .filter(|path| path.ends_with(".custom.yaml") || is_managed_lua_script(path))
        .cloned()
        .collect();
    for path in strip_keys {
        let bytes = owned[&path].read()?.into_owned();
        if !managed_custom::is_generated(&path, &bytes) {
            continue;
        }
        if is_managed_lua_script(&path) {
            owned.remove(&path);
            continue;
        }
        if let Ok(text) = std::str::from_utf8(&bytes) {
            let stripped = if managed_custom::is_unedited_template_seed(text).unwrap_or(false) {
                String::new()
            } else {
                managed_custom::strip(text).map_err(CoreError::Other)?
            };
            if stripped.trim().is_empty() {
                owned.remove(&path);
            } else {
                owned.insert(path, RuntimeFile::Bytes(stripped.into_bytes()));
            }
        }
    }
    for (path, source) in owned
        .iter()
        .filter(|(path, _)| is_stageable_config_yaml(path))
    {
        let destination = safe(stage, path)?;
        fs::create_dir_all(destination.parent().unwrap())?;
        source.copy_to(&mut fs::File::create(destination)?)?;
    }
    let active: BTreeSet<String> = schemas.iter().cloned().collect();
    let mut shipped = crate::grammar_hint::shipped_grammar_languages(stage, &active);
    if !crate::addon_store::IDS.contains(&key) {
        shipped.retain(|_, language| crate::grammar_models::find_spec(language).is_some());
    }
    for path in user.keys() {
        owned.remove(path);
    }
    for (path, bytes) in user
        .iter()
        .filter(|(path, _)| is_stageable_config_yaml(path))
    {
        let destination = safe(stage, path)?;
        fs::create_dir_all(destination.parent().unwrap())?;
        fs::write(destination, bytes)?;
    }
    for id in schemas {
        let relative = format!("{id}.custom.yaml");
        let template = format!("custom/{relative}");
        if !owned.contains_key(&template)
            && !user.contains_key(&template)
            && !generated.contains_key(&template)
            && !bundled.contains_key(&template)
        {
            continue;
        }
        for path in [relative, template] {
            if let Some(bytes) = generated.get(&path) {
                let destination = safe(stage, &path)?;
                fs::create_dir_all(destination.parent().unwrap())?;
                fs::write(destination, bytes)?;
            } else if !owned.contains_key(&path)
                && !user.contains_key(&path)
                && let Some(source) = bundled.get(&path)
            {
                let destination = safe(stage, &path)?;
                fs::create_dir_all(destination.parent().unwrap())?;
                source.copy_to(&mut fs::File::create(destination)?)?;
            }
        }
    }
    if let Some(page_size) = page_size {
        fs::write(
            stage.join(keytao_core::english_mode::SETTINGS_FILE),
            serde_json::to_vec(&serde_json::json!({ "candidatePageSize": page_size }))?,
        )?;
    }
    managed_custom::regenerate_with_options(
        stage,
        key,
        &active,
        Some(&shipped),
        crate::scheme::is_local_scheme_key(key),
        choices,
        held_back_models,
    )
    .map_err(CoreError::Other)?;
    {
        for (id, model) in &choices.rerankers {
            if id == EASY_EN_ADDON_ID {
                continue;
            }
            let relative = format!("{id}.custom.yaml");
            let (base, _) =
                managed_custom::custom_base(&relative, |path| read_optional(&safe(stage, path)?))?;
            let content = String::from_utf8(base.unwrap_or_default())
                .map_err(|error| CoreError::Other(error.to_string()))?;
            let schema_path = safe(stage, &format!("{id}.schema.yaml"))?;
            let schema = crate::upload_bundle::read_rime_yaml(&fs::read(schema_path)?)
                .map_err(|error| CoreError::Other(error.to_string()))?;
            let custom = crate::upload_bundle::read_rime_yaml(content.as_bytes())
                .map_err(|error| CoreError::Other(error.to_string()))?;
            let Some(model_file) = held_back_models
                .get(model)
                .cloned()
                .or_else(|| crate::grammar_models::managed_reranker_model_path(key, model))
            else {
                continue;
            };
            let parameters = choices.parameters_for(id, model);
            let max_sentences = parameters.and_then(|v| v.get("max_sentences")).copied().unwrap_or(crate::grammar_models::RERANKER_MAX_SENTENCES);
            let cutoff = parameters.and_then(|v| v.get("sentence_cutoff_percent")).copied();
            let settings = filter_list::reranker_patch(stage, &schema, &custom, &model_file, max_sentences, cutoff);
            let patch = format!("{{{}}}", settings.join(", "));
            let updated = managed_custom::set_patch(&content, "sentence-reranker", Some(&patch))
                .map_err(CoreError::Other)?;
            managed_custom::write_custom(stage, &relative, &content, &updated).map_err(CoreError::Other)?;
        }
    }
    for path in managed_custom::generated_paths(stage).map_err(CoreError::Other)? {
        if is_managed_lua_script(&path) && user.contains_key(&path) {
            continue;
        }
        let bytes = fs::read(safe(stage, &path)?)?;
        if owned.get(&path).map(RuntimeFile::sha256).transpose()?.as_deref()
            != Some(sha256_reader(bytes.as_slice())?.as_str())
        {
            owned.remove(&path);
            generated.insert(path, bytes);
        }
    }
    Ok(())
}

fn optional_sha256(path: &Path) -> Result<Option<String>, CoreError> {
    match fs::File::open(path) {
        Ok(file) => Ok(Some(sha256_reader(file)?)),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn write_runtime(
    runtime: &Path,
    key: &str,
    previous: Manifest,
    mut owned: RuntimeFiles,
    mut generated: RuntimeFiles,
    user: Files,
    runtime_overrides: BTreeSet<String>,
    source_generation: Option<String>,
    resets: &BTreeMap<String, String>,
    disk_hashes: &BTreeMap<String, String>,
    stage: bool,
) -> Result<Option<tempfile::TempDir>, CoreError> {
    let user_default = user.get(DEFAULT_CUSTOM[0])
        .filter(|bytes| !bytes.is_empty())
        .map(|bytes| utf8(bytes).map(str::to_owned))
        .transpose()?;
    let user: RuntimeFiles = user.into_iter()
        .map(|(path, bytes)| (path, RuntimeFile::Bytes(bytes)))
        .collect();
    let builtin = key.starts_with("builtin/");
    let common_data = |path: &String| path == "essay.txt" || path.starts_with("opencc/");
    if generated.keys().any(common_data) || builtin && owned.keys().any(common_data) {
        let files = owned.iter().chain(&user).chain(&generated)
            .map(|(path, source)| (path.as_str(), source))
            .collect();
        let usage = common_usage(&files)?;
        let essay = usage.essay;
        let opencc = opencc_assets(usage, &files)?;
        let keep_common = |path: &str| match path {
            "essay.txt" => essay,
            path if path.starts_with("opencc/") => {
                opencc.as_ref().is_none_or(|used| used.contains(path))
            }
            _ => true,
        };
        generated.retain(|path, _| keep_common(path));
        if builtin {
            owned.retain(|path, _| keep_common(path));
        }
    }
    let fingerprint = |files: &RuntimeFiles| -> Result<BTreeMap<_, _>, CoreError> {
        files
            .iter()
            .map(|(name, source)| Ok((name.clone(), source.sha256()?.into_owned())))
            .collect()
    };
    let mut manifest = Manifest {
        package: key.into(),
        source_generation,
        owned: fingerprint(&owned)?,
        generated: fingerprint(&generated)?,
        user_owned: fingerprint(&user)?,
        user_default,
        runtime_overrides,
    };
    let is_local = crate::scheme::is_local_scheme_key(key);
    let mut files = owned;
    files.extend(user);
    for (path, source) in generated {
        if let Some(digest) = manifest.user_owned.get_mut(&path) {
            *digest = manifest.generated[&path].clone();
        }
        files.insert(path, source);
    }
    let mut writes = Vec::new();
    for (relative, source) in files {
        let path = safe(runtime, &relative)?;
        let target_sha256 = manifest.fingerprint(&relative).cloned();
        let existing_sha256 = match resets.get(&relative).or_else(|| disk_hashes.get(&relative)) {
            Some(digest) => Some(digest.clone()),
            None => optional_sha256(&path)?,
        };
        let previous_sha256 = if let Some(digest) = existing_sha256 {
            if target_sha256.as_deref() == Some(digest.as_str()) {
                continue;
            }
            if !is_local
                && !resets.contains_key(&relative)
                && !manifest.user_owned.contains_key(&relative)
                && previous.fingerprint(&relative) != Some(&digest)
            {
                return Err(CoreError::Other(format!(
                    "Modified runtime file: {relative}"
                )));
            }
            Some(digest)
        } else {
            None
        };
        writes.push((path, source, previous_sha256));
    }
    let mut removals = Vec::new();
    for (relative, hash) in previous.owned.iter().chain(&previous.generated).chain(
        previous.user_owned.get_key_value(crate::account::USER_DICTIONARY),
    ) {
        if manifest.fingerprint(relative).is_none()
            && (is_local
                || relative == crate::account::USER_DICTIONARY
                || !previous.user_owned.contains_key(relative))
        {
            let path = safe(runtime, relative)?;
            if let Some(actual) = optional_sha256(&path)? {
                if actual == *hash {
                    removals.push((path, actual));
                }
            }
        }
    }
    let pending_path = safe(runtime, PENDING)?;
    let patch = Pending {
        previous,
        next: manifest,
    };
    let manifest_path = safe(runtime, MANIFEST)?;
    let manifest_bytes = serde_json::to_vec(&patch.next)?;
    if stage {
        if let Some(bytes) = read_optional(&pending_path)? {
            removals.push((pending_path, sha256_reader(bytes.as_slice())?));
        }
        let existing = read_optional(&manifest_path)?;
        if existing.as_deref() != Some(manifest_bytes.as_slice()) {
            let digest = existing
                .map(|bytes| sha256_reader(bytes.as_slice()))
                .transpose()?;
            writes.push((manifest_path, RuntimeFile::Bytes(manifest_bytes), digest));
        }
        if writes.is_empty() && removals.is_empty() {
            return Ok(None);
        }
        let stage = tempfile::Builder::new()
            .prefix(STAGED_INPUTS_PREFIX)
            .tempdir_in(runtime)?;
        let mut edits = BTreeMap::new();
        let mut written_dirs = BTreeSet::from([stage.path().to_path_buf()]);
        for (path, source, previous_sha256) in writes {
            let relative = path.strip_prefix(runtime).unwrap();
            let target = stage.path().join(relative);
            source.write_staged(&target)?;
            keytao_core::push_ancestor_dirs(&mut written_dirs, stage.path(), &target);
            edits.insert(
                relative.to_owned(),
                StagedInput {
                    previous_sha256,
                    replace: true,
                },
            );
        }
        for (path, digest) in removals {
            let relative = path.strip_prefix(runtime).unwrap();
            edits.insert(
                relative.to_owned(),
                StagedInput {
                    previous_sha256: Some(digest),
                    replace: false,
                },
            );
        }
        keytao_core::flush_and_commit_note(written_dirs, runtime, CoreError::from, || {
            write_file(
                &stage.path().join(STAGED_INPUTS_MANIFEST),
                &serde_json::to_vec(&edits)?,
            )?;
            keytao_core::sync_dir(stage.path())?;
            Ok(())
        })?;
        return Ok(Some(stage));
    }
    let copy_stage = if writes.is_empty() {
        None
    } else {
        Some(tempfile::Builder::new().prefix(COPY_STAGE).rand_bytes(0).tempdir_in(runtime)?)
    };
    let mut staged_writes = Vec::new();
    if let Some(copy_stage) = &copy_stage {
        for (index, (path, source, _)) in writes.into_iter().enumerate() {
            let staged = copy_stage.path().join(index.to_string());
            source.write_staged(&staged)?;
            staged_writes.push((path, staged));
        }
        keytao_core::sync_dir(copy_stage.path())?;
    }
    if !staged_writes.is_empty() || !removals.is_empty() {
        write_file(&pending_path, &serde_json::to_vec(&patch)?)?;
    }
    let mut target_dirs = BTreeSet::from([runtime.to_path_buf()]);
    for (path, staged) in staged_writes {
        let relative = path
            .strip_prefix(runtime)
            .unwrap()
            .to_string_lossy()
            .replace('\\', "/");
        if let Some(digest) = resets.get(&relative)
            && optional_sha256(&path)?.as_ref() != Some(digest)
        {
            return Err(CoreError::Other(format!(
                "Modified runtime file: {relative}"
            )));
        }
        let parent = path.parent().unwrap();
        fs::create_dir_all(parent)?;
        fs::rename(staged, &path)?;
        keytao_core::push_ancestor_dirs(&mut target_dirs, runtime, &path);
    }
    for (path, _) in removals {
        fs::remove_file(&path)?;
        keytao_core::push_ancestor_dirs(&mut target_dirs, runtime, &path);
        let relative = path.strip_prefix(runtime).unwrap();
        if relative == Path::new("essay.txt") || relative.starts_with("opencc") {
            keytao_core::rt_log!(
                keytao_core::runtime_log::Level::Info,
                "app",
                "runtime_common_file_removed",
                path = path.display().to_string()
            );
        }
    }
    keytao_core::flush_and_commit_note(target_dirs, runtime, CoreError::from, || {
        write_file(&manifest_path, &manifest_bytes)?;
        if pending_path.try_exists()? {
            fs::remove_file(&pending_path)?;
        }
        Ok(())
    })?;
    Ok(None)
}

pub(crate) fn orphan_manifest(runtime: &Path, key: &str) -> Result<Option<Manifest>, CoreError> {
    let absent = |name| match fs::symlink_metadata(safe(runtime, name)?) {
        Ok(_) => Ok(false),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(true),
        Err(error) => Err(CoreError::from(error)),
    };
    if !absent(PENDING)? {
        return Ok(None);
    }
    let path = safe(runtime, MANIFEST)?;
    let metadata = match fs::symlink_metadata(&path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    if !metadata.is_file() || crate::package_fs::is_link(&metadata) {
        return Ok(None);
    }
    let mut manifest: Manifest = serde_json::from_slice(&fs::read(path)?)?;
    manifest.validate(key)?;
    Ok((manifest.package == key).then_some(manifest))
}

pub(crate) fn current_manifest(runtime: &Path, key: &str) -> Result<Manifest, CoreError> {
    let read = |path| read_optional(&safe(runtime, path)?);
    if let Some(bytes) = read(PENDING)? {
        let Pending { mut previous, mut next } = serde_json::from_slice(&bytes)?;
        previous.validate(key)?;
        next.validate(key)?;
        for path in next
            .owned
            .keys()
            .chain(next.generated.keys())
            .chain(next.user_owned.keys())
        {
            let current = optional_sha256(&safe(runtime, path)?)?;
            if current.as_ref() != next.fingerprint(path) {
                continue;
            }
            for (previous, next) in [
                (&mut previous.owned, &next.owned),
                (&mut previous.generated, &next.generated),
                (&mut previous.user_owned, &next.user_owned),
            ] {
                previous.remove(path);
                if let Some(digest) = next.get(path) {
                    previous.insert(path.clone(), digest.clone());
                }
            }
            previous.runtime_overrides.remove(path);
            if next.runtime_overrides.contains(path) {
                previous.runtime_overrides.insert(path.clone());
            }
        }
        return Ok(previous);
    }
    let bytes = match read(MANIFEST)? {
        Some(bytes) => Some(bytes),
        None => read(CONVERTED_MANIFEST)?,
    };
    let mut previous: Manifest = bytes
        .map(|bytes| serde_json::from_slice(&bytes))
        .transpose()?
        .unwrap_or_default();
    previous.validate(key)?;
    Ok(previous)
}

fn write_file(path: &Path, bytes: &[u8]) -> Result<(), CoreError> {
    if read_optional(path)?.as_deref() != Some(bytes) {
        let parent = path.parent().unwrap();
        fs::create_dir_all(parent)?;
        let mut temp = tempfile::NamedTempFile::new_in(parent)?;
        temp.write_all(bytes)?;
        temp.as_file().sync_all()?;
        temp.persist(path).map_err(|error| error.error)?;
    }
    Ok(())
}

#[cfg(test)]
pub(crate) use tests::materialize as prepare_runtime_for_test;

#[cfg(test)]
#[path = "../../keytao-core/tests/support/smoke_fixture.rs"]
mod smoke_fixture;

#[cfg(test)]
mod tests {
    use super::*;

    #[allow(clippy::too_many_arguments)]
    fn prepare_runtime(
        control_root: &Path, bundled: &Path, key: &str, sources: RuntimeFiles,
        selection: Option<&[String]>, source_generation: Option<String>,
        overlay: Option<&RuntimeFiles>, stage: bool, windows_lua: bool,
        account_files_follow_control_root: bool,
    ) -> Result<Option<tempfile::TempDir>, CoreError> {
        let mut stat_cache = MaterializeStatCache::new();
        prepare_runtime_with_cache(
            control_root, bundled, key, sources, selection, source_generation, overlay,
            stage, windows_lua, account_files_follow_control_root, "test", &mut stat_cache,
        )
    }

    pub(crate) fn materialize(
        control_root: &Path,
        bundled: &Path,
        key: &str,
        sources: Files,
        selection: Option<&[String]>,
        overlay: Option<&Files>,
    ) -> Result<(), CoreError> {
        materialize_with_account_policy(control_root, bundled, key, sources, selection, overlay, false)
    }

    fn materialize_with_account_policy(
        control_root: &Path,
        bundled: &Path,
        key: &str,
        sources: Files,
        selection: Option<&[String]>,
        overlay: Option<&Files>,
        account_files_follow_control_root: bool,
    ) -> Result<(), CoreError> {
        let overlay = overlay.cloned().map(runtime_files);
        prepare_runtime(
            control_root,
            bundled,
            key,
            runtime_files(sources),
            selection,
            None,
            overlay.as_ref(),
            false,
            cfg!(windows),
            account_files_follow_control_root,
        )
        .map(|_| ())
    }

    fn runtime_files(files: Files) -> RuntimeFiles {
        files.into_iter().map(|(path, bytes)| (path, RuntimeFile::Bytes(bytes))).collect()
    }

    #[test]
    fn changed_source_is_rejected_in_a_fresh_stage() {
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("source");
        let stage = tempfile::tempdir_in(dir.path()).unwrap();
        fs::write(&source, b"original").unwrap();
        let snapshot = RuntimeFile::disk(&source).unwrap();
        let first = stage.path().join("first");
        snapshot.write_staged(&first).unwrap();
        fs::write(&source, b"modified").unwrap();

        assert_eq!(fs::read(first).unwrap(), b"original");
        assert!(snapshot.write_staged(&stage.path().join("candidate")).is_err());
    }

    #[test]
    fn dictionary_body_validation_spans_buffer_boundaries() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("sample.dict.yaml");
        let header = b"---\nname: sample\n...\n";
        let mut dictionary = header.to_vec();
        dictionary.extend(std::iter::repeat_n(b'a', 16 * 1024 - 1));
        dictionary.extend_from_slice("字\tzi".as_bytes());
        fs::write(&path, &dictionary).unwrap();
        assert_eq!(RuntimeFile::disk(&path).unwrap().dictionary_header().unwrap().as_ref(), header);
        dictionary.push(0xff);
        fs::write(&path, dictionary).unwrap();
        assert!(RuntimeFile::disk(&path).unwrap().dictionary_header().is_err());
    }

    fn put(root: &Path, path: &str, content: &str) {
        let dest = root.join(path);
        fs::create_dir_all(dest.parent().unwrap()).unwrap();
        fs::write(dest, content).unwrap();
    }

    fn fixture(root: &Path, key: &str) -> Files {
        let package = root.join(format!("scheme-packages/cloud/{key}/files"));
        put(&package, "symbols.yaml", key);
        put(
            &package,
            &format!("{key}.schema.yaml"),
            &format!("schema: {{schema_id: {key}, name: {key}}}\n"),
        );
        put(&package, "rime.lua", &format!("require('{key}')\n"));
        put(&package, &format!("lua/{key}.lua"), key);
        put(&package, "opencc/owned.json", key);
        let mut files = Files::new();
        walk_files(&package, "", |_| false, &mut |path, relative| {
            files.insert(relative.into(), fs::read(path)?);
            Ok(())
        })
        .unwrap();
        files
    }

    #[test]
    fn materialize_keeps_comment_only_schema_custom() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut sources = fixture(root, "keydo");
        let custom = b"# Optional settings\n";
        sources.insert("keydo.custom.yaml".into(), custom.to_vec());

        materialize(root, &root.join("rime-data"), "keydo", sources, None, None).unwrap();

        let runtime = RuntimeDirs::isolated_user_data_dir(root, "keydo").unwrap();
        assert_eq!(fs::read(runtime.join("keydo.custom.yaml")).unwrap(), custom);
    }

    #[test]
    fn optional_common_data_tracks_dictionary_imports_and_preserves_runtime_edits() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("rime-data");
        put(&bundled, "essay.txt", "preset vocabulary");
        put(&bundled, "opencc/t2s.json", r#"{"dicts":[{"file":"obsolete.ocd2"},{"file":"edited.ocd2"}]}"#);
        put(&bundled, "opencc/obsolete.ocd2", "data");
        put(&bundled, "opencc/edited.ocd2", "data");
        put(&bundled, "opencc/unrelated.json", "{}");

        let mut sources = Files::from([
            (
                "sample.schema.yaml".into(),
                b"schema: {schema_id: sample, name: Sample}\n__include: config:/sample\n"
                    .to_vec(),
            ),
            (
                "config.yaml".into(),
                b"sample: {translator: {dictionary: sample}, engine: {filters: [simplifier]}}\n"
                    .to_vec(),
            ),
            ("sample.dict.yaml".into(), b"---\nname: sample\nimport_tables: [tables/extra]\n...\n".to_vec()),
            ("tables/extra.dict.yaml".into(), b"---\nname: tables/extra\nuse_preset_vocabulary: 'TRUE'\n...\n".to_vec()),
            ("opencc/package.json".into(), b"package data".to_vec()),
        ]);
        materialize(root, &bundled, "sample", sources.clone(), None, None).unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, "sample").unwrap();
        assert!(runtime.join("essay.txt").is_file());
        assert!(runtime.join("opencc/t2s.json").is_file());
        assert!(runtime.join("opencc/obsolete.ocd2").is_file());
        assert!(!runtime.join("opencc/unrelated.json").exists());
        put(&runtime, "opencc/edited.ocd2", "user edit");

        sources.insert("config.yaml".into(), b"sample: {translator: {dictionary: sample}}\n".to_vec());
        sources.insert("tables/extra.dict.yaml".into(), b"---\nname: tables/extra\nuse_preset_vocabulary: false\n...\n".to_vec());
        materialize(root, &bundled, "sample", sources, None, None).unwrap();
        assert!(!runtime.join("essay.txt").exists());
        assert!(!runtime.join("opencc/t2s.json").exists());
        assert!(!runtime.join("opencc/obsolete.ocd2").exists());
        assert_eq!(fs::read(runtime.join("opencc/edited.ocd2")).unwrap(), b"user edit");
        assert_eq!(fs::read(runtime.join("opencc/package.json")).unwrap(), b"package data");
    }

    pub(crate) fn hashes(root: &Path) -> BTreeMap<String, String> {
        let mut digests = BTreeMap::new();
        walk_files(root, "", |_| false, &mut |path, relative| {
            #[cfg(target_os = "macos")]
            let digest = {
                let md5 = std::process::Command::new("md5")
                    .arg("-q")
                    .arg(path)
                    .output()?;
                assert!(
                    md5.status.success(),
                    "{}",
                    String::from_utf8_lossy(&md5.stderr)
                );
                utf8(&md5.stdout)?.trim().to_owned()
            };
            #[cfg(not(target_os = "macos"))]
            let digest = sha256_reader(fs::File::open(path)?)?;
            digests.insert(relative.into(), digest);
            Ok(())
        })
        .unwrap();
        digests
    }

    #[test]
    fn local_redeploy_keeps_runtime_data_and_updates_untouched_sources() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("rime-data");
        let key = "local-example";
        let mut sources = fixture(root, key);
        let edited = [
            (
                "white_replace/A_custom_phrases.txt",
                "template\tab\n",
                "new phrase\tab\n",
            ),
            ("lua/TJ/stats.txt", "0", "24"),
            (
                "example.user.dict.yaml",
                "name: example.user\n...\n",
                "name: example.user\n...\n新\tab\n",
            ),
            ("dicts/user.dict", "initial", "edited"),
            ("phrases.txt", "to be cleared", ""),
        ];
        for (path, template, _) in edited {
            sources.insert(path.into(), template.as_bytes().to_vec());
        }
        sources.insert("images/.nomedia".into(), Vec::new());
        sources.insert("dicts/reference.txt".into(), b"older package".to_vec());
        let run = |inputs| {
            materialize(root, &bundled, key, inputs, None, None).unwrap();
        };
        run(sources.clone());
        let runtime = RuntimeDirs::isolated_user_data_dir(root, key).unwrap();
        put(&runtime, &format!("{COPY_STAGE}/orphan"), "interrupted copy");
        for (path, _, current) in edited {
            put(&runtime, path, current);
        }
        put(&runtime, "lua/TJ/generated.yaml", "daily: 7\n");
        put(&runtime, "example.userdb/CURRENT", "learned words");
        sources.insert("dicts/reference.txt".into(), b"updated package".to_vec());
        sources.remove("lua/TJ/stats.txt");

        let stage = prepare_runtime(
            root,
            &bundled,
            key,
            runtime_files(sources.clone()),
            None,
            None,
            None,
            true,
            false,
            false,
        )
        .unwrap()
        .unwrap();
        assert!(!runtime.join(COPY_STAGE).exists());
        let staged: BTreeMap<PathBuf, StagedInput> = serde_json::from_slice(
            &fs::read(stage.path().join(STAGED_INPUTS_MANIFEST)).unwrap(),
        )
        .unwrap();
        assert!(staged.contains_key(Path::new("dicts/reference.txt")));
        for (path, _, _) in edited {
            assert!(!staged.contains_key(Path::new(path)), "{path}");
        }
        drop(stage);

        for _ in 0..2 {
            run(sources.clone());
            for (path, _, expected) in edited {
                assert_eq!(
                    fs::read(runtime.join(path)).unwrap(),
                    expected.as_bytes(),
                    "{path}"
                );
            }
        }
        assert_eq!(
            fs::read(runtime.join("dicts/reference.txt")).unwrap(),
            b"updated package"
        );
        assert_eq!(
            fs::read(runtime.join("lua/TJ/generated.yaml")).unwrap(),
            b"daily: 7\n"
        );
        assert_eq!(
            fs::read(runtime.join("example.userdb/CURRENT")).unwrap(),
            b"learned words"
        );
        assert!(runtime.join("images/.nomedia").is_file());
    }

    #[test]
    #[cfg(not(target_os = "ios"))]
    fn reimport_generation_failed_staged_apply_preserves_the_edit_until_retry() {
        if crate::run_librime_test_in_child(
            "runtime_materialize::tests::reimport_generation_failed_staged_apply_preserves_the_edit_until_retry",
        ) {
            return;
        }
        use crate::scheme_host::tests::AddonHost;
        use keytao_core::{DeployStep, isolated_deploy::deploy_packages};

        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let host = AddonHost::new(root);
        let source = root.join("source");
        smoke_fixture::write(&source).unwrap();
        let key =
            crate::packages::import_local_scheme(&host.core, &source, "Example", None).unwrap();
        materialize_installed_package(&host.core, root, &source, &key).unwrap();
        let runtime = root.join("runtime").join(&key);
        let schema = format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID);
        let original = fs::read_to_string(source.join(&schema)).unwrap();
        let edited = format!("{original}\n# user edit\n");
        fs::write(runtime.join(&schema), &edited).unwrap();
        let manifest = runtime.join(MANIFEST);
        let old_manifest = fs::read(&manifest).unwrap();
        crate::packages::import_local_scheme(&host.core, &source, "Example", Some(&key)).unwrap();
        let (targets, stages) =
            prepare_deploy_targets(&host.core, root, &source, Some(&key)).unwrap();
        let staged = stages[0].path().join(MANIFEST);
        let mut failed = false;
        let data = Some(host.core.env().data_dir.as_path());
        let error = deploy_packages(root, &source, data, &targets, |event| {
            if event.step == DeployStep::Compile && !failed {
                fs::remove_file(&staged).unwrap();
                failed = true;
            }
        })
        .unwrap_err();
        assert!(failed);
        assert!(error.contains("write package input"), "{error}");
        assert_eq!(fs::read_to_string(runtime.join(&schema)).unwrap(), edited);
        assert_eq!(fs::read(&manifest).unwrap(), old_manifest);
        let migration = fs::read_dir(root.join("migrations"))
            .unwrap()
            .map(|entry| entry.unwrap())
            .find(|entry| {
                entry
                    .file_name()
                    .to_string_lossy()
                    .starts_with(&format!("removed-{key}-"))
            })
            .unwrap();
        assert_eq!(
            fs::read_to_string(migration.path().join(&schema)).unwrap(),
            edited
        );

        let (targets, _stages) =
            prepare_deploy_targets(&host.core, root, &source, Some(&key)).unwrap();
        deploy_packages(root, &source, data, &targets, |_| {}).unwrap();
        assert_eq!(fs::read_to_string(runtime.join(schema)).unwrap(), original);
        let stored: serde_json::Value = serde_json::from_slice(
            &PackageStore::new(&host.core)
                .read_metadata_bytes(&key)
                .unwrap(),
        )
        .unwrap();
        let new: serde_json::Value = serde_json::from_slice(&fs::read(manifest).unwrap()).unwrap();
        let old: serde_json::Value = serde_json::from_slice(&old_manifest).unwrap();
        assert!(new["source_generation"].is_string());
        assert_ne!(old["source_generation"], new["source_generation"]);
        assert_eq!(stored["import_id"], new["source_generation"]);
    }

    #[test]
    fn dictionary_editor_redeploys_reordered_recoded_and_hand_edited_words() {
        if crate::run_librime_test_in_child(
            "runtime_materialize::tests::dictionary_editor_redeploys_reordered_recoded_and_hand_edited_words",
        ) {
            return;
        }
        struct Sink;
        impl crate::EventSink for Sink {
            fn emit(&self, _: crate::CoreEvent) {}
        }
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("rime-data");
        let core = Core::new(
            crate::AppEnv {
                data_dir: root.into(),
                cache_dir: root.join("cache"),
                resource_dir: root.into(),
                app_version: "test".into(),
                platform: crate::Platform::MacOs,
            },
            std::sync::Arc::new(Sink),
        )
        .unwrap();
        smoke_fixture::write_with_user_dictionary(&bundled, true).unwrap();
        let id = smoke_fixture::SCHEMA_ID;
        let main = format!("{id}.dict.yaml");
        let base = fs::read_to_string(bundled.join(&main))
            .unwrap()
            .replace(id, "base");
        put(&bundled, "base.dict.yaml", &base);
        put(
            &bundled,
            "extra.dict.yaml",
            "name: extra\nversion: '1'\n...\n",
        );
        put(
            &bundled,
            &main,
            &format!(
                "name: {id}\nversion: '1'\nsort: original\nuse_preset_vocabulary: false\nimport_tables: [base, extra]\n...\n"
            ),
        );
        let key = "builtin/keytao";
        put(
            root,
            RuntimeDirs::MIGRATION_MARKER,
            &serde_json::json!({"version":1, "runtime_package":key}).to_string(),
        );
        let deploy = |key| {
            let (targets, _stages) = prepare_deploy_targets(&core, root, &bundled, key).unwrap();
            keytao_core::isolated_deploy::deploy_packages(root, &bundled, None, &targets, |_| {})
                .unwrap();
        };
        deploy(None);
        let schemas = crate::dictionary_editor::package_schemas(&core, root, key).unwrap();
        assert_eq!(schemas.iter().map(|item| item.id.as_str()).collect::<Vec<_>>(), [id]);
        let run = RuntimeDirs::isolated_user_data_dir(root, key).unwrap();
        let words: Vec<String> = smoke_fixture::WORDS
            .iter()
            .map(|word| word.to_string())
            .collect();
        let mut ordered = words.clone();
        ordered.swap(0, 1);
        ordered.insert(1, "新词".into());
        crate::dictionary_editor::edit(
            &core,
            None,
            root,
            key,
            id,
            "aa",
            &words,
            &ordered,
            Some(("丙", "bc", "丙改")),
            false,
        )
        .unwrap();
        assert!(
            crate::dictionary_editor::edit(&core, None, root, key, id, "aa", &words, &ordered, None, false)
                .is_err()
        );
        // Hide one word from this code after reordering; its other code must still work.
        ordered.retain(|word| word != "丙");
        let visible: Vec<_> = ordered.iter().filter(|word| word.as_str() != "丁").cloned().collect();
        crate::dictionary_editor::edit(&core, None, root, key, id, "aa", &ordered, &visible, None, false)
            .unwrap();
        let manual = base + "手改\tcd\n丁\tdg\n";
        put(&run, "base.dict.yaml", &manual);
        deploy(Some(key));
        put(
            &bundled,
            "extra.dict.yaml",
            "name: extra\nversion: '2'\n...\n升级\tef\n",
        );
        deploy(None);
        assert_eq!(
            fs::read_to_string(run.join("base.dict.yaml")).unwrap(),
            manual
        );
        let ime = keytao_core::ImeRuntime::with_dirs(root, bundled.to_string_lossy().into_owned());
        ime.init_without_deploy().unwrap();
        let session = ime.create_session().unwrap();
        let candidates = |code: &str| {
            session.reset().unwrap();
            for key in code.bytes() {
                session.process_key_result(key.into(), 0).unwrap();
            }
            session
                .state()
                .candidates
                .into_iter()
                .map(|candidate| candidate.text)
                .collect::<Vec<_>>()
        };
        assert_eq!(&candidates("aa")[..3], ["乙", "新词", "甲"]);
        let target = session.candidate_word_action(1).expect("clicked candidate");
        assert_eq!(target.package_key.as_deref(), Some(key));
        assert_eq!(target.schema.as_deref(), Some(id));
        assert_eq!(target.code.as_deref(), Some("aa"));
        assert_eq!(target.word.as_deref(), Some("新词"));
        let page_size = session.state().page_size;
        let expanded = session.all_candidates_limited(96).unwrap();
        assert!(expanded.len() > page_size);
        assert!(!expanded.iter().any(|entry| entry.text == "丁"));
        assert_eq!(session.candidate_word_action_global(page_size).unwrap().word.as_deref(),
            Some(expanded[page_size].text.as_str()));
        assert_eq!(session.state().page, 0);
        session.set_input_policy(keytao_core::InputContextPolicy {
            allow_explicit_word_actions: true,
            ..keytao_core::InputContextPolicy::private()
        });
        assert!(!session.input_policy().learning);
        assert_eq!(session.candidate_word_action(1), Some(target));
        assert_eq!(
            session.candidate_word_action_global(page_size).unwrap().word.as_deref(),
            Some(expanded[page_size].text.as_str())
        );
        assert!(!candidates("aa").contains(&"丙".into()));
        assert_eq!(candidates("bc"), ["丙改"]);
        assert_eq!(crate::dictionary_editor::candidate_codes(root, key, id, "丙改").unwrap(), ["bc"]);
        assert_eq!(candidates("cd"), ["手改"]);
        assert_eq!(candidates("dg"), ["丁"]);
        assert_eq!(candidates("ef"), ["升级"]);
        session.set_input_policy(keytao_core::InputContextPolicy::private());
        assert!(session.candidate_word_action(0).is_none());
        assert!(session.candidate_word_action_global(0).is_none());
        assert!(run.join(format!("{id}.userdb")).is_dir());
    }

    #[test]
    fn windows_lua_compatibility_does_not_invalidate_the_deployment_receipt() {
        if crate::run_librime_test_in_child(
            "runtime_materialize::tests::windows_lua_compatibility_does_not_invalidate_the_deployment_receipt",
        ) {
            return;
        }
        struct Sink;
        impl crate::EventSink for Sink {
            fn emit(&self, _: crate::CoreEvent) {}
        }
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("rime-data");
        let core = Core::new(
            crate::AppEnv {
                data_dir: root.to_owned(),
                cache_dir: root.join("cache"),
                resource_dir: root.to_owned(),
                app_version: "test".into(),
                platform: crate::Platform::Windows,
            },
            std::sync::Arc::new(Sink),
        )
        .unwrap();
        smoke_fixture::write(&bundled).unwrap();
        let schema = format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID);
        let upstream_schema = fs::read_to_string(bundled.join(&schema)).unwrap().replace(
            "- table_translator",
            "- table_translator\n    - lua_translator@sample",
        );
        put(&bundled, &schema, &upstream_schema);
        put(&bundled, "rime.lua", "sample = require('sample')\n");
        put(&bundled, "lua/sample.lua", "return function() end\n");
        let upstream_helpers = concat!(
            "local function is_key(key, key_event)\n",
            "    local target_key = string.char(key_event.keycode) -- 当前按键对应字符\n\n",
            "    -- 若无目标键位，则交由其它函数进行判断\n",
            "    if not key then\n",
            "        return true\n",
            "    end\n",
            "    return target_key == key\n",
            "end\n",
        );
        put(&bundled, "lua/helpers.lua", upstream_helpers);
        let key = "builtin/keytao";
        put(
            root,
            RuntimeDirs::MIGRATION_MARKER,
            &serde_json::json!({"version": 1, "runtime_package": key}).to_string(),
        );
        let (targets, _stages) = prepare_deploy_targets(&core, root, &bundled, Some(key)).unwrap();
        keytao_core::isolated_deploy::deploy_packages(root, &bundled, None, &targets, |_| {})
            .unwrap();
        let runtime = RuntimeDirs::resolve(root, &bundled).unwrap().user_data_dir;
        assert!(keytao_core::schema_install_state_with_shared(root, &bundled).deployed);
        let changed = keytao_core::patch_windows_lua_compatibility(&runtime).unwrap();
        assert!(
            keytao_core::schema_install_state_with_shared(root, &bundled).deployed,
            "IME startup Lua compatibility invalidated the receipt: {changed:?}"
        );
        assert!(changed.is_empty());
        assert!(
            fs::read_to_string(runtime.join(&schema))
                .unwrap()
                .contains("lua_translator@*sample")
        );
        assert_eq!(
            fs::read_to_string(bundled.join(&schema)).unwrap(),
            upstream_schema
        );
        let helpers = fs::read_to_string(runtime.join("lua/helpers.lua")).unwrap();
        assert!(helpers.contains("keycode >= 0x7f"));
        assert_eq!(
            fs::read_to_string(bundled.join("lua/helpers.lua")).unwrap(),
            upstream_helpers
        );
        put(&runtime, "lua/helpers.lua", &(helpers + "-- local edit\n"));
        assert!(!keytao_core::schema_install_state_with_shared(root, &bundled).deployed);
        assert!(keytao_core::schema_build_is_available(root));
    }

    #[test]
    fn package_assets_and_overlays_stay_isolated_on_repeat() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("rime-data");
        put(&bundled, "default.yaml", "schema_list: []\n");
        put(&bundled, "symbols.yaml", "not used");
        put(&bundled, "opencc/owned.json", "not used");
        put(&bundled, "opencc/missing.json", "common");
        put(
            root,
            "default.custom.yaml",
            "patch: {schema_list: [{schema: old}], schema_list/@next: {schema: foreign}, schema_list/@0/schema: foreign, menu/page_size: 8}\n",
        );
        put(
            root,
            keytao_core::english_mode::SETTINGS_FILE,
            r#"{"candidatePageSize": 7}"#,
        );
        put(root, "squirrel.custom.yaml", "patch: {user: true}\n");
        put(root, "custom_phrase.txt", "user phrases");
        put(root, "private.dict.yaml", "user dictionary");
        put(root, "owned.dict.yaml", "package dictionary");
        put(root, "dictionary.userdb/no-copy.dict.yaml", "leveldb");
        put(root, "sync/no-copy.dict.yaml", "sync");
        let owners = BTreeMap::from([(
            "owned.dict.yaml".into(),
            BTreeSet::from([sha256_reader("package dictionary".as_bytes()).unwrap()]),
        )]);
        let legacy = user_files(root, &owners, &root.join("sync")).unwrap();
        assert_eq!(legacy.len(), 4);
        let overlay = Files::from([
            (
                "easy_en.schema.yaml".into(),
                b"schema: {schema_id: easy_en, name: Easy English}\n".to_vec(),
            ),
            ("easy_en.dict.yaml".into(), b"english".to_vec()),
            ("lua/easy_en.lua".into(), b"module".to_vec()),
        ]);
        for (key, english) in [("keytao", Some(&overlay)), ("keydo", None)] {
            let runtime = RuntimeDirs::isolated_user_data_dir(root, key).unwrap();
            let mut manifest = Manifest {
                package: key.into(),
                user_default: Some(utf8(&legacy[DEFAULT_CUSTOM[0]]).unwrap().into()),
                ..Default::default()
            };
            for (path, bytes) in &legacy {
                put(&runtime, path, utf8(bytes).unwrap());
                manifest.user_owned.insert(
                    path.clone(),
                    sha256_reader(bytes.as_slice()).unwrap(),
                );
            }
            put(&runtime, MANIFEST, &serde_json::to_string(&manifest).unwrap());
            materialize(root, &bundled, key, fixture(root, key), None, english).unwrap();
        }
        let ta = RuntimeDirs::for_package(root, &bundled, "keytao").unwrap();
        let kd = RuntimeDirs::for_package(root, &bundled, "keydo").unwrap();
        assert_ne!(ta.user_data_dir, kd.user_data_dir);
        for dirs in [&ta, &kd] {
            let key = dirs.active_package_key.as_deref().unwrap();
            let run = &dirs.user_data_dir;
            assert_eq!(
                fs::read_to_string(dirs.shared_data_dir.join("symbols.yaml")).unwrap(),
                key
            );
            assert_eq!(fs::read_to_string(run.join("symbols.yaml")).unwrap(), key);
            assert_eq!(
                fs::read_to_string(run.join("opencc/owned.json")).unwrap(),
                key
            );
            assert!(run.join(format!("{key}.schema.yaml")).is_file());
            assert_eq!(
                fs::read_to_string(run.join("opencc/missing.json")).unwrap(),
                "common"
            );
            assert_eq!(
                fs::read_to_string(run.join("private.dict.yaml")).unwrap(),
                "user dictionary"
            );
            assert_eq!(
                fs::read_to_string(run.join("custom_phrase.txt")).unwrap(),
                "user phrases"
            );
            assert_eq!(
                fs::read_to_string(run.join("squirrel.custom.yaml")).unwrap(),
                "patch: {user: true}\n"
            );
            assert!(!run.join("owned.dict.yaml").exists());
            assert!(!run.join("dictionary.userdb").exists());
            assert!(!run.join("sync").exists());
            let default = fs::read_to_string(run.join("default.custom.yaml")).unwrap();
            assert!(default.contains("menu/page_size: 8"));
            assert!(!default.contains("schema_list/"));
            assert!(
                fs::read_to_string(run.join(format!("{key}.custom.yaml")))
                    .unwrap()
                    .contains("menu/page_size: 7")
            );
            let manifest: Manifest =
                serde_json::from_slice(&fs::read(run.join(MANIFEST)).unwrap()).unwrap();
            assert!(manifest.user_owned.contains_key("squirrel.custom.yaml"));
            assert!(manifest.generated.contains_key("opencc/missing.json"));
            assert_eq!(
                manifest.owned.contains_key("easy_en.schema.yaml"),
                key == "keytao"
            );
            if key == "keytao" {
                assert_eq!(
                    keytao_core::parse_schema_list(&default),
                    ["keytao", "easy_en"]
                );
                assert!(run.join("easy_en.custom.yaml").is_file());
                assert!(!run.join("lua/keydo.lua").exists());
            } else {
                assert_eq!(keytao_core::parse_schema_list(&default), ["keydo"]);
                assert!(!run.join("easy_en.schema.yaml").exists());
                assert!(!run.join("lua/easy_en.lua").exists());
                assert!(!run.join("lua/keytao.lua").exists());
            }
        }
        put(&ta.user_data_dir, "dictionary.userdb/LOCK", "live leveldb");
        let before = hashes(&root.join("runtime"));
        materialize(
            root,
            &bundled,
            "keytao",
            fixture(root, "keytao"),
            None,
            Some(&overlay),
        )
        .unwrap();
        assert_eq!(hashes(&root.join("runtime")), before);

        put(
            &ta.user_data_dir,
            "squirrel.custom.yaml",
            "patch: {runtime_edit: true}\n",
        );
        let other_before = hashes(&kd.user_data_dir);
        materialize(
            root,
            &bundled,
            "keytao",
            fixture(root, "keytao"),
            None,
            None,
        )
        .unwrap();
        assert!(!ta.user_data_dir.join("easy_en.schema.yaml").exists());
        assert!(!ta.user_data_dir.join("easy_en.custom.yaml").exists());
        assert_eq!(
            fs::read_to_string(ta.user_data_dir.join("squirrel.custom.yaml")).unwrap(),
            "patch: {runtime_edit: true}\n"
        );
        assert_eq!(
            fs::read_to_string(ta.user_data_dir.join("dictionary.userdb/LOCK")).unwrap(),
            "live leveldb"
        );
        assert_eq!(hashes(&kd.user_data_dir), other_before);
        let edited = hashes(&ta.user_data_dir);
        materialize(
            root,
            &bundled,
            "keytao",
            fixture(root, "keytao"),
            None,
            None,
        )
        .unwrap();
        assert_eq!(hashes(&ta.user_data_dir), edited);
    }

    #[test]
    fn retries_with_new_inputs_replace_interrupted_generated_files() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundle = root.join("rime-data");
        let package = fixture(root, "keytao");
        let run = root.join("runtime/keytao");
        let interrupted = "require('previous attempt')\n";
        put(&run, "rime.lua", interrupted);
        let pending = Pending {
            previous: Manifest::default(),
            next: Manifest {
                package: "keytao".into(),
                generated: BTreeMap::from([(
                    "rime.lua".into(),
                    sha256_reader(interrupted.as_bytes()).unwrap(),
                )]),
                ..Default::default()
            },
        };
        fs::write(run.join(PENDING), serde_json::to_vec(&pending).unwrap()).unwrap();
        materialize(root, &bundle, "keytao", package, None, None).unwrap();
        assert_eq!(
            fs::read_to_string(run.join("rime.lua")).unwrap(),
            "require('keytao')\n"
        );
        assert!(!run.join(PENDING).exists());
    }

    #[test]
    fn legacy_default_recovers_user_values_without_the_flat_packages_patches() {
        let applied = serde_yaml::from_str(
            "patch: {schema_list: [{schema: a}], menu/page_size: 6, recognizer/patterns: from_a}\n",
        )
        .unwrap();
        let recovered = restore_user_default(
            b"patch: {schema_list: [{schema: a}], menu/page_size: 9, recognizer/patterns: from_a}\n",
            &applied,
            Some(b"patch: {menu/page_size: 7, ascii_composer: from_user}\n"),
        ).unwrap();
        let default = default_custom(
            Some(b"patch: {recognizer/patterns: from_b}\n"),
            Some(&recovered),
            &["b".into()],
        )
        .unwrap();
        let content = utf8(&default).unwrap();
        assert_eq!(keytao_core::parse_schema_list(content), ["b"]);
        assert!(content.contains("menu/page_size: 9"));
        assert!(content.contains("ascii_composer: from_user"));
        assert!(content.contains("recognizer/patterns: from_b"));
        assert!(!content.contains("from_a"));
    }

    #[test]
    fn edited_user_dictionary_and_other_runtime_files_survive_redeploy() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("rime-data");
        put(&bundled, "default.yaml", "schema_list: []\npunctuator: {}\n");
        put(&bundled, "symbols.yaml", "bundled symbols\n");
        put(&bundled, "key_bindings.yaml", "bundled bindings\n");
        put(&bundled, "punctuation.yaml", "bundled punctuation\n");
        put(
            root,
            crate::account::USER_DICTIONARY,
            "---\nname: keytao.user\nversion: \"1\"\n...\n原词\tab\n",
        );
        put(root, crate::account::USER_WORD_REMOVALS, "旧删词\tcd\n");

        let mut sources = fixture(root, "keytao");
        sources.remove("symbols.yaml");
        sources.insert(
            "keytao.schema.yaml".into(),
            b"schema: {schema_id: keytao, name: KeyTao}\ntranslator: {dictionary: keytao.extended}\n"
                .to_vec(),
        );
        sources.insert(
            "keytao.extended.dict.yaml".into(),
            b"---\nname: keytao.extended\nimport_tables:\n  - keytao.phrase\n...\n".to_vec(),
        );

        materialize(root, &bundled, "keytao", sources.clone(), None, None).unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, "keytao").unwrap();
        assert_eq!(
            fs::read_to_string(runtime.join(crate::account::USER_DICTIONARY)).unwrap(),
            "---\nname: keytao.user\nversion: \"1\"\n...\n原词\tab\n"
        );
        assert!(
            fs::read_to_string(runtime.join("keytao.extended.dict.yaml"))
                .unwrap()
                .contains("- keytao.user")
        );

        // Untouched runtime copy still follows control_root updates (e.g. dictionary manager / cloud sync).
        put(
            root,
            crate::account::USER_DICTIONARY,
            "---\nname: keytao.user\nversion: \"1\"\n...\n同步词\tef\n",
        );
        materialize(root, &bundled, "keytao", sources.clone(), None, None).unwrap();
        assert_eq!(
            fs::read_to_string(runtime.join(crate::account::USER_DICTIONARY)).unwrap(),
            "---\nname: keytao.user\nversion: \"1\"\n...\n同步词\tef\n"
        );

        // User edits keytao.user.dict.yaml, keytao.user.remove.txt, bundled YAMLs, schema, dict, lua and custom files.
        let edited_user_dict = "---\nname: keytao.user\nversion: \"1\"\n...\n手改词\tgh\n";
        let edited_removals = "手改删词\tij\n";
        let edited_symbols = "user edited symbols\n";
        let edited_bindings = "user edited bindings\n";
        let edited_schema =
            "schema: {schema_id: keytao, name: KeyTao Custom}\ntranslator: {dictionary: keytao.extended}\n";
        let edited_extended =
            "---\nname: keytao.extended\nimport_tables:\n  - keytao.user\n  - keytao.phrase\n  - extra_user\n...\n";
        let edited_rime_lua = "require('keytao')\n-- user lua\n";
        let edited_filter_lua = "-- custom remove filter\n";
        put(&runtime, crate::account::USER_DICTIONARY, edited_user_dict);
        put(&runtime, crate::account::USER_WORD_REMOVALS, edited_removals);
        put(&runtime, "symbols.yaml", edited_symbols);
        put(&runtime, "key_bindings.yaml", edited_bindings);
        put(&runtime, "keytao.schema.yaml", edited_schema);
        put(&runtime, "keytao.extended.dict.yaml", edited_extended);
        put(&runtime, "rime.lua", edited_rime_lua);
        put(&runtime, crate::remove_filter::SCRIPT_PATH, edited_filter_lua);
        put(&runtime, "extra_user.dict.yaml", "---\nname: extra_user\n...\n扩展\tkl\n");
        put(&runtime, "keytao.custom.yaml", "");
        put(&runtime, "default.custom.yaml", "");

        // Staged deploy preparation and direct materialization both succeed and keep all user edits.
        let stage = prepare_runtime(
            root,
            &bundled,
            "keytao",
            runtime_files(sources.clone()),
            None,
            None,
            None,
            true,
            false,
            false,
        )
        .unwrap();
        drop(stage);

        for _ in 0..2 {
            materialize(root, &bundled, "keytao", sources.clone(), None, None).unwrap();
            assert_eq!(
                fs::read_to_string(runtime.join(crate::account::USER_DICTIONARY)).unwrap(),
                edited_user_dict
            );
            assert_eq!(
                fs::read_to_string(runtime.join(crate::account::USER_WORD_REMOVALS)).unwrap(),
                edited_removals
            );
            assert_eq!(
                fs::read_to_string(runtime.join("symbols.yaml")).unwrap(),
                edited_symbols
            );
            assert_eq!(
                fs::read_to_string(runtime.join("key_bindings.yaml")).unwrap(),
                edited_bindings
            );
            assert_eq!(
                fs::read_to_string(runtime.join("keytao.schema.yaml")).unwrap(),
                edited_schema
            );
            assert_eq!(
                fs::read_to_string(runtime.join("keytao.extended.dict.yaml")).unwrap(),
                edited_extended
            );
            assert_eq!(
                fs::read_to_string(runtime.join("rime.lua")).unwrap(),
                edited_rime_lua
            );
            assert_eq!(
                fs::read_to_string(runtime.join(crate::remove_filter::SCRIPT_PATH)).unwrap(),
                edited_filter_lua
            );
            assert_eq!(
                fs::read_to_string(runtime.join("extra_user.dict.yaml")).unwrap(),
                "---\nname: extra_user\n...\n扩展\tkl\n"
            );
            assert!(
                keytao_core::parse_schema_list(
                    &fs::read_to_string(runtime.join("default.custom.yaml")).unwrap()
                ) == ["keytao"]
            );
        }

        // Deleting the runtime override falls back to control_root cleanly.
        fs::remove_file(runtime.join(crate::account::USER_DICTIONARY)).unwrap();
        materialize(root, &bundled, "keytao", sources, None, None).unwrap();
        assert_eq!(
            fs::read_to_string(runtime.join(crate::account::USER_DICTIONARY)).unwrap(),
            "---\nname: keytao.user\nversion: \"1\"\n...\n同步词\tef\n"
        );
    }

    #[test]
    fn runtime_created_user_dictionary_without_control_root_patches_extended_import() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("rime-data");
        let mut sources = fixture(root, "keytao");
        sources.insert(
            "keytao.schema.yaml".into(),
            b"schema: {schema_id: keytao, name: KeyTao}\ntranslator: {dictionary: keytao.extended}\n"
                .to_vec(),
        );
        sources.insert(
            "keytao.extended.dict.yaml".into(),
            b"---\nname: keytao.extended\nimport_tables:\n  - keytao.phrase\n...\n".to_vec(),
        );

        materialize(root, &bundled, "keytao", sources.clone(), None, None).unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, "keytao").unwrap();
        assert!(!runtime.join(crate::account::USER_DICTIONARY).exists());

        let created = "---\nname: keytao.user\nversion: \"1\"\n...\n新建词\tmn\n";
        put(&runtime, crate::account::USER_DICTIONARY, created);
        materialize(root, &bundled, "keytao", sources, None, None).unwrap();

        assert_eq!(
            fs::read_to_string(runtime.join(crate::account::USER_DICTIONARY)).unwrap(),
            created
        );
        assert!(
            fs::read_to_string(runtime.join("keytao.extended.dict.yaml"))
                .unwrap()
                .contains("- keytao.user")
        );
    }

    #[test]
    fn local_scheme_preserves_edited_yaml_and_user_added_files() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("rime-data");
        let key = "local-editable";
        let sources = fixture(root, key);

        materialize(root, &bundled, key, sources.clone(), None, None).unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, key).unwrap();

        let edited_schema = format!("schema: {{schema_id: {key}, name: Local Edited}}\n");
        let added_dict = "---\nname: my_custom\n...\n自定\tab\n";
        let added_custom = "patch:\n  menu/page_size: 9\n";
        put(&runtime, &format!("{key}.schema.yaml"), &edited_schema);
        put(&runtime, "my_custom.dict.yaml", added_dict);
        put(&runtime, &format!("{key}.custom.yaml"), added_custom);

        materialize(root, &bundled, key, sources, None, None).unwrap();
        assert_eq!(
            fs::read_to_string(runtime.join(format!("{key}.schema.yaml"))).unwrap(),
            edited_schema
        );
        assert_eq!(
            fs::read_to_string(runtime.join("my_custom.dict.yaml")).unwrap(),
            added_dict
        );
        assert!(
            fs::read_to_string(runtime.join(format!("{key}.custom.yaml")))
                .unwrap()
                .contains("menu/page_size: 9")
        );
    }

    #[cfg(unix)]
    #[test]
    fn symlinked_runtime_is_rejected_without_writing_through() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let target = root.join("target");
        fs::create_dir_all(&target).unwrap();
        fs::create_dir(root.join("runtime")).unwrap();
        std::os::unix::fs::symlink(&target, root.join("runtime/keytao")).unwrap();
        let package = fixture(root, "keytao");
        assert!(
            materialize(
                root,
                &root.join("rime-data"),
                "keytao",
                package,
                None,
                None,
            )
            .is_err()
        );
        assert_eq!(fs::read_dir(target).unwrap().count(), 0);
    }

    #[test]
    #[cfg(not(target_os = "ios"))]
    fn materialization_links_shared_grammar_model_and_registers_taiji_filter() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("rime-data");
        // Model stored under models/ must not be auto-linked unless explicitly enabled for the package.
        let shared_gram = root.join("models").join("wanxiang-lts-zh-hans.gram");
        fs::create_dir_all(shared_gram.parent().unwrap()).unwrap();
        fs::write(
            &shared_gram,
            crate::grammar_models::valid_test_gram_bytes(b"wanxiang-gram-fixture"),
        )
        .unwrap();

        let mut sources = fixture(root, "rime_ice");
        sources.insert(
            "rime_ice.schema.yaml".into(),
            b"schema: {schema_id: rime_ice, name: Rime Ice}\n".to_vec(),
        );
        sources.insert(
            "rime_ice.custom.yaml".into(),
            b"patch:\n  grammar/language: wanxiang-lts-zh-hans\n".to_vec(),
        );

        materialize(root, &bundled, "rime_ice", sources.clone(), None, None).unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, "rime_ice").unwrap();
        let linked_gram = runtime.join("wanxiang-lts-zh-hans.gram");
        assert!(!linked_gram.exists());

        assert!(update_package_grammar_model(root, "rime_ice", Some(crate::grammar_models::WANXIANG_HANS_ID)).unwrap());
        materialize(root, &bundled, "rime_ice", sources, None, None).unwrap();

        // Model stays once in models/ and is addressed via relative path; no runtime copy is created.
        assert!(!linked_gram.exists());
        assert!(shared_gram.is_file());

        let script = runtime.join(crate::grammar_hint::SCRIPT_PATH);
        assert!(script.is_file());
        assert_eq!(
            fs::read_to_string(&script).unwrap(),
            crate::grammar_hint::SCRIPT
        );
        let custom = fs::read_to_string(runtime.join("rime_ice.custom.yaml")).unwrap();
        assert!(custom.contains("grammar/language: ../../models/wanxiang-lts-zh-hans"));
        assert!(custom.contains("lua_filter@*keytao_grammar_hint"));
        assert_eq!(
            crate::managed_custom::strip(&custom).unwrap(),
            "patch:\n  grammar/language: wanxiang-lts-zh-hans\n"
        );
    }

    #[test]
    #[cfg(not(target_os = "ios"))]
    fn addon_model_overrides_shipped_config_and_restores_user_grammar() {
        if crate::run_librime_test_in_child(
            "runtime_materialize::tests::addon_model_overrides_shipped_config_and_restores_user_grammar",
        ) {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("rime-data");
        smoke_fixture::write(&bundled).unwrap();
        let key = "rime_frost";
        let schema = fs::read_to_string(bundled.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID)))
            .unwrap()
            .replacen(smoke_fixture::SCHEMA_ID, key, 1);
        let mut sources = Files::new();
        sources.insert(format!("{key}.schema.yaml"), schema.into_bytes());
        sources.insert(format!("{key}.custom.yaml"), b"patch:\n  grammar/language: shipped-model\n".to_vec());
        sources.insert("shipped-model.gram".into(), b"shipped".to_vec());
        let model = crate::grammar_models::OCTAGRAM_HANS_ID;
        let model_path = root.join(format!("models/{model}.gram"));
        fs::create_dir_all(model_path.parent().unwrap()).unwrap();
        fs::write(
            &model_path,
            crate::grammar_models::valid_test_gram_bytes(b"shared fixture"),
        )
        .unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, key).unwrap();
        let apply = |selected, expected| {
            update_package_grammar_model(root, key, selected).unwrap();
            materialize(root, &bundled, key, sources.clone(), None, None).unwrap();
            keytao_core::deploy(runtime.display().to_string(), bundled.display().to_string()).unwrap();
            let built: Value = serde_yaml::from_slice(
                &fs::read(runtime.join(format!("build/{key}.schema.yaml"))).unwrap(),
            ).unwrap();
            assert_eq!(built["grammar"]["language"].as_str(), Some(expected));
            let hints = built["engine"]["filters"].as_sequence().is_some_and(|filters| {
                filters.iter().any(|item| item.as_str() == Some("lua_filter@*keytao_grammar_hint"))
            });
            assert_eq!(hints, !expected.is_empty());
        };
        let expected_managed = crate::grammar_models::managed_grammar_language(key, model);
        apply(None, "");
        apply(Some(model), &expected_managed);
        let custom = runtime.join(format!("{key}.custom.yaml"));
        let unrelated_edit = "patch:\n  grammar/language: shipped-model\n  menu/page_size: 7\n";
        fs::write(&custom, unrelated_edit).unwrap();
        apply(None, "");
        assert_eq!(
            crate::managed_custom::strip(&fs::read_to_string(&custom).unwrap()).unwrap(),
            unrelated_edit,
        );
        let personal = "patch:\n  grammar/language: personal-model\n";
        fs::write(&custom, personal).unwrap();
        apply(Some(model), &expected_managed);
        apply(None, "personal-model");
        assert_eq!(crate::managed_custom::strip(&fs::read_to_string(custom).unwrap()).unwrap(), personal);
    }

    #[test]
    #[cfg(not(target_os = "ios"))]
    fn package_wanxiang_grammar_toggle_injects_and_strips_cleanly() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("rime-data");
        let shared_gram = root.join("models").join("wanxiang-lts-zh-hans.gram");
        fs::create_dir_all(shared_gram.parent().unwrap()).unwrap();
        fs::write(
            &shared_gram,
            crate::grammar_models::valid_test_gram_bytes(b"shared-wanxiang-gram"),
        )
        .unwrap();

        let mut sources = fixture(root, "local-demo");
        sources.insert(
            "local-demo.schema.yaml".into(),
            b"schema: {schema_id: local-demo, name: Local Demo}\n".to_vec(),
        );
        sources.insert(
            "local-demo.custom.yaml".into(),
            b"patch:\n  menu/page_size: 7\n".to_vec(),
        );

        assert!(update_package_grammar_model(root, "local-demo", Some(crate::grammar_models::WANXIANG_HANS_ID)).unwrap());
        assert!(wanxiang_grammar_enabled(root, "local-demo").unwrap());
        materialize(root, &bundled, "local-demo", sources.clone(), None, None).unwrap();

        let runtime = RuntimeDirs::isolated_user_data_dir(root, "local-demo").unwrap();
        let expected_lang = crate::grammar_models::managed_grammar_language("local-demo", crate::grammar_models::WANXIANG_HANS_ID);
        assert!(!runtime.join("wanxiang-lts-zh-hans.gram").exists());
        assert!(runtime.join(crate::grammar_hint::SCRIPT_PATH).is_file());
        let custom = fs::read_to_string(runtime.join("local-demo.custom.yaml")).unwrap();
        assert!(custom.contains(&format!("grammar/language: {expected_lang}")));
        assert!(custom.contains("lua_filter@*keytao_grammar_hint"));
        assert_eq!(
            crate::managed_custom::strip(&custom).unwrap(),
            "patch:\n  menu/page_size: 7\n"
        );

        // Disabling removes both managed grammar patch and managed taiji script while preserving user custom yaml.
        assert!(update_package_grammar_model(root, "local-demo", None).unwrap());
        materialize(root, &bundled, "local-demo", sources, None, None).unwrap();
        let custom_after = fs::read_to_string(runtime.join("local-demo.custom.yaml")).unwrap();
        assert_eq!(custom_after, "patch:\n  menu/page_size: 7\n");
        assert!(!runtime.join("wanxiang-lts-zh-hans.gram").exists());
        assert!(!runtime.join(crate::grammar_hint::SCRIPT_PATH).exists());
    }

    #[test]
    fn materializes_referenced_bundled_librime_dictionary_and_retains_essay() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("rime-data");
        let mut sources = fixture(root, "keytao");
        put(&bundled, "essay.txt", "词频\t100\n");
        put(
            &bundled,
            "luna_pinyin.dict.yaml",
            "---\nname: luna_pinyin\nversion: \"1\"\nuse_preset_vocabulary: true\n...\n明月\tming yue\n",
        );
        put(
            &bundled,
            "stroke.dict.yaml",
            "---\nname: stroke\nversion: \"1\"\n...\n一\th\n",
        );
        put(
            &bundled,
            "luna_pinyin.schema.yaml",
            "schema: {schema_id: luna_pinyin, name: Luna}\ntranslator: {dictionary: luna_pinyin}\n",
        );

        sources.insert(
            "keytao-yjl.schema.yaml".into(),
            b"schema:\n  schema_id: keytao-yjl\n  name: KeyTao YJL\n  dependencies:\n    - keytao-luna\nluna:\n  __include: keytao-luna.schema:/translator\n"
                .to_vec(),
        );
        sources.insert(
            "keytao-luna.schema.yaml".into(),
            b"schema:\n  schema_id: keytao-luna\n  name: KeyTao Luna\ntranslator:\n  dictionary: luna_pinyin\n  prism: keytao-luna\n"
                .to_vec(),
        );

        materialize(root, &bundled, "keytao", sources.clone(), None, None).unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, "keytao").unwrap();
        assert!(runtime.join("luna_pinyin.dict.yaml").is_file());
        assert!(runtime.join("essay.txt").is_file());
        assert!(!runtime.join("stroke.dict.yaml").exists());
        assert!(!runtime.join("luna_pinyin.schema.yaml").exists());

        // Removing the dependency cleans up the bundled dictionary and essay on re-materialization.
        sources.remove("keytao-yjl.schema.yaml");
        sources.remove("keytao-luna.schema.yaml");
        materialize(root, &bundled, "keytao", sources, None, None).unwrap();
        assert!(!runtime.join("luna_pinyin.dict.yaml").exists());
        assert!(!runtime.join("essay.txt").exists());
    }

    #[test]
    fn materializes_transitive_bundled_dependencies_and_respects_package_and_user_precedence() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("rime-data");
        put(&bundled, "default.yaml", "punctuator: {}\n");
        put(
            &bundled,
            "luna_pinyin_simp.schema.yaml",
            "__include: luna_pinyin.schema:/\nschema: {schema_id: luna_pinyin_simp, name: Luna Simp}\n",
        );
        put(
            &bundled,
            "luna_pinyin.schema.yaml",
            "schema:\n  schema_id: luna_pinyin\n  name: Luna\n  dependencies:\n    - stroke\nspeller:\n  algebra:\n    __patch:\n      - pinyin:/abbreviation\ntranslator:\n  dictionary: luna_pinyin\n",
        );
        put(
            &bundled,
            "stroke.schema.yaml",
            "schema:\n  schema_id: stroke\n  name: Stroke\n  dependencies:\n    - luna_pinyin\ntranslator:\n  dictionary: stroke\n",
        );
        put(&bundled, "pinyin.yaml", "abbreviation: []\n");
        put(
            &bundled,
            "luna_pinyin.dict.yaml",
            "---\nname: luna_pinyin\n...\n明\tming\n",
        );
        put(
            &bundled,
            "stroke.dict.yaml",
            "---\nname: stroke\n...\n一\th\n",
        );
        put(root, "secret.dict.yaml", "---\nname: secret\n...\n");

        let mut sources = Files::new();
        sources.insert(
            "demo.schema.yaml".into(),
            b"schema:\n  schema_id: demo\n  name: Demo\n  dependencies:\n    - luna_pinyin_simp\n    - ../secret\ntranslator:\n  dictionary: ../secret\n"
                .to_vec(),
        );
        // Package ships its own luna_pinyin.dict.yaml; bundled must not override it.
        sources.insert(
            "luna_pinyin.dict.yaml".into(),
            "---\nname: luna_pinyin\n...\n包自带\tbao\n".as_bytes().to_vec(),
        );

        materialize(root, &bundled, "demo", sources.clone(), None, None).unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, "demo").unwrap();
        assert!(runtime.join("luna_pinyin_simp.schema.yaml").is_file());
        assert!(runtime.join("luna_pinyin.schema.yaml").is_file());
        assert!(runtime.join("stroke.schema.yaml").is_file());
        assert!(runtime.join("pinyin.yaml").is_file());
        assert!(runtime.join("stroke.dict.yaml").is_file());
        assert_eq!(
            fs::read_to_string(runtime.join("luna_pinyin.dict.yaml")).unwrap(),
            "---\nname: luna_pinyin\n...\n包自带\tbao\n"
        );
        assert!(!runtime.join("secret.dict.yaml").exists());

        // User custom.yaml referencing another bundled preset pulls it in without error.
        put(&bundled, "extra_preset.yaml", "key_binder: {}\n");
        put(
            &runtime,
            "demo.custom.yaml",
            "patch:\n  key_binder/import_preset: extra_preset\n",
        );
        materialize(root, &bundled, "demo", sources, None, None).unwrap();
        assert!(runtime.join("extra_preset.yaml").is_file());
    }

    #[test]
    #[cfg(not(target_os = "ios"))]
    fn isolated_deploy_compiles_schema_with_bundled_builtin_dictionary_dependency() {
        if crate::run_librime_test_in_child(
            "runtime_materialize::tests::isolated_deploy_compiles_schema_with_bundled_builtin_dictionary_dependency",
        ) {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("rime-data");
        smoke_fixture::write(&bundled).unwrap();
        put(
            &bundled,
            "luna_pinyin.dict.yaml",
            "---\nname: luna_pinyin\nversion: \"1\"\nsort: by_weight\n...\n明\tming\n月\tyue\n",
        );
        let package_shared = root.join("packages").join("keytao").join("files");
        fs::create_dir_all(&package_shared).unwrap();

        let mut sources = Files::new();
        let main_schema = r#"schema:
  schema_id: keytao-yjl
  name: KeyTao YJL
  dependencies:
    - keytao-luna
engine:
  processors:
    - speller
    - selector
    - navigator
    - express_editor
  segmentors:
    - abc_segmentor
    - fallback_segmentor
  translators:
    - script_translator
    - script_translator@luna
speller:
  alphabet: zyxwvutsrqponmlkjihgfedcba
translator:
  dictionary: keytao-yjl
luna:
  __include: keytao-luna.schema:/translator
"#;
        let dep_schema = r#"schema:
  schema_id: keytao-luna
  name: KeyTao Luna
translator:
  dictionary: luna_pinyin
  prism: keytao-luna
speller:
  alphabet: zyxwvutsrqponmlkjihgfedcba
"#;
        let main_dict = "---\nname: keytao-yjl\nversion: \"1\"\n...\n键\tjm\n";
        sources.insert("keytao-yjl.schema.yaml".into(), main_schema.as_bytes().to_vec());
        sources.insert("keytao-luna.schema.yaml".into(), dep_schema.as_bytes().to_vec());
        sources.insert("keytao-yjl.dict.yaml".into(), main_dict.as_bytes().to_vec());
        for (name, bytes) in &sources {
            fs::write(package_shared.join(name), bytes).unwrap();
        }

        materialize(root, &bundled, "keytao", sources, None, None).unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, "keytao").unwrap();
        assert!(runtime.join("luna_pinyin.dict.yaml").is_file());

        // Deploy with package_shared (not bundled!) as shared_data_dir, matching isolated runtime deploys.
        keytao_core::deploy(
            runtime.display().to_string(),
            package_shared.display().to_string(),
        )
        .unwrap();
        assert!(runtime.join("build/keytao-yjl.schema.yaml").is_file());
        assert!(runtime.join("build/keytao-luna.prism.bin").is_file());
        assert!(runtime.join("build/luna_pinyin.table.bin").is_file());
    }

    #[test]
    fn android_heals_detached_account_files_with_words_on_both_sides_and_is_idempotent() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("bundled");
        fs::create_dir_all(&bundled).unwrap();

        let sources = || {
            let mut m = Files::new();
            m.insert(
                "keytao.schema.yaml".into(),
                b"schema:\n  schema_id: keytao\ntranslator:\n  dictionary: keytao.extended\n"
                    .to_vec(),
            );
            m.insert(
                "keytao.extended.dict.yaml".into(),
                b"---\nname: keytao.extended\nimport_tables:\n  - keytao.user\n...\n".to_vec(),
            );
            m
        };
        let initial_root_dict = "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n根词\tgc\n共有词\tgyc\t50\n";
        let initial_root_rem = "根删\tgs\n";
        fs::write(root.join(crate::account::USER_DICTIONARY), initial_root_dict).unwrap();
        fs::write(root.join(crate::account::USER_WORD_REMOVALS), initial_root_rem).unwrap();

        // 1. Initial materialize, then simulate a broken v3.0.4 Android device whose runtime files
        // diverged and became runtime_overrides / user_owned.
        materialize_with_account_policy(root, &bundled, "keytao", sources(), None, None, false)
            .unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, "keytao").unwrap();
        let detached_rt_dict = "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n共有词\tgyc\t99\n仅运行词\tjyc\t10\n";
        let detached_rt_rem = "根删\tgs\n仅运行删\tjys\n";
        fs::write(runtime.join(crate::account::USER_DICTIONARY), detached_rt_dict).unwrap();
        fs::write(runtime.join(crate::account::USER_WORD_REMOVALS), detached_rt_rem).unwrap();
        // Desktop policy marks both files as runtime_overrides (the exact v3.0.4 stuck state).
        materialize_with_account_policy(root, &bundled, "keytao", sources(), None, None, false)
            .unwrap();
        let stuck = current_manifest(&runtime, "keytao").unwrap();
        assert!(stuck.manually_edited(crate::account::USER_DICTIONARY));
        assert!(stuck.manually_edited(crate::account::USER_WORD_REMOVALS));

        // Meanwhile App adds a new word to control root.
        let updated_root_dict = format!("{initial_root_dict}新App词\txac\n");
        fs::write(root.join(crate::account::USER_DICTIONARY), &updated_root_dict).unwrap();

        // 2. First Android materialize heals both files: merges runtime-only lines into root
        // (without changing existing root lines), backs up old runtime files, copies root to runtime.
        materialize_with_account_policy(root, &bundled, "keytao", sources(), None, None, true)
            .unwrap();

        let healed_root_dict =
            fs::read_to_string(root.join(crate::account::USER_DICTIONARY)).unwrap();
        assert!(healed_root_dict.contains("根词\tgc"));
        assert!(
            healed_root_dict.contains("共有词\tgyc\t50"),
            "existing root line must not change:\n{healed_root_dict}"
        );
        assert!(!healed_root_dict.contains("共有词\tgyc\t99"));
        assert!(healed_root_dict.contains("新App词\txac"));
        assert!(healed_root_dict.contains("仅运行词\tjyc\t10"));

        let healed_root_rem =
            fs::read_to_string(root.join(crate::account::USER_WORD_REMOVALS)).unwrap();
        assert!(healed_root_rem.contains("根删\tgs"));
        assert!(healed_root_rem.contains("仅运行删\tjys"));

        assert_eq!(
            fs::read_to_string(runtime.join(crate::account::USER_DICTIONARY)).unwrap(),
            healed_root_dict
        );
        assert_eq!(
            fs::read_to_string(runtime.join(crate::account::USER_WORD_REMOVALS)).unwrap(),
            healed_root_rem
        );

        let migrations_dir = root.join("migrations");
        let backups: Vec<_> = fs::read_dir(&migrations_dir)
            .unwrap()
            .filter_map(Result::ok)
            .collect();
        assert_eq!(backups.len(), 1, "expected exactly one backup directory");
        assert_eq!(
            fs::read_to_string(backups[0].path().join(crate::account::USER_DICTIONARY)).unwrap(),
            detached_rt_dict
        );
        assert_eq!(
            fs::read_to_string(backups[0].path().join(crate::account::USER_WORD_REMOVALS)).unwrap(),
            detached_rt_rem
        );

        let manifest_after_first = fs::read(runtime.join(MANIFEST)).unwrap();
        let healed_manifest = current_manifest(&runtime, "keytao").unwrap();
        assert!(!healed_manifest.manually_edited(crate::account::USER_DICTIONARY));
        assert!(!healed_manifest.manually_edited(crate::account::USER_WORD_REMOVALS));
        assert!(!healed_manifest.user_owned.contains_key(crate::account::USER_DICTIONARY));
        assert!(!healed_manifest.user_owned.contains_key(crate::account::USER_WORD_REMOVALS));

        // 3. Second Android materialize changes nothing and creates no new backup.
        materialize_with_account_policy(root, &bundled, "keytao", sources(), None, None, true)
            .unwrap();
        assert_eq!(fs::read_dir(&migrations_dir).unwrap().count(), 1);
        assert_eq!(
            fs::read_to_string(root.join(crate::account::USER_DICTIONARY)).unwrap(),
            healed_root_dict
        );
        assert_eq!(
            fs::read_to_string(runtime.join(crate::account::USER_DICTIONARY)).unwrap(),
            healed_root_dict
        );
        assert_eq!(fs::read(runtime.join(MANIFEST)).unwrap(), manifest_after_first);

        // 4. rev_probe_2a: even corrupt runtime files on Android are backed up and replaced cleanly.
        fs::write(runtime.join(crate::account::USER_DICTIONARY), b"\xff\xfeinvalid").unwrap();
        fs::write(runtime.join(crate::account::USER_WORD_REMOVALS), b"\xff\xfeinvalid").unwrap();
        materialize_with_account_policy(root, &bundled, "keytao", sources(), None, None, true)
            .unwrap();
        assert_eq!(
            fs::read_to_string(runtime.join(crate::account::USER_DICTIONARY)).unwrap(),
            healed_root_dict
        );
        assert_eq!(
            fs::read_to_string(runtime.join(crate::account::USER_WORD_REMOVALS)).unwrap(),
            healed_root_rem
        );
    }

    #[test]
    fn android_adopted_flat_account_files_do_not_resurrect_deleted_word_before_first_deploy() {
        struct NoopSink;
        impl crate::EventSink for NoopSink {
            fn emit(&self, _: crate::CoreEvent) {}
        }

        let dir = tempfile::tempdir().unwrap();
        let data_dir = dir.path().join("data");
        let root = dir.path().join("root");
        let bundled = dir.path().join("bundled");
        fs::create_dir_all(&data_dir).unwrap();
        fs::create_dir_all(&root).unwrap();
        fs::create_dir_all(&bundled).unwrap();

        let core = crate::Core::new(
            crate::AppEnv {
                data_dir: data_dir.clone(),
                cache_dir: data_dir.join("cache"),
                resource_dir: bundled.clone(),
                app_version: env!("CARGO_PKG_VERSION").into(),
                platform: crate::Platform::Android,
            },
            std::sync::Arc::new(NoopSink),
        )
        .unwrap();

        // Pre-isolation flat root with keytao package files and two words in keytao.user.dict.yaml.
        let schema = b"schema:\n  schema_id: keytao\ntranslator:\n  dictionary: keytao.extended\n";
        let extended = b"---\nname: keytao.extended\nimport_tables:\n  - keytao.user\n...\n";
        fs::write(root.join("keytao.schema.yaml"), schema).unwrap();
        fs::write(root.join("keytao.extended.dict.yaml"), extended).unwrap();
        let initial_dict = "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n保留词\tblc\n已删词\tysc\n";
        fs::write(root.join(crate::account::USER_DICTIONARY), initial_dict).unwrap();

        // Store the cloud/installed keytao package so migration adopts keytao.user.dict.yaml into runtime/keytao/.
        let archive = crate::packages::archive_from_files(&[
            ("keytao.schema.yaml".into(), schema.to_vec()),
            ("keytao.extended.dict.yaml".into(), extended.to_vec()),
        ])
        .unwrap();
        crate::packages::store_cloud_archive(
            &core,
            "keytao",
            Some("v1"),
            "official",
            None,
            &archive,
            &root,
        )
        .unwrap();
        core.update_state(|state| {
            state.active_scheme = Some("keytao".into());
        })
        .unwrap();

        assert!(crate::package_migration::migrate_if_needed(&core, &root, &bundled).unwrap());
        let runtime = RuntimeDirs::isolated_user_data_dir(&root, "keytao").unwrap();
        assert!(runtime.join(crate::account::USER_DICTIONARY).is_file());
        assert!(!runtime.join(MANIFEST).exists());

        // Before the first deployment, user deletes 已删词 in the App from control root.
        let after_delete = "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n保留词\tblc\n";
        fs::write(root.join(crate::account::USER_DICTIONARY), after_delete).unwrap();

        // First Android deployment: control root wins (no merge), deleted word is in neither file.
        let mut sources = Files::new();
        sources.insert("keytao.schema.yaml".into(), schema.to_vec());
        sources.insert("keytao.extended.dict.yaml".into(), extended.to_vec());
        materialize_with_account_policy(&root, &bundled, "keytao", sources, None, None, true)
            .unwrap();

        let root_after = fs::read_to_string(root.join(crate::account::USER_DICTIONARY)).unwrap();
        let runtime_after =
            fs::read_to_string(runtime.join(crate::account::USER_DICTIONARY)).unwrap();
        assert!(root_after.contains("保留词\tblc"));
        assert!(
            !root_after.contains("已删词"),
            "deleted word must not return to control root:\n{root_after}"
        );
        assert!(runtime_after.contains("保留词\tblc"));
        assert!(
            !runtime_after.contains("已删词"),
            "deleted word must not remain in runtime:\n{runtime_after}"
        );
    }

    #[test]
    fn fast_check_ends_nothing_changed_for_every_input_alone() {
        use keytao_core::isolated_deploy::{
            PackageDeployTarget, all_targets_up_to_date, deploy_packages, input_check_counters,
            reset_input_check_counters, set_force_no_ctime_for_test,
            set_librime_version_override_for_test,
        };

        struct Env {
            _dir: tempfile::TempDir,
            root: PathBuf,
            bundled: PathBuf,
            runtime: PathBuf,
            targets: Vec<PackageDeployTarget>,
            key: &'static str,
            sources: Files,
            selection: Option<Vec<String>>,
            app_version: String,
            account_follow: bool,
            baseline_digest: [u8; 32],
        }

        #[derive(Clone, Copy)]
        struct Case {
            name: &'static str,
            account_follow: bool,
            expect_materialize_unchanged: bool,
            check_deploy_receipt: bool,
            expect_deploy_unchanged: bool,
            mutate: fn(&mut Env),
        }

        let cases: &[Case] = &[
            Case {
                name: "package_source",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: false,
                expect_deploy_unchanged: true,
                mutate: |e| {
                    e.sources.insert(
                        "demo.dict.yaml".into(),
                        "---\nname: demo\nversion: '2'\nsort: by_weight\nuse_preset_vocabulary: false\n...\n甲乙\tcs\t100\n丁\tw\t1\n戊\tx\t1\n己\ty\t1\n"
                            .as_bytes()
                            .to_vec(),
                    );
                },
            },
            Case {
                name: "own_custom_file",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: true,
                expect_deploy_unchanged: false,
                mutate: |e| {
                    fs::write(e.runtime.join("demo.custom.yaml"), "patch:\n  menu/page_size: 8\n")
                        .unwrap();
                },
            },
            Case {
                name: "default_custom_yaml",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: true,
                expect_deploy_unchanged: false,
                mutate: |e| {
                    fs::write(
                        e.runtime.join("default.custom.yaml"),
                        "patch:\n  menu/page_size: 9\n  schema_list:\n    - schema: demo\n",
                    )
                    .unwrap();
                },
            },
            Case {
                name: "user_yaml_ignored",
                account_follow: false,
                expect_materialize_unchanged: true,
                check_deploy_receipt: true,
                expect_deploy_unchanged: true,
                mutate: |e| {
                    fs::write(
                        e.runtime.join("user.yaml"),
                        "var:\n  previously_selected_schema: other\n",
                    )
                    .unwrap();
                },
            },
            Case {
                name: "installation_yaml_ignored",
                account_follow: false,
                expect_materialize_unchanged: true,
                check_deploy_receipt: true,
                expect_deploy_unchanged: true,
                mutate: |e| {
                    fs::write(e.runtime.join("installation.yaml"), "installation_id: test-2\n")
                        .unwrap();
                },
            },
            Case {
                name: "runtime_settings",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: false,
                expect_deploy_unchanged: true,
                mutate: |e| {
                    fs::write(
                        e.root.join(RuntimeDirs::SETTINGS_FILE),
                        r#"{"schema_models":{"builtin/keytao":{"demo":"wanxiang-lts-zh-hans"}}}"#,
                    )
                    .unwrap();
                },
            },
            Case {
                name: "ime_settings",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: false,
                expect_deploy_unchanged: true,
                mutate: |e| {
                    fs::write(
                        e.root.join(keytao_core::english_mode::SETTINGS_FILE),
                        r#"{"candidatePageSize":7,"engine":"rime"}"#,
                    )
                    .unwrap();
                },
            },
            Case {
                name: "models_dir_file",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: false,
                expect_deploy_unchanged: true,
                mutate: |e| {
                    fs::write(e.root.join("models/test.gram"), "gram-v2-updated").unwrap();
                },
            },
            Case {
                name: "models_dir_hidden_marker",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: false,
                expect_deploy_unchanged: true,
                mutate: |e| {
                    fs::write(e.root.join("models/.pending-delete"), "1").unwrap();
                },
            },
            Case {
                name: "legacy_root_model",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: false,
                expect_deploy_unchanged: true,
                mutate: |e| {
                    fs::write(e.root.join("legacy.gram"), "gram-data").unwrap();
                },
            },
            Case {
                name: "bundled_file",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: true,
                expect_deploy_unchanged: false,
                mutate: |e| {
                    fs::write(e.bundled.join("essay.txt"), "词\t99\n新词\t50\n").unwrap();
                },
            },
            Case {
                name: "bundled_version",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: true,
                expect_deploy_unchanged: false,
                mutate: |e| {
                    fs::write(e.root.join("rime-data/.bundled-version"), "bundle-v2\n").unwrap();
                },
            },
            Case {
                name: "app_version",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: false,
                expect_deploy_unchanged: true,
                mutate: |e| {
                    e.app_version = "4.0.1".into();
                },
            },
            Case {
                name: "librime_version",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: true,
                expect_deploy_unchanged: false,
                mutate: |_| {
                    set_librime_version_override_for_test(Some("9.99.0".into()));
                },
            },
            Case {
                name: "engine_in_use",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: false,
                expect_deploy_unchanged: true,
                mutate: |e| {
                    fs::write(e.root.join(keytao_core::engine_choice::ENABLED_FILE), "0\n")
                        .unwrap();
                },
            },
            Case {
                name: "scheme_selection",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: false,
                expect_deploy_unchanged: true,
                mutate: |e| {
                    e.selection = Some(vec!["demo".into(), "other".into()]);
                },
            },
            Case {
                name: "account_user_dict_android_ios",
                account_follow: true,
                expect_materialize_unchanged: false,
                check_deploy_receipt: false,
                expect_deploy_unchanged: true,
                mutate: |e| {
                    fs::write(
                        e.root.join(crate::account::USER_DICTIONARY),
                        "---\nname: keytao.user\nversion: '1'\nsort: original\n...\n旧词\tjc\n新词\txc\n",
                    )
                    .unwrap();
                },
            },
            Case {
                name: "runtime_user_dict",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: true,
                expect_deploy_unchanged: false,
                mutate: |e| {
                    fs::write(
                        e.runtime.join(crate::account::USER_DICTIONARY),
                        "---\nname: keytao.user\nversion: '1'\nsort: original\n...\n旧词\tjc\n新词\txc\n",
                    )
                    .unwrap();
                },
            },
            Case {
                name: "account_removals_android_ios",
                account_follow: true,
                expect_materialize_unchanged: false,
                check_deploy_receipt: false,
                expect_deploy_unchanged: true,
                mutate: |e| {
                    fs::write(
                        e.root.join(crate::account::USER_WORD_REMOVALS),
                        "删词\tsc\n再删\tzs\n",
                    )
                    .unwrap();
                },
            },
            Case {
                name: "rename_replace_same_size_and_mtime",
                account_follow: false,
                expect_materialize_unchanged: false,
                check_deploy_receipt: true,
                expect_deploy_unchanged: false,
                mutate: |e| {
                    let target = e.runtime.join("demo.dict.yaml");
                    let old_bytes = fs::read(&target).unwrap();
                    let old_mtime = fs::metadata(&target).unwrap().modified().unwrap();
                    let replaced = String::from_utf8(old_bytes.clone())
                        .unwrap()
                        .replace("甲乙", "丙丁");
                    assert_eq!(replaced.len(), old_bytes.len());
                    let tmp = e.runtime.join(".rename-tmp");
                    {
                        let mut f = fs::File::create(&tmp).unwrap();
                        f.write_all(replaced.as_bytes()).unwrap();
                        f.set_modified(old_mtime).unwrap();
                    }
                    fs::rename(&tmp, &target).unwrap();
                },
            },
            Case {
                name: "android_folder_no_ctime",
                account_follow: true,
                expect_materialize_unchanged: false,
                check_deploy_receipt: true,
                expect_deploy_unchanged: false,
                mutate: |e| {
                    // Simulate Android /sdcard FUSE folder where ctime is not kept:
                    // disable ctime trust AND mutate file keeping identical size & mtime.
                    set_force_no_ctime_for_test(true);
                    let target = e.runtime.join("demo.dict.yaml");
                    let old_bytes = fs::read(&target).unwrap();
                    let old_mtime = fs::metadata(&target).unwrap().modified().unwrap();
                    let replaced = String::from_utf8(old_bytes.clone())
                        .unwrap()
                        .replace("甲乙", "戊己");
                    assert_eq!(replaced.len(), old_bytes.len());
                    fs::write(&target, replaced.as_bytes()).unwrap();
                    fs::File::options()
                        .write(true)
                        .open(&target)
                        .unwrap()
                        .set_modified(old_mtime)
                        .unwrap();
                },
            },
        ];

        // Build two shared baselines (desktop vs Android/iOS) and run each case isolated
        // by cloning into a fresh baseline per case so no case contaminates another.
        // To keep the test fast (~7s instead of 60s), share the 3s sleep across all cases!
        let mut envs: Vec<(&Case, Env)> = Vec::new();
        for case in cases {
            envs.push((case, build_baseline_no_sleep(case.account_follow)));
        }
        std::thread::sleep(std::time::Duration::from_secs(3));

        for (case, mut env) in envs {
            // Warm both caches after the shared 3s cutoff sleep.
            assert!(
                all_targets_up_to_date(&env.root, &env.bundled, None, &env.targets),
                "baseline deploy receipt must match before case {}",
                case.name
            );
            reset_input_check_counters();
            assert!(all_targets_up_to_date(
                &env.root,
                &env.bundled,
                None,
                &env.targets
            ));
            assert_eq!(
                input_check_counters().files_hashed,
                0,
                "warmed baseline must hash 0 files before case {}",
                case.name
            );
            env.baseline_digest = compute_materialize_fast_digest(
                &env.root,
                &env.bundled,
                &env.runtime,
                env.key,
                &runtime_files(env.sources.clone()),
                env.selection.as_deref(),
                None,
                None,
                false,
                env.account_follow,
                &env.app_version,
            )
            .expect("baseline fast digest must be cacheable");

            // Apply this case's single mutation.
            (case.mutate)(&mut env);

            let after_digest = compute_materialize_fast_digest(
                &env.root,
                &env.bundled,
                &env.runtime,
                env.key,
                &runtime_files(env.sources.clone()),
                env.selection.as_deref(),
                None,
                None,
                false,
                env.account_follow,
                &env.app_version,
            );
            let mat_unchanged = after_digest == Some(env.baseline_digest);
            assert_eq!(
                mat_unchanged, case.expect_materialize_unchanged,
                "case `{}`: materialize fast check unchanged={mat_unchanged}, expected {}",
                case.name, case.expect_materialize_unchanged
            );

            if case.check_deploy_receipt {
                reset_input_check_counters();
                let deploy_unchanged =
                    all_targets_up_to_date(&env.root, &env.bundled, None, &env.targets);
                assert_eq!(
                    deploy_unchanged, case.expect_deploy_unchanged,
                    "case `{}`: deploy receipt fast check unchanged={deploy_unchanged}, expected {}",
                    case.name, case.expect_deploy_unchanged
                );
                if case.name == "android_folder_no_ctime" {
                    assert!(
                        input_check_counters().files_hashed > 0,
                        "android_folder_no_ctime must fall back to content hashing"
                    );
                }
            }

            // Always reset global test hooks between cases.
            set_force_no_ctime_for_test(false);
            set_librime_version_override_for_test(None);
        }

        // Also confirm real filesystem probe returns true on this host's temp dir.
        let probe_dir = tempfile::tempdir().unwrap();
        assert!(dir_keeps_ctime(probe_dir.path()));

        fn build_baseline_no_sleep(account_follow: bool) -> Env {
            let dir = tempfile::tempdir().unwrap();
            let root = dir.path().join("control");
            let bundled = dir.path().join("bundled");
            let key = "builtin/keytao";
            fs::create_dir_all(root.join("models")).unwrap();
            fs::create_dir_all(root.join("rime-data")).unwrap();
            fs::create_dir_all(&bundled).unwrap();

            fs::write(
                bundled.join("default.yaml"),
                "config_version: '1'\nschema_list: [{schema: demo}]\n",
            )
            .unwrap();
            fs::write(bundled.join("essay.txt"), "词\t10\n").unwrap();
            fs::write(root.join("rime-data/.bundled-version"), "bundle-v1\n").unwrap();
            fs::write(root.join(RuntimeDirs::SETTINGS_FILE), "{}\n").unwrap();
            fs::write(
                root.join(keytao_core::english_mode::SETTINGS_FILE),
                r#"{"candidatePageSize":5,"engine":"rime"}"#,
            )
            .unwrap();
            fs::write(root.join("models/test.gram"), "gram-v1").unwrap();
            fs::write(
                root.join(crate::account::USER_DICTIONARY),
                "---\nname: keytao.user\nversion: '1'\nsort: original\n...\n旧词\tjc\n",
            )
            .unwrap();
            fs::write(root.join(crate::account::USER_WORD_REMOVALS), "删词\tsc\n").unwrap();

            let mut sources = Files::new();
            sources.insert(
                "demo.schema.yaml".into(),
                b"schema: {schema_id: demo, name: Demo, version: '1'}\nengine:\n  processors: [speller, selector, express_editor]\n  segmentors: [abc_segmentor, fallback_segmentor]\n  translators: [table_translator]\n  filters: [uniquifier]\nspeller: {alphabet: abcdefghijklmnopqrstuvwxyz}\ntranslator: {dictionary: demo, enable_user_dict: false}\n"
                    .to_vec(),
            );
            sources.insert(
                "demo.dict.yaml".into(),
                "---\nname: demo\nversion: '1'\nsort: by_weight\nuse_preset_vocabulary: false\n...\n甲乙\tcs\t100\n丁\tw\t1\n戊\tx\t1\n己\ty\t1\n"
                    .as_bytes()
                    .to_vec(),
            );
            sources.insert(
                "default.yaml".into(),
                b"config_version: '1'\nschema_list: [{schema: demo}]\n".to_vec(),
            );

            let selection = Some(vec!["demo".to_owned()]);
            let app_version = "4.0.0".to_owned();
            let mut stat_cache = MaterializeStatCache::new();
            prepare_runtime_with_cache(
                &root,
                &bundled,
                key,
                runtime_files(sources.clone()),
                selection.as_deref(),
                None,
                None,
                false,
                false,
                account_follow,
                &app_version,
                &mut stat_cache,
            )
            .unwrap();

            let runtime = RuntimeDirs::isolated_user_data_dir(&root, key).unwrap();
            fs::write(runtime.join("demo.custom.yaml"), "patch:\n  menu/page_size: 5\n").unwrap();
            fs::write(runtime.join("user.yaml"), "var:\n  previously_selected_schema: demo\n")
                .unwrap();
            fs::write(runtime.join("installation.yaml"), "installation_id: test-1\n").unwrap();
            fs::write(
                runtime.join(crate::account::USER_DICTIONARY),
                fs::read(root.join(crate::account::USER_DICTIONARY)).unwrap(),
            )
            .unwrap();

            let targets = vec![PackageDeployTarget {
                package_key: key.into(),
                package_name: "demo".into(),
                materialize_error: None,
                staged_inputs: None,
            }];
            deploy_packages(&root, &bundled, None, &targets, |_| {}).unwrap();

            Env {
                _dir: dir,
                root,
                bundled,
                runtime,
                targets,
                key,
                sources,
                selection,
                app_version,
                account_follow,
                baseline_digest: [0; 32],
            }
        }
    }

    #[cfg(unix)]
    #[test]
    fn materialize_fast_check_invalidates_on_added_symlink() {
        use std::os::unix::fs::symlink;

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("control");
        let bundled = dir.path().join("bundled");
        let key = "builtin/keytao";
        fs::create_dir_all(root.join("models")).unwrap();
        fs::create_dir_all(root.join("rime-data")).unwrap();
        fs::create_dir_all(&bundled).unwrap();
        fs::write(
            bundled.join("default.yaml"),
            "config_version: '1'\nschema_list: [{schema: demo}]\n",
        )
        .unwrap();
        let mut sources = Files::new();
        sources.insert(
            "demo.schema.yaml".into(),
            b"schema: {schema_id: demo, name: Demo}\n".to_vec(),
        );
        sources.insert(
            "default.yaml".into(),
            b"config_version: '1'\nschema_list: [{schema: demo}]\n".to_vec(),
        );

        let mut stat_cache = MaterializeStatCache::new();
        prepare_runtime_with_cache(
            &root,
            &bundled,
            key,
            runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            false,
            "4.0.0",
            &mut stat_cache,
        )
        .unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(&root, key).unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));

        let before = compute_materialize_fast_digest(
            &root,
            &bundled,
            &runtime,
            key,
            &runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            "4.0.0",
        )
        .expect("baseline fast digest must be cacheable");

        // Add a symlink pointing to an external custom patch inside runtime/<key>/.
        let external = dir.path().join("external.custom.yaml");
        fs::write(&external, "patch:\n  menu/page_size: 9\n").unwrap();
        symlink(&external, runtime.join("demo.custom.yaml")).unwrap();

        let after = compute_materialize_fast_digest(
            &root,
            &bundled,
            &runtime,
            key,
            &runtime_files(sources),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            "4.0.0",
        );
        assert!(
            after.is_none() && after != Some(before),
            "adding a symlink in runtime/<key>/ must make MaterializeFastCache answer changed"
        );
    }

    #[test]
    fn materialize_fast_check_tracks_runtime_removals_and_frontend_custom() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("control");
        let bundled = dir.path().join("bundled");
        let key = "builtin/keytao";
        fs::create_dir_all(root.join("models")).unwrap();
        fs::create_dir_all(root.join("rime-data")).unwrap();
        fs::create_dir_all(&bundled).unwrap();
        fs::write(
            bundled.join("default.yaml"),
            "config_version: '1'\nschema_list: [{schema: demo}]\n",
        )
        .unwrap();
        let mut sources = Files::new();
        sources.insert(
            "demo.schema.yaml".into(),
            b"schema: {schema_id: demo, name: Demo}\n".to_vec(),
        );
        sources.insert(
            "default.yaml".into(),
            b"config_version: '1'\nschema_list: [{schema: demo}]\n".to_vec(),
        );

        let mut stat_cache = MaterializeStatCache::new();
        prepare_runtime_with_cache(
            &root,
            &bundled,
            key,
            runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            true,
            "4.0.0",
            &mut stat_cache,
        )
        .unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(&root, key).unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));

        let before = compute_materialize_fast_digest(
            &root,
            &bundled,
            &runtime,
            key,
            &runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            true,
            "4.0.0",
        )
        .expect("baseline fast digest must be cacheable");

        // Writing a detached runtime `keytao.user.remove.txt` (which mobile must heal into
        // control_root and desktop must track for remove_filter) must invalidate the fast check.
        fs::write(
            runtime.join(crate::account::USER_WORD_REMOVALS),
            "删词\tsc\n",
        )
        .unwrap();
        let after_removal = compute_materialize_fast_digest(
            &root,
            &bundled,
            &runtime,
            key,
            &runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            true,
            "4.0.0",
        );
        assert_ne!(
            after_removal,
            Some(before),
            "runtime/<key>/keytao.user.remove.txt change must invalidate MaterializeFastCache"
        );
        let _ = fs::remove_file(runtime.join(crate::account::USER_WORD_REMOVALS));

        // Adding a user-owned frontend custom file (`squirrel.custom.yaml`) must also invalidate.
        fs::write(runtime.join("squirrel.custom.yaml"), "patch: {}\n").unwrap();
        let after_frontend = compute_materialize_fast_digest(
            &root,
            &bundled,
            &runtime,
            key,
            &runtime_files(sources),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            "4.0.0",
        );
        assert_ne!(
            after_frontend,
            Some(before),
            "runtime/<key>/squirrel.custom.yaml change must invalidate MaterializeFastCache"
        );
    }

    #[test]
    fn materialize_fast_check_tracks_root_grammar_model_manifest() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("control");
        let bundled = dir.path().join("bundled");
        let key = "builtin/keytao";
        fs::create_dir_all(root.join("models")).unwrap();
        fs::create_dir_all(root.join("rime-data")).unwrap();
        fs::create_dir_all(&bundled).unwrap();
        fs::write(
            bundled.join("default.yaml"),
            "config_version: '1'\nschema_list: [{schema: demo}]\n",
        )
        .unwrap();
        let mut sources = Files::new();
        sources.insert(
            "demo.schema.yaml".into(),
            b"schema: {schema_id: demo, name: Demo}\n".to_vec(),
        );
        sources.insert(
            "default.yaml".into(),
            b"config_version: '1'\nschema_list: [{schema: demo}]\n".to_vec(),
        );

        let mut stat_cache = MaterializeStatCache::new();
        prepare_runtime_with_cache(
            &root,
            &bundled,
            key,
            runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            false,
            "4.0.0",
            &mut stat_cache,
        )
        .unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(&root, key).unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));

        let before = compute_materialize_fast_digest(
            &root,
            &bundled,
            &runtime,
            key,
            &runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            "4.0.0",
        )
        .expect("baseline fast digest must be cacheable");

        // Writing a root grammar model manifest read by `ensure_model_in_store` must invalidate.
        fs::write(
            root.join(".keytao-wanxiang-grammar.json"),
            r#"{"version":"1","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size":128}"#,
        )
        .unwrap();
        let after = compute_materialize_fast_digest(
            &root,
            &bundled,
            &runtime,
            key,
            &runtime_files(sources),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            "4.0.0",
        );
        assert_ne!(
            after,
            Some(before),
            "control_root/.keytao-wanxiang-grammar.json must invalidate MaterializeFastCache"
        );
    }

    #[test]
    fn materialize_fast_check_daily_use_and_ignored_list() {
        for (_, patterns, reason) in FAST_DIGEST_IGNORED {
            assert!(!patterns.is_empty() && !reason.trim().is_empty(), "every ignored group must document patterns and a reason");
        }
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("control");
        let bundled = dir.path().join("bundled");
        let key = "builtin/keytao";
        fs::create_dir_all(root.join("models")).unwrap();
        fs::create_dir_all(root.join("rime-data")).unwrap();
        fs::create_dir_all(&bundled).unwrap();
        fs::write(
            bundled.join("default.yaml"),
            "config_version: '1'\nschema_list: [{schema: demo}]\n",
        )
        .unwrap();
        let mut sources = Files::new();
        sources.insert(
            "demo.schema.yaml".into(),
            b"schema: {schema_id: demo, name: Demo}\n".to_vec(),
        );
        sources.insert(
            "default.yaml".into(),
            b"config_version: '1'\nschema_list: [{schema: demo}]\n".to_vec(),
        );

        let mut stat_cache = MaterializeStatCache::new();
        prepare_runtime_with_cache(
            &root,
            &bundled,
            key,
            runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            false,
            "4.0.0",
            &mut stat_cache,
        )
        .unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(&root, key).unwrap();
        // Settled one-time Windows repair marker stays valid in steady state.
        fs::write(root.join(".keytao-windows-build-repair-v1"), "complete-v1\n").unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));

        let baseline = compute_materialize_fast_digest(
            &root,
            &bundled,
            &runtime,
            key,
            &runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            "4.0.0",
        )
        .expect("baseline fast digest must be cacheable");

        // Simulate daily use without waiting for timestamps to settle:
        // 1. Typing 20 words & learning an own word in librime userdb + habits + Lua state + logs.
        fs::create_dir_all(runtime.join("demo.userdb")).unwrap();
        fs::write(runtime.join("demo.userdb/CURRENT"), "MANIFEST-000001\n").unwrap();
        fs::write(runtime.join("demo.userdb/LOG"), "learned word\n").unwrap();
        fs::write(runtime.join("demo.userdb.txt"), "# Rime user dictionary\n").unwrap();
        fs::write(runtime.join("user.yaml"), "var:\n  previously_selected_schema: demo\n").unwrap();
        fs::write(runtime.join("installation.yaml"), "installation_id: dev-1\n").unwrap();
        fs::create_dir_all(runtime.join("JD6_userdata")).unwrap();
        fs::write(runtime.join("JD6_userdata/JD6_usage.tsv"), "词\t20\n").unwrap();
        fs::create_dir_all(runtime.join("lua")).unwrap();
        fs::write(runtime.join("lua/kc_count.txt"), "20\n").unwrap();
        fs::write(root.join(keytao_core::input_habits::HABITS_FILE), "H\t1\n").unwrap();
        fs::create_dir_all(root.join("log")).unwrap();
        fs::write(root.join("log/rime.INFO"), "typed 20 words\n").unwrap();
        // 2. Switching a schema option / reload stamp.
        fs::write(root.join(keytao_core::SCHEMA_SWITCH_REQUEST_FILE), "{}\n").unwrap();
        fs::write(root.join(keytao_core::SCHEMA_SWITCH_APPLIED_FILE), "1\n").unwrap();
        fs::write(root.join(".keytao-live-switches.json"), "{}\n").unwrap();
        fs::write(runtime.join(".keytao-current-schema"), "demo\n").unwrap();
        fs::write(root.join(keytao_core::RELOAD_STAMP_FILE_NAME), "2\n").unwrap();
        // 3. Changing theme and keyboard (+ rendered logo cache & store locks).
        fs::create_dir_all(root.join(".keytao-logo")).unwrap();
        fs::write(root.join(".keytao-logo/demo.png"), "png\n").unwrap();
        fs::write(root.join(".keytao-deploy-plan.lock"), "").unwrap();
        fs::write(root.join(".keytao-wanxiang-stage.lock"), "").unwrap();
        fs::write(root.join(".theme-store.lock"), "").unwrap();
        fs::write(root.join(".keyboard-store.lock"), "").unwrap();
        fs::write(root.join("theme.yaml"), "ui:\n  colorScheme: dark\n").unwrap();
        fs::create_dir_all(root.join("themes")).unwrap();
        fs::write(root.join("themes/my.yaml"), "id: my\n").unwrap();
        fs::write(root.join("keyboard.yaml"), "layers: {}\n").unwrap();
        fs::create_dir_all(root.join("keyboards")).unwrap();
        fs::write(root.join("keyboards/my.yaml"), "id: my\n").unwrap();
        fs::write(root.join(".keyboard.last-good.json"), "{}\n").unwrap();
        // 4. Branch caches, build folders, deploy progress & markers.
        fs::create_dir_all(runtime.join("build")).unwrap();
        fs::write(runtime.join("build/default.yaml"), "x\n").unwrap();
        fs::create_dir_all(runtime.join(".keytao-build-0001")).unwrap();
        fs::write(runtime.join(".keytao-build-0001/default.yaml"), "x\n").unwrap();
        fs::write(runtime.join(".keytao-build-current"), ".keytao-build-0001\n").unwrap();
        fs::write(runtime.join(FAST_CACHE_FILE), "{}\n").unwrap();
        fs::write(runtime.join(STAT_CACHE_FILE), "{}\n").unwrap();
        fs::write(runtime.join(".keytao-package-input-cache.json"), "{}\n").unwrap();
        fs::write(runtime.join(".keytao-package-input-files.json"), "{}\n").unwrap();
        fs::write(root.join(".keytao-deploy-progress.json"), "{}\n").unwrap();
        fs::write(runtime.join("build/.keytao-deploying"), "1\n").unwrap();
        fs::create_dir_all(root.join("no_backup/speech-models")).unwrap();

        let after = compute_materialize_fast_digest(
            &root,
            &bundled,
            &runtime,
            key,
            &runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            "4.0.0",
        );
        assert_eq!(
            after,
            Some(baseline),
            "daily typing, switch, userdb learning, theme/keyboard edit, and caches must keep fast check unchanged"
        );
        fs::remove_file(root.join(".keytao-windows-build-repair-v1")).unwrap();
        assert_ne!(
            compute_materialize_fast_digest(
                &root, &bundled, &runtime, key, &runtime_files(sources),
                Some(&["demo".into()]), None, None, false, false, "4.0.0",
            ),
            Some(baseline),
            "removing .keytao-windows-build-repair-v1 must invalidate MaterializeFastCache"
        );
    }

    #[test]
    fn materialize_fast_check_notices_unknown_files_and_other_package_grams() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("control");
        let bundled = dir.path().join("bundled");
        let key = "builtin/keytao";
        fs::create_dir_all(root.join("models")).unwrap();
        fs::create_dir_all(root.join("rime-data")).unwrap();
        fs::create_dir_all(&bundled).unwrap();
        fs::write(
            bundled.join("default.yaml"),
            "config_version: '1'\nschema_list: [{schema: demo}]\n",
        )
        .unwrap();
        let mut sources = Files::new();
        sources.insert(
            "demo.schema.yaml".into(),
            b"schema: {schema_id: demo, name: Demo}\n".to_vec(),
        );
        sources.insert(
            "default.yaml".into(),
            b"config_version: '1'\nschema_list: [{schema: demo}]\n".to_vec(),
        );

        let mut stat_cache = MaterializeStatCache::new();
        prepare_runtime_with_cache(
            &root,
            &bundled,
            key,
            runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            false,
            "4.0.0",
            &mut stat_cache,
        )
        .unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(&root, key).unwrap();
        let other_runtime = RuntimeDirs::isolated_user_data_dir(&root, "wanxiang").unwrap();
        fs::create_dir_all(&other_runtime).unwrap();
        fs::write(other_runtime.join("unrelated.txt"), "ignored\n").unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));

        let digest = || {
            compute_materialize_fast_digest(
                &root,
                &bundled,
                &runtime,
                key,
                &runtime_files(sources.clone()),
                Some(&["demo".into()]),
                None,
                None,
                false,
                false,
                "4.0.0",
            )
        };
        let baseline = digest().expect("baseline fast digest must be cacheable");

        // Unrelated file in another package does not invalidate.
        fs::write(other_runtime.join("unrelated.txt"), "changed\n").unwrap();
        assert_eq!(digest(), Some(baseline));

        // 1. New unknown file directly in control_root.
        let p_root = root.join("unknown-control-input.txt");
        fs::write(&p_root, "x\n").unwrap();
        assert_ne!(digest(), Some(baseline), "unknown file in control_root must be noticed");
        fs::remove_file(&p_root).unwrap();
        assert_eq!(digest(), Some(baseline));

        // 2. New unknown file below runtime/<key>/.
        let p_rt = runtime.join("unknown-runtime-input.txt");
        fs::write(&p_rt, "x\n").unwrap();
        assert_ne!(digest(), Some(baseline), "unknown file in runtime/<key>/ must be noticed");
        fs::remove_file(&p_rt).unwrap();
        assert_eq!(digest(), Some(baseline));

        // 3. New unknown file below models/.
        let p_models = root.join("models/unknown-model-input.bin");
        fs::write(&p_models, "x\n").unwrap();
        assert_ne!(digest(), Some(baseline), "unknown file in models/ must be noticed");
        fs::remove_file(&p_models).unwrap();
        assert_eq!(digest(), Some(baseline));

        // 4. New *.gram in another package below runtime/.
        let p_other_gram = other_runtime.join("wanxiang-lts-zh-hans.gram");
        fs::write(&p_other_gram, "gram-bytes").unwrap();
        assert_ne!(digest(), Some(baseline), "*.gram in another runtime package must be noticed");
        fs::remove_file(&p_other_gram).unwrap();
        assert_eq!(digest(), Some(baseline));
    }

    #[test]
    fn write_runtime_failed_flush_never_updates_manifest_or_clears_pending() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("control");
        let bundled = dir.path().join("bundled");
        let key = "builtin/keytao";
        fs::create_dir_all(&root).unwrap();
        fs::create_dir_all(&bundled).unwrap();
        let mut sources = Files::new();
        sources.insert("demo.schema.yaml".into(), b"schema: {schema_id: demo}\n".to_vec());
        sources.insert("default.yaml".into(), b"config_version: '1'\nschema_list: [{schema: demo}]\n".to_vec());
        sources.insert("extra.dict.yaml".into(), b"---\nname: extra\n...\n".to_vec());

        let mut stat_cache = MaterializeStatCache::new();
        prepare_runtime_with_cache(
            &root, &bundled, key, runtime_files(sources.clone()), Some(&["demo".into()]),
            None, None, false, false, false, "4.0.0", &mut stat_cache,
        )
        .unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(&root, key).unwrap();
        let manifest_before = fs::read(runtime.join(MANIFEST)).unwrap();

        // Remove extra.dict.yaml (removals-only => no copy_stage sync_dir, first sync_dir is
        // the target_dirs flush right before writing MANIFEST and removing PENDING).
        sources.remove("extra.dict.yaml");
        keytao_core::set_fail_next_sync_dir_for_test(true);
        let res = prepare_runtime_with_cache(
            &root, &bundled, key, runtime_files(sources), Some(&["demo".into()]),
            None, None, false, false, false, "4.0.0", &mut stat_cache,
        );
        keytao_core::set_fail_next_sync_dir_for_test(false);
        assert!(res.is_err(), "injected sync_dir error must fail write_runtime");
        assert_eq!(
            fs::read(runtime.join(MANIFEST)).unwrap(),
            manifest_before,
            "failed flush must never advance .keytao-runtime.json"
        );
        assert!(
            runtime.join(PENDING).is_file(),
            "failed flush must never delete .keytao-runtime.pending.json"
        );
    }

    #[test]
    fn first_install_saves_materialize_stat_cache() {
        struct NoopSink;
        impl crate::EventSink for NoopSink {
            fn emit(&self, _: crate::CoreEvent) {}
        }

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("control");
        let bundled = dir.path().join("bundled");
        let data_dir = dir.path().join("app-data");
        let cache_dir = dir.path().join("cache");
        for d in [&root, &bundled, &data_dir, &cache_dir] {
            fs::create_dir_all(d).unwrap();
        }
        fs::write(
            bundled.join("default.yaml"),
            "config_version: '1'\nschema_list: [{schema: demo}]\n",
        )
        .unwrap();
        fs::write(
            bundled.join("demo.schema.yaml"),
            "schema: {schema_id: demo, name: Demo}\n",
        )
        .unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));

        let core = Core::new(
            crate::AppEnv {
                data_dir,
                cache_dir,
                resource_dir: dir.path().join("resources"),
                app_version: "4.0.0".into(),
                platform: crate::Platform::MacOs,
            },
            std::sync::Arc::new(NoopSink),
        )
        .unwrap();

        let runtime = RuntimeDirs::isolated_user_data_dir(&root, "builtin/keytao").unwrap();
        assert!(!runtime.exists(), "runtime must not exist before first install");
        prepare_targets_inner(&core, &root, &bundled, false, Some("builtin/keytao")).unwrap();
        let stat_cache_path = runtime.join(STAT_CACHE_FILE);
        assert!(
            stat_cache_path.is_file(),
            "first install must save .keytao-materialize-stat-cache.json"
        );
        let data: MaterializeStatCacheData =
            serde_json::from_slice(&fs::read(&stat_cache_path).unwrap()).unwrap();
        assert_eq!(data.app_version, "4.0.0");
        assert!(
            !data.entries.is_empty(),
            "saved stat cache must record hashed bundled files on first install"
        );
        let same_ver = MaterializeStatCache::load(&runtime, &[&root, &runtime, &bundled], "4.0.0");
        assert!(
            !same_ver.entries.is_empty(),
            "stat cache must load entries for the same app version"
        );
        let other_ver = MaterializeStatCache::load(&runtime, &[&root, &runtime, &bundled], "4.0.1");
        assert!(
            other_ver.entries.is_empty(),
            "stat cache from another app version must be ignored"
        );
    }

    #[test]
    fn review3_q1_fast_digest_must_not_ignore_nested_build_or_logs_in_runtime() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("control");
        let bundled = dir.path().join("bundled");
        let key = "builtin/keytao";
        fs::create_dir_all(root.join("models")).unwrap();
        fs::create_dir_all(root.join("rime-data")).unwrap();
        fs::create_dir_all(&bundled).unwrap();
        fs::write(
            bundled.join("default.yaml"),
            "config_version: '1'\nschema_list: [{schema: demo}]\n",
        )
        .unwrap();
        let mut sources = Files::new();
        sources.insert(
            "demo.schema.yaml".into(),
            b"schema: {schema_id: demo, name: Demo}\n".to_vec(),
        );
        sources.insert(
            "default.yaml".into(),
            b"config_version: '1'\nschema_list: [{schema: demo}]\n".to_vec(),
        );

        let mut stat_cache = MaterializeStatCache::new();
        prepare_runtime_with_cache(
            &root,
            &bundled,
            key,
            runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            false,
            "4.0.0",
            &mut stat_cache,
        )
        .unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(&root, key).unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));

        let baseline = compute_materialize_fast_digest(
            &root,
            &bundled,
            &runtime,
            key,
            &runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            "4.0.0",
        )
        .expect("baseline fast digest must be cacheable");

        // Nested `lua/build/helper.lua` and `dicts/logs/extra.dict.yaml` are NOT excluded by
        // `private_path` or `isolated_deploy::reserved_package_input_component`.
        assert!(!private_path("lua/build/helper.lua"));
        assert!(!private_path("dicts/logs/extra.dict.yaml"));
        fs::create_dir_all(runtime.join("lua/build")).unwrap();
        fs::write(runtime.join("lua/build/helper.lua"), "return 1\n").unwrap();
        fs::create_dir_all(runtime.join("dicts/logs")).unwrap();
        fs::write(runtime.join("dicts/logs/extra.dict.yaml"), "---\nname: extra\n...\n").unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));

        let after = compute_materialize_fast_digest(
            &root,
            &bundled,
            &runtime,
            key,
            &runtime_files(sources),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            "4.0.0",
        );
        assert_ne!(
            after,
            Some(baseline),
            "nested runtime/<key>/lua/build/helper.lua and dicts/logs/extra.dict.yaml must invalidate MaterializeFastCache"
        );
    }

    #[test]
    fn review3_q1_fast_digest_must_not_hide_redeploy_or_deploy_failed_markers() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("control");
        let bundled = dir.path().join("bundled");
        let key = "builtin/keytao";
        fs::create_dir_all(root.join("models")).unwrap();
        fs::create_dir_all(root.join("rime-data")).unwrap();
        fs::create_dir_all(&bundled).unwrap();
        fs::write(
            bundled.join("default.yaml"),
            "config_version: '1'\nschema_list: [{schema: demo}]\n",
        )
        .unwrap();
        let mut sources = Files::new();
        sources.insert(
            "demo.schema.yaml".into(),
            b"schema: {schema_id: demo, name: Demo}\n".to_vec(),
        );
        sources.insert(
            "default.yaml".into(),
            b"config_version: '1'\nschema_list: [{schema: demo}]\n".to_vec(),
        );

        let mut stat_cache = MaterializeStatCache::new();
        prepare_runtime_with_cache(
            &root,
            &bundled,
            key,
            runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            false,
            "4.0.0",
            &mut stat_cache,
        )
        .unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(&root, key).unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));

        let baseline = compute_materialize_fast_digest(
            &root,
            &bundled,
            &runtime,
            key,
            &runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            "4.0.0",
        )
        .expect("baseline fast digest must be cacheable");

        // Writing a Lua `.keytao-redeploy` trigger must never be hidden as "nothing changed".
        fs::write(runtime.join(keytao_core::deploy_child::REDEPLOY_REQUEST_FILE), "1\n").unwrap();
        let after_runtime_redeploy = compute_materialize_fast_digest(
            &root,
            &bundled,
            &runtime,
            key,
            &runtime_files(sources.clone()),
            Some(&["demo".into()]),
            None,
            None,
            false,
            false,
            "4.0.0",
        );
        assert_ne!(
            after_runtime_redeploy,
            Some(baseline),
            "runtime/<key>/.keytao-redeploy must invalidate MaterializeFastCache"
        );
    }

    #[test]
    fn review3_q2_real_installation_daily_use_must_still_hit_fast_check() {
        struct NoopSink;
        impl crate::EventSink for NoopSink {
            fn emit(&self, _: crate::CoreEvent) {}
        }

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("control");
        let bundled = dir.path().join("bundled");
        let data_dir = dir.path().join("app-data");
        let cache_dir = dir.path().join("cache");
        for d in [&root, &bundled, &data_dir, &cache_dir] {
            fs::create_dir_all(d).unwrap();
        }
        smoke_fixture::write_with_user_dictionary(&bundled, true).unwrap();

        let core = Core::new(
            crate::AppEnv {
                data_dir,
                cache_dir,
                resource_dir: dir.path().join("resources"),
                app_version: "4.0.0".into(),
                platform: crate::Platform::MacOs,
            },
            std::sync::Arc::new(NoopSink),
        )
        .unwrap();

        // 1. Deploy and activate builtin/keytao with real librime.
        let (targets, stages) = prepare_deploy_targets(&core, &root, &bundled, Some("builtin/keytao")).unwrap();
        keytao_core::isolated_deploy::deploy_packages(&root, &bundled, None, &targets, |_| {}).unwrap();
        drop(stages);
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "builtin/keytao").unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(&root, "builtin/keytao").unwrap();

        let load_sources = || {
            let mut stat_cache = MaterializeStatCache::new();
            let mut sources = RuntimeFiles::new();
            walk_files(&bundled, "", private_path, &mut |source, name| {
                sources.insert(name.to_owned(), stat_cache.runtime_file_disk(source)?);
                Ok(())
            })
            .unwrap();
            sources
        };

        // Settle > 2s and warm MaterializeFastCache via prepare_deploy_targets.
        std::thread::sleep(std::time::Duration::from_secs(3));
        let (t1, s1) = prepare_deploy_targets(&core, &root, &bundled, Some("builtin/keytao")).unwrap();
        assert!(t1[0].staged_inputs.is_none(), "warm materialize must produce no staged edits");
        drop(s1);
        let cached = load_materialize_fast_cache(&runtime)
            .expect("FAST_CACHE_FILE must be written and readable after settled materialize");

        // 2. Real daily use:
        //    (a) Type and commit 20 words through real ImeRuntime (writes .userdb, user.yaml, .keytao-current-schema).
        {
            let ime = keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned());
            ime.init_without_deploy().unwrap();
            let session = ime.create_session().unwrap();
            let mut committed = 0usize;
            for _ in 0..20 {
                session.reset().unwrap();
                for ch in smoke_fixture::CODE.bytes() {
                    session.process_key_result(ch.into(), 0).unwrap();
                }
                let res = session.process_key_result(b' '.into(), 0).unwrap();
                if res.state.committed.is_some() {
                    committed += 1;
                }
            }
            assert_eq!(committed, 20, "must commit 20 real words through librime");
        }
        //    (b) Record real typing habits, theme, and keyboard edits.
        fs::write(root.join(keytao_core::input_habits::HABITS_FILE), "V1\n").unwrap();
        fs::write(root.join(keytao_core::input_habits::HABITS_LOCK_FILE), "").unwrap();
        fs::write(root.join("theme.yaml"), "ui:\n  colorScheme: dark\n").unwrap();
        fs::create_dir_all(root.join("themes")).unwrap();
        fs::write(root.join("themes/my.yaml"), "id: my\n").unwrap();
        fs::write(root.join("keyboard.yaml"), "layers: {}\n").unwrap();
        fs::create_dir_all(root.join("keyboards")).unwrap();
        fs::write(root.join("keyboards/my.yaml"), "id: my\n").unwrap();

        let sources = load_sources();
        let after_typing = compute_materialize_fast_digest(
            &root, &bundled, &runtime, "builtin/keytao", &sources,
            None, None, None, false, false, "4.0.0",
        );
        assert_eq!(
            after_typing,
            Some(cached.digest),
            "typing 20 words, theme, keyboard, and habits must keep MaterializeFastCache unchanged"
        );

        //    (c) Add an own word (must invalidate -> redeploy -> settle -> warm again).
        crate::user_words::add_user_word(&core, "keytao", &root, "自造词", "zzc", None).unwrap();
        let (t2, s2) = prepare_deploy_targets(&core, &root, &bundled, Some("builtin/keytao")).unwrap();
        keytao_core::isolated_deploy::deploy_packages(&root, &bundled, None, &t2, |_| {}).unwrap();
        drop(s2);
        std::thread::sleep(std::time::Duration::from_secs(3));
        let (t3, s3) = prepare_deploy_targets(&core, &root, &bundled, Some("builtin/keytao")).unwrap();
        assert!(t3[0].staged_inputs.is_none());
        drop(s3);
        let cached_after_word = load_materialize_fast_cache(&runtime)
            .expect("FAST_CACHE_FILE must be written after own-word deploy settles");

        //    (d) Switch schema/package via real switch_ready_package.
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "builtin/keytao").unwrap();
        let after_switch = compute_materialize_fast_digest(
            &root, &bundled, &runtime, "builtin/keytao", &sources,
            None, None, None, false, false, "4.0.0",
        );
        assert_eq!(
            after_switch,
            Some(cached_after_word.digest),
            "baseline real daily use (20 words, habits, theme/keyboard, switch_ready_package) must hit fast cache"
        );

        //    (e) Real cross-platform non-deploy entries present on real installs:
        //        - `engines/libjd/dictionaries` (FAST_DIGEST_IGNORED has `libjd` instead of `engines`),
        //          which makes `collect_plain_dir_stats(control_root, recursive=false)` return `None`
        //          on EVERY check forever;
        //        - `keytao-ime-engine.json`, `android_ime.json`, `ios_ime.json`,
        //          `.keytao-ime-accessibility.json`, `.keytao-sync-base-1.json`.
        fs::write(root.join("keytao-ime-engine.json"), "{\"schema\":\"keytao_smoke\"}\n").unwrap();
        fs::write(root.join("android_ime.json"), "{}\n").unwrap();
        fs::write(root.join(".keytao-ime-accessibility.json"), "{\"trusted\":true}\n").unwrap();
        fs::write(root.join(".keytao-sync-base-1.json"), "{}\n").unwrap();
        fs::create_dir_all(root.join("engines/libjd/dictionaries")).unwrap();

        let after_real_entries = compute_materialize_fast_digest(
            &root, &bundled, &runtime, "builtin/keytao", &sources,
            None, None, None, false, false, "4.0.0",
        );
        assert_eq!(
            after_real_entries,
            Some(cached_after_word.digest),
            "real non-deploy control_root entries (engines/, keytao-ime-engine.json, android_ime.json, .keytao-ime-accessibility.json, .keytao-sync-base-1.json) must not disable MaterializeFastCache"
        );
    }
}
