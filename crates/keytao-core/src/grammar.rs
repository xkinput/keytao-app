use super::*;
use serde_yaml::Value;
use std::path::{Path, PathBuf};

#[cfg(test)]
fn rime_build_dirs(user_data_dir: &Path, shared_data_dir: &Path) -> (PathBuf, PathBuf) {
    let dirs = RuntimeDirs::flat(user_data_dir, shared_data_dir);
    (dirs.staging_dir, dirs.prebuilt_data_dir)
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios",
    test
))]
pub(crate) fn rime_log_dir(user_data_dir: &Path) -> PathBuf {
    user_data_dir.join("log")
}

const MAX_RIME_LOG_FILES: usize = 20;
const MAX_RIME_LOG_FILE_BYTES: u64 = 4 * 1024 * 1024;
const MAX_RIME_LOG_TOTAL_BYTES: u64 = 16 * 1024 * 1024;
const ACTIVE_RIME_LOG_GRACE: std::time::Duration = std::time::Duration::from_secs(60 * 60);

pub fn prune_rime_logs_for_root(user_data_dir: &Path) {
    prune_rime_logs(&rime_log_dir(user_data_dir));
}

fn shorten_log_file_in_place(path: &Path, keep_tail: u64) -> Option<u64> {
    use std::io::{Read, Seek, SeekFrom, Write};
    let meta = std::fs::symlink_metadata(path).ok()?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return None;
    }
    let len = meta.len();
    if len <= keep_tail {
        return Some(len);
    }
    let mut file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(path)
        .ok()?;
    let start = len - keep_tail;
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut tail = Vec::with_capacity(keep_tail as usize);
    file.read_to_end(&mut tail).ok()?;
    // Start cleanly after the first newline when present so we don't split a UTF-8 line.
    let offset = tail
        .iter()
        .position(|&b| b == b'\n')
        .map(|pos| pos + 1)
        .filter(|&pos| pos < tail.len())
        .unwrap_or(0);
    let kept = &tail[offset..];
    file.seek(SeekFrom::Start(0)).ok()?;
    file.write_all(kept).ok()?;
    file.set_len(kept.len() as u64).ok()?;
    let _ = file.flush();
    Some(kept.len() as u64)
}

pub(crate) fn prune_rime_logs(log_dir: &Path) {
    let now = std::time::SystemTime::now();
    let Ok(entries) = std::fs::read_dir(log_dir) else {
        return;
    };
    let mut logs: Vec<_> = entries
        .filter_map(Result::ok)
        .filter_map(|entry| {
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if ![
                (".log.INFO.", ".INFO.log"),
                (".log.WARNING.", ".WARNING.log"),
                (".log.ERROR.", ".ERROR.log"),
                (".log.FATAL.", ".FATAL.log"),
            ]
            .iter()
            .any(|(marker, suffix)| name.contains(marker) || name.ends_with(suffix))
                || !entry.file_type().ok()?.is_file()
            {
                return None;
            }
            let meta = entry.metadata().ok()?;
            Some((meta.modified().ok()?, meta.len(), entry.path()))
        })
        .collect();
    logs.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| b.2.cmp(&a.2)));
    let mut kept = 0usize;
    let mut total_bytes = 0u64;
    for (index, (modified, size, path)) in logs.into_iter().enumerate() {
        // Leave any file modified within the last hour (or with a future clock)
        // untouched so an open non-O_APPEND glog writer is never truncated mid-write.
        let recently_modified = now
            .duration_since(modified)
            .map_or(true, |age| age < ACTIVE_RIME_LOG_GRACE);
        if recently_modified {
            kept += 1;
            total_bytes = total_bytes.saturating_add(size);
            continue;
        }
        if index == 0 {
            // Never delete the newest log file; shorten it in place once inactive.
            let final_size = if size > MAX_RIME_LOG_FILE_BYTES {
                shorten_log_file_in_place(&path, MAX_RIME_LOG_FILE_BYTES / 2).unwrap_or(size)
            } else {
                size
            };
            kept += 1;
            total_bytes = total_bytes.saturating_add(final_size);
            continue;
        }
        let within_count = kept < MAX_RIME_LOG_FILES;
        let within_file = size <= MAX_RIME_LOG_FILE_BYTES;
        let within_total = total_bytes.saturating_add(size) <= MAX_RIME_LOG_TOTAL_BYTES;
        if within_count && within_file && within_total {
            kept += 1;
            total_bytes = total_bytes.saturating_add(size);
        } else {
            let _ = std::fs::remove_file(path);
        }
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub fn librime_runtime_version() -> Option<String> {
    let _rime = rime::rime_api_lock();
    unsafe {
        let api = librime_sys::rime_get_api();
        let get_version = (*api).get_version?;
        let version = get_version();
        if version.is_null() {
            return None;
        }
        std::ffi::CStr::from_ptr(version)
            .to_str()
            .ok()
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(ToOwned::to_owned)
    }
}

#[cfg(not(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
)))]
pub fn librime_runtime_version() -> Option<String> {
    None
}

/// Check whether the loaded librime has registered its Lua module without loading it.
pub fn librime_lua_available() -> bool {
    #[cfg(any(
        target_os = "linux",
        target_os = "windows",
        target_os = "macos",
        target_os = "android",
        target_os = "ios"
    ))]
    {
        let _rime = rime::rime_api_lock();
        unsafe { rime::lua_module_registered() }
    }
    #[cfg(not(any(
        target_os = "linux",
        target_os = "windows",
        target_os = "macos",
        target_os = "android",
        target_os = "ios"
    )))]
    {
        false
    }
}

/// Probe the optional grammar plugin without initializing its grammar component.
/// macOS preflights loadability; other desktop platforms check module/file presence
/// because loading a separate plugin runs its registration constructor.
pub fn octagram_available() -> bool {
    #[cfg(target_os = "ios")]
    {
        cfg!(keytao_ios_octagram)
    }
    #[cfg(any(
        target_os = "linux",
        target_os = "windows",
        target_os = "macos",
        target_os = "android"
    ))]
    {
        let _rime = rime::rime_api_lock();
        unsafe { rime::octagram_available() }
    }
    #[cfg(not(any(
        target_os = "linux",
        target_os = "windows",
        target_os = "macos",
        target_os = "android",
        target_os = "ios"
    )))]
    false
}

#[cfg(any(target_os = "macos", test))]
pub(crate) const WANXIANG_GRAMMAR_FILE: &str = "wanxiang-lts-zh-hans.gram";
#[cfg(target_os = "macos")]
const SENTENCE_MODEL_FILE: &str = "sentence-model.safetensors";
pub const MANAGED_SENTENCE_MODEL_FILE: &str = ".keytao-sentence-model.safetensors";
pub const MANAGED_SENTENCE_25M_MODEL_FILE: &str = ".keytao-sentence-model-25m.safetensors";
#[cfg(target_os = "macos")]
pub(crate) const SENTENCE_MODEL_FILES: [&str; 3] = [
    SENTENCE_MODEL_FILE,
    MANAGED_SENTENCE_MODEL_FILE,
    MANAGED_SENTENCE_25M_MODEL_FILE,
];

/// Register the optional candidate filter without opening any model or session.
pub fn ime_lm_available() -> bool {
    #[cfg(any(
        target_os = "macos",
        target_os = "linux",
        target_os = "windows",
        target_os = "android",
        target_os = "ios",
    ))]
    {
        let _rime = rime::rime_api_lock();
        unsafe { rime::require_ime_lm_module() }
    }
    #[cfg(not(any(
        target_os = "macos",
        target_os = "linux",
        target_os = "windows",
        target_os = "android",
        target_os = "ios",
    )))]
    false
}

// librime 1.17.0 grammar.h: Grammar::Evaluate's no-grammar log(1e-6).
pub(crate) const NEUTRAL_GRAMMAR_PENALTY: f64 = -13.815510557964274;

fn is_safe_model_component(part: &str) -> bool {
    !part.is_empty()
        && !part.contains(['/', '\\', ':'])
        && !part.ends_with(['.', ' '])
        && !part.chars().any(char::is_control)
}

/// KeyTao's managed shared models live under `<control_root>/models/<file>`.
/// Isolated runtimes sit at `<control_root>/runtime/<key>` (depth 2) or
/// `<control_root>/runtime/builtin/<key>` (depth 3), so they address shared
/// models with `../../models/<name>` or `../../../models/<name>`.
pub fn managed_models_relative_target(value: &str) -> Option<(usize, &str)> {
    let (depth, name) = if let Some(name) = value.strip_prefix("../../models/") {
        (2, name)
    } else if let Some(name) = value.strip_prefix("../../../models/") {
        (3, name)
    } else {
        return None;
    };
    is_safe_model_component(name).then_some((depth, name))
}

pub(crate) fn valid_grammar_language(language: &str) -> bool {
    if managed_models_relative_target(language).is_some() {
        return true;
    }
    !language.contains(['\\', ':'])
        && language.split('/').all(|part| {
            !part.is_empty() && !part.ends_with(['.', ' ']) && !part.chars().any(char::is_control)
        })
}

fn check_no_link(metadata: &std::fs::Metadata) -> std::io::Result<()> {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        use windows::Win32::Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT;
        if metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT.0 != 0 {
            return Err(std::io::ErrorKind::InvalidData.into());
        }
    }
    if metadata.is_symlink() {
        return Err(std::io::ErrorKind::InvalidData.into());
    }
    Ok(())
}

// Stop at an unsafe candidate before trying a lower-priority resolver root.
fn grammar_model_at(root: &Path, file_name: &str) -> std::io::Result<PathBuf> {
    if let Some((depth, name)) = managed_models_relative_target(file_name) {
        // Staged deployment compiles inside `runtime/<key>/.keytao-deploy-stage`,
        // one directory deeper than the runtime directory that will load the model.
        let mut base = if root.file_name().and_then(|n| n.to_str()) == Some(".keytao-deploy-stage")
        {
            root.parent().ok_or(std::io::ErrorKind::NotFound)?
        } else {
            root
        };
        for _ in 0..depth {
            base = base.parent().ok_or(std::io::ErrorKind::NotFound)?;
        }
        let models_dir = base.join("models");
        let dir_meta = std::fs::symlink_metadata(&models_dir)?;
        check_no_link(&dir_meta)?;
        if !dir_meta.is_dir() {
            return Err(std::io::ErrorKind::InvalidData.into());
        }
        let path = models_dir.join(name);
        let file_meta = std::fs::symlink_metadata(&path)?;
        check_no_link(&file_meta)?;
        if !file_meta.is_file() {
            return Err(std::io::ErrorKind::InvalidData.into());
        }
        return Ok(path);
    }
    let mut path = root.to_path_buf();
    let mut parts = file_name.split('/').peekable();
    while let Some(part) = parts.next() {
        path.push(part);
        let metadata = std::fs::symlink_metadata(&path)?;
        check_no_link(&metadata)?;
        if (parts.peek().is_some() && !metadata.is_dir())
            || (parts.peek().is_none() && !metadata.is_file())
        {
            return Err(std::io::ErrorKind::InvalidData.into());
        }
    }
    Ok(path)
}

pub(crate) fn deployed_grammar_model_files(user_dir: &Path) -> Vec<PathBuf> {
    if cfg!(all(target_os = "ios", not(keytao_ios_octagram))) {
        return Vec::new();
    }
    let Ok(dirs) = RuntimeDirs::resolve(user_dir, user_dir) else {
        return Vec::new();
    };
    deployed_grammar_model_files_for_dirs(&dirs, user_dir)
}

pub(crate) fn deployed_grammar_model_files_for_dirs(
    dirs: &RuntimeDirs,
    grammar_user_dir: &Path,
) -> Vec<PathBuf> {
    if cfg!(all(target_os = "ios", not(keytao_ios_octagram))) {
        return Vec::new();
    }
    let staging_dir = crate::runtime_dirs::runtime_build_dir(&dirs.user_data_dir)
        .unwrap_or_else(|_| dirs.staging_dir.clone());
    let Ok(entries) = std::fs::read_dir(&staging_dir) else {
        return Vec::new();
    };
    let mut search_dirs = vec![
        dirs.user_data_dir.as_path(),
        grammar_user_dir,
        dirs.shared_data_dir.as_path(),
    ];
    if dirs.user_data_dir.file_name().and_then(|n| n.to_str()) == Some(".keytao-deploy-stage") {
        if let Some(runtime_parent) = dirs.user_data_dir.parent() {
            search_dirs.insert(1, runtime_parent);
        }
    }
    let mut models = std::collections::BTreeSet::new();
    for entry in entries.flatten() {
        let Ok(file_type) = entry.file_type() else {
            continue;
        };
        if !file_type.is_file() {
            continue;
        }
        let name = entry.file_name();
        let Some(name) = name.to_str() else {
            continue;
        };
        if !name.ends_with(".schema.yaml") {
            continue;
        }
        let Some(language) = std::fs::read(entry.path())
            .ok()
            .and_then(|bytes| serde_yaml::from_slice::<Value>(&bytes).ok())
            .and_then(|schema| schema["grammar"]["language"].as_str().map(str::to_owned))
            .filter(|language| valid_grammar_language(language))
        else {
            continue;
        };
        let file_name = format!("{language}.gram");
        for &dir in &search_dirs {
            match grammar_model_at(dir, &file_name) {
                Ok(candidate) => {
                    models.insert(candidate);
                    break;
                }
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => continue,
                Err(_) => break,
            }
        }
    }
    models.into_iter().collect()
}

pub(crate) fn wanxiang_grammar_enabled(user_dir: &Path) -> bool {
    !deployed_grammar_model_files(user_dir).is_empty()
}

pub(crate) fn wanxiang_grammar_enabled_for_dirs(
    dirs: &RuntimeDirs,
    grammar_user_dir: &Path,
) -> bool {
    !deployed_grammar_model_files_for_dirs(dirs, grammar_user_dir).is_empty()
        || !deployed_grammar_model_files(grammar_user_dir).is_empty()
}

/// Patch generated configs only; package sources and user overrides stay intact.
// shortcut: Octagram still selects BeamSearch, so equal-weight sentences may reorder;
// exact 1.2.7 tie parity needs a schema-aware C++ factory unavailable through RimeApi.
pub(crate) fn patch_neutral_grammar(user_dir: &Path) {
    update_neutral_grammar(user_dir, true);
}

pub(crate) fn update_neutral_grammar(user_dir: &Path, enabled: bool) {
    if !wanxiang_grammar_enabled(user_dir) {
        return;
    }
    let Ok(dirs) = RuntimeDirs::resolve(user_dir, user_dir) else {
        return;
    };
    let build = dirs.staging_dir;
    match std::fs::symlink_metadata(&build) {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            eprintln!("KeyTao: warning: refuse symbolic link: {}", build.display());
            return;
        }
        Err(error) => {
            eprintln!("KeyTao: warning: inspect {}: {error}", build.display());
            return;
        }
        Ok(_) => {}
    }
    for schema_id in configured_schema_list_from_dir(user_dir) {
        let result = (|| -> Result<(), String> {
            if !valid_rime_build_id(&schema_id) {
                return Err(format!("invalid schema id: {schema_id}"));
            }
            let path = build.join(format!("{schema_id}.schema.yaml"));
            let metadata = match std::fs::symlink_metadata(&path) {
                Ok(metadata) => metadata,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
                Err(error) => return Err(format!("inspect {}: {error}", path.display())),
            };
            if metadata.file_type().is_symlink() {
                return Err(format!("refuse symbolic link: {}", path.display()));
            }
            let mut content = std::fs::read(&path)
                .map_err(|error| format!("read {}: {error}", path.display()))?;
            let grammar = format!(
                "grammar:\n  language: \"\"\n  non_collocation_penalty: {NEUTRAL_GRAMMAR_PENALTY}\n"
            );
            let block = format!("# KeyTao neutral grammar\n{grammar}");
            let block_with_newline =
                format!("\n# KeyTao neutral grammar (added newline)\n{grammar}");
            if !enabled {
                // Legacy patches added a separator to librime's unterminated YAML.
                let legacy = format!("\n{grammar}");
                let original = content
                    .strip_suffix(block_with_newline.as_bytes())
                    .or_else(|| {
                        content
                            .strip_suffix(block.as_bytes())
                            .filter(|bytes| bytes.is_empty() || bytes.ends_with(b"\n"))
                    })
                    .or_else(|| content.strip_suffix(legacy.as_bytes()));
                if let Some(original) = original {
                    write_file_atomic(&path, original)
                        .map_err(|error| format!("write {}: {error}", path.display()))?;
                }
                return Ok(());
            }
            if content
                .split(|byte| *byte == b'\n')
                .any(|line| line.starts_with(b"grammar:"))
            {
                let recognized =
                    serde_yaml::from_slice::<Value>(&content)
                        .ok()
                        .is_some_and(|schema| {
                            let grammar = &schema["grammar"];
                            grammar["language"]
                                .as_str()
                                .is_some_and(|language| !language.is_empty())
                                || (grammar.as_mapping().is_some_and(|keys| keys.len() == 2)
                                    && grammar["language"].as_str() == Some("")
                                    && grammar["non_collocation_penalty"].as_f64()
                                        == Some(NEUTRAL_GRAMMAR_PENALTY))
                        });
                return if recognized {
                    Ok(())
                } else {
                    Err(format!("skip existing grammar block: {}", path.display()))
                };
            }
            // Compiled YAML scalars must never pass through a serializer.
            content.extend_from_slice(if content.ends_with(b"\n") {
                block.as_bytes()
            } else {
                block_with_newline.as_bytes()
            });
            write_file_atomic(&path, &content)
                .map_err(|error| format!("write {}: {error}", path.display()))
        })();
        if let Err(error) = result {
            eprintln!("KeyTao: warning: neutral grammar patch skipped: {error}");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn prune_rime_logs_keeps_newest_twenty_and_preserves_other_files() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-rime-log-prune-{suffix}"));
        std::fs::create_dir_all(&dir).unwrap();
        let levels = ["INFO", "WARNING", "ERROR", "FATAL"];
        let mut names = Vec::new();
        for index in 0..29 {
            let level = levels[index % 4];
            let name = if (4..25).contains(&index) {
                format!("rime.keytao.log.{level}.{:02}", 99 - index)
            } else {
                format!("rime.keytao.20261120.{index}.{level}.log")
            };
            let file = std::fs::File::create(dir.join(&name)).unwrap();
            file.set_modified(UNIX_EPOCH + std::time::Duration::from_secs(index as u64 + 1))
                .unwrap();
            names.push(name);
        }
        for name in [
            "keytao-app.log",
            "keytao-ime.log",
            "rime.log.INFO",
            "archive.ERROR.log.gz",
            "other.txt",
        ] {
            std::fs::write(dir.join(name), "keep").unwrap();
        }
        std::fs::create_dir(dir.join("directory.INFO.log")).unwrap();
        super::prune_rime_logs(&dir);
        for (index, name) in names.iter().enumerate() {
            assert_eq!(dir.join(name).exists(), index >= 9, "{name}");
        }
        for name in [
            "keytao-app.log",
            "keytao-ime.log",
            "rime.log.INFO",
            "archive.ERROR.log.gz",
            "other.txt",
        ] {
            assert_eq!(std::fs::read_to_string(dir.join(name)).unwrap(), "keep");
        }
        assert!(dir.join("directory.INFO.log").is_dir());
        super::prune_rime_logs(&dir.join("missing"));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn same_root_user_and_shared_use_separate_build_dirs() {
        let root = Path::new("/tmp/keytao");
        let (staging, prebuilt) = rime_build_dirs(root, root);
        assert_eq!(staging, Path::new("/tmp/keytao/build"));
        assert_eq!(prebuilt, Path::new("/tmp/keytao/prebuilt"));
    }

    #[test]
    fn prune_rime_logs_shortens_oversized_newest_instead_of_deleting_and_caps_total() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-rime-log-cap-{suffix}"));
        std::fs::create_dir_all(&dir).unwrap();
        let newest = dir.join("rime.keytao.20261230.newest.INFO.log");
        let line = "log line entry 0123456789abcdef\n";
        let mut big = Vec::with_capacity((MAX_RIME_LOG_FILE_BYTES as usize) + 64 * 1024);
        while big.len() < (MAX_RIME_LOG_FILE_BYTES as usize) + 32 * 1024 {
            big.extend_from_slice(line.as_bytes());
        }
        big.extend_from_slice(b"TAIL_MARKER_KEPT\n");
        std::fs::write(&newest, &big).unwrap();
        std::fs::File::options()
            .write(true)
            .open(&newest)
            .unwrap()
            .set_modified(UNIX_EPOCH + std::time::Duration::from_secs(100))
            .unwrap();

        // Add 6 older 3.5 MiB logs (21 MiB total) so total exceeds 16 MiB cap.
        let chunk = vec![b'x'; 3_500_000];
        let mut older = Vec::new();
        for i in 0..6 {
            let path = dir.join(format!("rime.keytao.20261230.old{i}.INFO.log"));
            std::fs::write(&path, &chunk).unwrap();
            std::fs::File::options()
                .write(true)
                .open(&path)
                .unwrap()
                .set_modified(UNIX_EPOCH + std::time::Duration::from_secs(10 + i as u64))
                .unwrap();
            older.push(path);
        }

        super::prune_rime_logs(&dir);

        assert!(newest.is_file(), "newest log must never be deleted");
        let newest_bytes = std::fs::read(&newest).unwrap();
        assert!(
            (newest_bytes.len() as u64) <= MAX_RIME_LOG_FILE_BYTES / 2,
            "oversized newest log should be shortened in place, got {} bytes",
            newest_bytes.len()
        );
        assert!(newest_bytes.ends_with(b"TAIL_MARKER_KEPT\n"));
        // Newest (~2 MiB) + 4 older 3.5 MiB logs (~16 MiB) fit; oldest 2 must be deleted.
        assert!(!older[0].exists());
        assert!(!older[1].exists());
        assert!(older[5].is_file());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn rime_logs_are_written_under_dedicated_keytao_dir() {
        let root = Path::new("/tmp/keytao");
        assert_eq!(rime_log_dir(root), Path::new("/tmp/keytao/log"));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn staged_deploy_detects_user_own_gram_and_patches_sibling_neutral_grammar() {
        const CHILD_ENV: &str = "KEYTAO_OWN_GRAM_STAGE_CHILD";
        if std::env::var_os(CHILD_ENV).is_some() {
            let suffix = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let base = std::env::temp_dir().join(format!("keytao-own-gram-stage-{suffix}"));
            let root = base.join("user");
            let runtime_dir = root.join("runtime/local-own");
            let store_files = root.join("scheme-packages/local/local-own/files");
            std::fs::create_dir_all(&runtime_dir).unwrap();
            std::fs::create_dir_all(&store_files).unwrap();
            std::fs::write(
                root.join("runtime/.keytao-migration.json"),
                br#"{"version":1,"runtime_package":"local-own"}"#,
            )
            .unwrap();
            std::fs::write(
                root.join("scheme-packages/active-manifest.json"),
                br#"{"active_package":"local-own","runtime_migration_version":1}"#,
            )
            .unwrap();
            std::fs::write(runtime_dir.join("my-own.gram"), b"USER-OWN-GRAM-BYTES").unwrap();
            let write_common = |dir: &Path| {
                std::fs::write(
                    dir.join("default.yaml"),
                    "config_version: '1'\nschema_list:\n  - schema: demo\n  - schema: sibling\n",
                )
                .unwrap();
                std::fs::write(
                    dir.join("default.custom.yaml"),
                    "patch:\n  schema_list:\n    - schema: demo\n    - schema: sibling\n",
                )
                .unwrap();
                std::fs::write(
                    dir.join("demo.schema.yaml"),
                    "schema:\n  schema_id: demo\n  name: Demo\n  version: '1'\n\
engine:\n  processors: [speller, selector, express_editor]\n  \
segmentors: [abc_segmentor, fallback_segmentor]\n  translators: [script_translator]\n\
speller:\n  alphabet: ab\n\
translator:\n  dictionary: demo\n  prism: demo\n  enable_user_dict: false\n",
                )
                .unwrap();
                std::fs::write(
                    dir.join("sibling.schema.yaml"),
                    "schema:\n  schema_id: sibling\n  name: Sibling\n  version: '1'\n\
engine:\n  processors: [speller, selector, express_editor]\n  \
segmentors: [abc_segmentor, fallback_segmentor]\n  translators: [table_translator]\n\
speller:\n  alphabet: ab\n\
translator:\n  dictionary: demo\n  enable_user_dict: false\n",
                )
                .unwrap();
                std::fs::write(
                    dir.join("demo.dict.yaml"),
                    "---\nname: demo\nversion: '1'\nsort: by_weight\nuse_preset_vocabulary: false\n...\n甲\ta\t100\n乙\tb\t100\n",
                )
                .unwrap();
            };
            write_common(&store_files);
            write_common(&runtime_dir);
            std::fs::write(
                runtime_dir.join("demo.custom.yaml"),
                "patch:\n  grammar/language: my-own\n",
            )
            .unwrap();

            let target = crate::isolated_deploy::PackageDeployTarget {
                package_key: "local-own".into(),
                package_name: "LocalOwn".into(),
                materialize_error: None,
                staged_inputs: None,
            };
            crate::isolated_deploy::deploy_packages(&root, &root, None, &[target], |_| {})
                .expect("staged deploy_packages");

            assert!(crate::grammar::wanxiang_grammar_enabled(&root));
            let sibling_compiled: serde_yaml::Value = serde_yaml::from_slice(
                &std::fs::read(runtime_dir.join("build/sibling.schema.yaml")).unwrap(),
            )
            .unwrap();
            let penalty = sibling_compiled["grammar"]["non_collocation_penalty"].as_f64();
            let _ = std::fs::remove_dir_all(&base);
            assert_eq!(
                penalty,
                Some(crate::grammar::NEUTRAL_GRAMMAR_PENALTY),
                "staged deploy must see runtime/local-own/my-own.gram and patch neutral grammar on sibling"
            );
            return;
        }

        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "grammar::tests::staged_deploy_detects_user_own_gram_and_patches_sibling_neutral_grammar",
                "--nocapture",
            ])
            .env(CHILD_ENV, "1")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "child failed:\n{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
    }

    #[test]
    fn prune_rime_logs_leaves_recently_modified_open_writer_log_untouched() {
        use std::io::Write;
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-rime-log-active-{suffix}"));
        let log_dir = dir.join("log");
        std::fs::create_dir_all(&log_dir).unwrap();
        let newest = log_dir.join("rime.keytao.20261230.active.INFO.log");

        let mut active_writer = std::fs::File::create(&newest).unwrap();
        let line = b"I20261230 12:00:00.000000 keytao log entry 0123456789abcdef\n";
        let mut written = 0usize;
        while written < 4 * 1024 * 1024 + 64 * 1024 {
            active_writer.write_all(line).unwrap();
            written += line.len();
        }
        active_writer.flush().unwrap();

        // Modified just now (within the 1-hour grace period): must be left untouched.
        crate::prune_rime_logs_for_root(&dir);

        let after_line = b"I20261230 12:00:01.000000 after prune\n";
        active_writer.write_all(after_line).unwrap();
        active_writer.flush().unwrap();
        drop(active_writer);

        let bytes = std::fs::read(&newest).unwrap();
        assert!(!bytes.contains(&0u8), "open writer log must never contain a NUL hole");
        assert!(bytes.starts_with(line));
        assert!(bytes.ends_with(after_line));
        assert_eq!(bytes.len(), written + after_line.len());

        // Once the file has been inactive for > 1 hour, pruning shortens it cleanly.
        std::fs::File::options()
            .write(true)
            .open(&newest)
            .unwrap()
            .set_modified(SystemTime::now() - std::time::Duration::from_secs(2 * 60 * 60))
            .unwrap();
        crate::prune_rime_logs_for_root(&dir);
        let shortened = std::fs::read(&newest).unwrap();
        assert!(!shortened.contains(&0u8));
        assert!((shortened.len() as u64) <= MAX_RIME_LOG_FILE_BYTES / 2);
        assert!(shortened.ends_with(after_line));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
