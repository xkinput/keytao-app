//! Shared Rime `.gram` language model catalog and per-package selection.

use std::{
    collections::BTreeMap,
    fs,
    io,
    path::{Path, PathBuf},
    sync::Arc,
};

use keytao_core::runtime_log::AppOperation;
use serde::Serialize;

use crate::{
    Core, CoreError, CoreEvent,
    events::InstallProgress,
    scheme_host::SchemeHost,
    wanxiang::{self, GrammarModel, InstallReceipt},
};

mod parameters;
mod imported;
pub use imported::{ImportedModelDefaults, imported_model_defaults};
pub(crate) use imported::imported_override_language;
pub use parameters::{ModelParameter, ModelParameters, SchemaModelParameters};
pub(crate) use parameters::managed_patch_for_schema;
#[cfg(test)]
pub(crate) use parameters::managed_patch_for;

pub const WANXIANG_HANS_ID: &str = "wanxiang-lts-zh-hans";
pub(crate) const IMPORTED_MODEL_OFF: &str = "@off";
const IMPORTED_MODEL_DEFAULT: &str = "@default";
pub const WANXIANG_HANT_ID: &str = "wanxiang-lts-zh-hant";
pub const OCTAGRAM_HANS_ID: &str = "zh-hans-t-essay-bgw";
pub const OCTAGRAM_HANT_ID: &str = "zh-hant-t-essay-bgw";
pub const MODELS_DIR: &str = "models";
const GRAM_HEADER_SIZE: usize = 44;
const GRAM_FORMAT_PREFIX: &[u8] = b"Rime::Grammar/";
const MAX_SAFETENSORS_HEADER_BYTES: u64 = 16 * 1024 * 1024;
const PENDING_DELETES_FILE: &str = "models/.keytao-pending-deletes.json";

/// Validates the on-disk structure of a `.gram` (Rime::Grammar / Octagram) or
/// `.safetensors` (Metasequoia reranker) file by reading only its header and
/// checking that the file length covers the declared payload.
pub(crate) fn is_model_file_intact(path: &Path) -> bool {
    let Ok(meta) = fs::symlink_metadata(path) else {
        return false;
    };
    if crate::package_fs::is_link(&meta) || !meta.is_file() {
        return false;
    }
    let file_len = meta.len();
    if file_len == 0 || file_len > wanxiang::MAX_GRAMMAR_BYTES {
        return false;
    }
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or_default();
    if ext.eq_ignore_ascii_case("gram") {
        gram_file_intact(path, file_len)
    } else if ext.eq_ignore_ascii_case("safetensors") {
        safetensors_file_intact(path, file_len)
    } else {
        false
    }
}

fn gram_file_intact(path: &Path, file_len: u64) -> bool {
    if file_len < GRAM_HEADER_SIZE as u64 {
        return false;
    }
    let Ok(mut file) = fs::File::open(path) else {
        return false;
    };
    let mut header = [0u8; GRAM_HEADER_SIZE];
    if io::Read::read_exact(&mut file, &mut header).is_err() {
        return false;
    }
    let format = &header[..32];
    let Some(nul) = format.iter().position(|&b| b == 0) else {
        return false;
    };
    if !format[..nul].starts_with(GRAM_FORMAT_PREFIX)
        || nul <= GRAM_FORMAT_PREFIX.len()
        || !format[GRAM_FORMAT_PREFIX.len()..nul]
            .iter()
            .all(|&b| (0x21..=0x7E).contains(&b))
    {
        return false;
    }
    // Bytes 32..36 hold `db_checksum` (u32, unused/0 in librime-octagram).
    let double_array_size = u32::from_le_bytes(header[36..40].try_into().unwrap());
    if double_array_size == 0 {
        return false;
    }
    // `OffsetPtr<char> double_array` sits at offset 40 and is relative to byte 40.
    let offset = i32::from_le_bytes(header[40..44].try_into().unwrap());
    if offset < 4 {
        return false;
    }
    let Some(array_start) = 40u64.checked_add(offset as u64) else {
        return false;
    };
    let Some(array_bytes) = u64::from(double_array_size).checked_mul(4) else {
        return false;
    };
    let Some(required_len) = array_start.checked_add(array_bytes) else {
        return false;
    };
    file_len >= required_len
}

fn safetensors_file_intact(path: &Path, file_len: u64) -> bool {
    if file_len < 8 {
        return false;
    }
    let Ok(mut file) = fs::File::open(path) else {
        return false;
    };
    let mut len_bytes = [0u8; 8];
    if io::Read::read_exact(&mut file, &mut len_bytes).is_err() {
        return false;
    }
    let header_len = u64::from_le_bytes(len_bytes);
    if header_len < 2 || header_len > MAX_SAFETENSORS_HEADER_BYTES {
        return false;
    }
    let Some(data_start) = 8u64.checked_add(header_len) else {
        return false;
    };
    if data_start > file_len {
        return false;
    }
    let mut header_buf = vec![0u8; header_len as usize];
    if io::Read::read_exact(&mut file, &mut header_buf).is_err() {
        return false;
    }
    let Ok(serde_json::Value::Object(map)) =
        serde_json::from_slice::<serde_json::Value>(&header_buf)
    else {
        return false;
    };
    let mut max_end = 0u64;
    let mut tensor_count = 0usize;
    for (key, value) in map {
        if key == "__metadata__" {
            if !value.is_object() {
                return false;
            }
            continue;
        }
        let Some(entry) = value.as_object() else {
            return false;
        };
        if !entry
            .get("dtype")
            .and_then(serde_json::Value::as_str)
            .is_some_and(|s| !s.is_empty())
        {
            return false;
        }
        if !entry
            .get("shape")
            .and_then(serde_json::Value::as_array)
            .is_some_and(|dims| dims.iter().all(|d| d.as_u64().is_some()))
        {
            return false;
        }
        let Some(offsets) = entry
            .get("data_offsets")
            .and_then(serde_json::Value::as_array)
        else {
            return false;
        };
        if offsets.len() != 2 {
            return false;
        }
        let (Some(start), Some(end)) = (offsets[0].as_u64(), offsets[1].as_u64()) else {
            return false;
        };
        if start > end {
            return false;
        }
        max_end = max_end.max(end);
        tensor_count += 1;
    }
    if tensor_count == 0 {
        return false;
    }
    let Some(required_len) = data_start.checked_add(max_end) else {
        return false;
    };
    file_len >= required_len
}

#[cfg(test)]
pub(crate) fn valid_test_gram_bytes(payload: &[u8]) -> Vec<u8> {
    let padded_len = payload.len().max(4).div_ceil(4) * 4;
    let units = (padded_len / 4) as u32;
    let mut bytes = Vec::with_capacity(GRAM_HEADER_SIZE + padded_len);
    let mut format = [0u8; 32];
    let tag = b"Rime::Grammar/1.0";
    format[..tag.len()].copy_from_slice(tag);
    bytes.extend_from_slice(&format);
    bytes.extend_from_slice(&0u32.to_le_bytes());
    bytes.extend_from_slice(&units.to_le_bytes());
    bytes.extend_from_slice(&4i32.to_le_bytes());
    bytes.extend_from_slice(payload);
    bytes.resize(GRAM_HEADER_SIZE + padded_len, 0);
    bytes
}

#[cfg(test)]
pub(crate) fn write_valid_sparse_test_gram(path: &Path, total_size: u64) {
    assert!(total_size >= (GRAM_HEADER_SIZE + 4) as u64);
    assert_eq!((total_size - GRAM_HEADER_SIZE as u64) % 4, 0);
    let units = ((total_size - GRAM_HEADER_SIZE as u64) / 4) as u32;
    let mut header = [0u8; GRAM_HEADER_SIZE];
    let tag = b"Rime::Grammar/1.0";
    header[..tag.len()].copy_from_slice(tag);
    header[36..40].copy_from_slice(&units.to_le_bytes());
    header[40..44].copy_from_slice(&4i32.to_le_bytes());
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).unwrap();
    }
    let mut file = fs::File::create(path).unwrap();
    io::Write::write_all(&mut file, &header).unwrap();
    file.set_len(total_size).unwrap();
}

#[cfg(test)]
pub(crate) fn valid_test_safetensors_bytes(payload: &[u8]) -> Vec<u8> {
    let header = format!(
        r#"{{"w":{{"dtype":"U8","shape":[{}],"data_offsets":[0,{}]}}}}"#,
        payload.len(),
        payload.len()
    );
    let mut bytes = Vec::with_capacity(8 + header.len() + payload.len());
    bytes.extend_from_slice(&(header.len() as u64).to_le_bytes());
    bytes.extend_from_slice(header.as_bytes());
    bytes.extend_from_slice(payload);
    bytes
}
#[cfg(test)]
pub(crate) static SIMULATE_MODEL_IN_USE: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);
#[cfg(test)]
pub(crate) static SIMULATE_OUTDATED_DESKTOP_IME: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// On Linux, `.deb`/`.rpm` package upgrades replace `/usr/lib/KeyTao/keytao-ime`
/// on disk without restarting the running daemon (which self-execs on a 30 s
/// idle poll in `hot_update.rs`). While an outdated Linux daemon is still
/// running, hold back `../../models/<id>` paths so an `alpha.4` daemon does not
/// reject `..` in `valid_grammar_language()`.
/// Windows replaces `keytao-windows-ime-server.exe` before deploy and macOS
/// kills `KeyTaoIME` in `.pkg` `postinstall`, so they never need hold-back.
pub(crate) fn hold_back_relative_model_paths() -> bool {
    #[cfg(test)]
    if SIMULATE_OUTDATED_DESKTOP_IME.load(std::sync::atomic::Ordering::SeqCst) {
        return true;
    }
    #[cfg(target_os = "linux")]
    {
        crate::ime_status::linux::outdated_ime_running()
    }
    #[cfg(not(target_os = "linux"))]
    {
        false
    }
}

pub(crate) fn deployed_grammar_language(
    package_key: &str,
    model_id: &str,
    imported_package: bool,
) -> String {
    if hold_back_relative_model_paths() {
        if imported_package {
            imported_override_language(model_id)
        } else {
            model_id.to_owned()
        }
    } else if package_key.is_empty() {
        model_id.to_owned()
    } else {
        managed_grammar_language(package_key, model_id)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
struct PendingDeleteEntry {
    path: String,
    volume: u64,
    index: u64,
    size: u64,
    mtime_secs: i64,
    mtime_nanos: u32,
}

fn is_known_model_store_path(rel: &str) -> bool {
    CATALOG
        .iter()
        .chain(RERANKERS.iter().map(|release| &release.spec))
        .any(|spec| store_relative_path(spec.file_name) == rel)
}

fn load_pending_deletes(root: &Path) -> Result<Vec<PendingDeleteEntry>, ()> {
    let Ok(path) = wanxiang::safe_target(root, PENDING_DELETES_FILE) else {
        return Ok(Vec::new());
    };
    let bytes = match fs::read(&path) {
        Ok(bytes) => bytes,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(_) => return Err(()),
    };
    serde_json::from_slice(&bytes).map_err(|_| ())
}

fn read_pending_deletes(root: &Path) -> Vec<PendingDeleteEntry> {
    load_pending_deletes(root).unwrap_or_default()
}

fn write_pending_deletes(root: &Path, entries: &[PendingDeleteEntry]) {
    let Ok(path) = wanxiang::safe_target(root, PENDING_DELETES_FILE) else {
        return;
    };
    if entries.is_empty() {
        let _ = fs::remove_file(&path);
        return;
    }
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    if let Ok(bytes) = serde_json::to_vec_pretty(entries) {
        let _ = crate::scheme_files::write_file_atomic(&path, &bytes);
    }
}

fn pending_entry_matches(entry: &PendingDeleteEntry, rel: &str, stat: (wanxiang::FileIdentity, u64, (i64, u32))) -> bool {
    let (id, size, (mtime_secs, mtime_nanos)) = stat;
    is_known_model_store_path(&entry.path)
        && entry.path == rel
        && entry.volume == id.volume
        && entry.index == id.index
        && entry.size == size
        && entry.mtime_secs == mtime_secs
        && entry.mtime_nanos == mtime_nanos
}

pub(crate) fn is_pending_delete(root: &Path, path: &Path) -> bool {
    let entries = read_pending_deletes(root);
    if entries.is_empty() {
        return false;
    }
    let Ok(rel) = path.strip_prefix(root) else {
        return false;
    };
    let rel = rel.to_string_lossy().replace('\\', "/");
    if !is_known_model_store_path(&rel) {
        return false;
    }
    let Some(stat) = wanxiang::file_stat_identity(path) else {
        return false;
    };
    entries.iter().any(|e| pending_entry_matches(e, &rel, stat))
}

fn clear_pending_delete(root: &Path, rel_path: &str) {
    let mut entries = read_pending_deletes(root);
    let before = entries.len();
    entries.retain(|e| e.path != rel_path);
    if entries.len() != before {
        write_pending_deletes(root, &entries);
    }
}

fn record_pending_delete(
    root: &Path,
    path: &Path,
    stat: (wanxiang::FileIdentity, u64, (i64, u32)),
) {
    let Ok(rel) = path.strip_prefix(root) else {
        return;
    };
    let rel = rel.to_string_lossy().replace('\\', "/");
    if !is_known_model_store_path(&rel) {
        return;
    }
    let (id, size, (mtime_secs, mtime_nanos)) = stat;
    let entry = PendingDeleteEntry {
        path: rel,
        volume: id.volume,
        index: id.index,
        size,
        mtime_secs,
        mtime_nanos,
    };
    let mut entries = read_pending_deletes(root);
    if !entries.contains(&entry) {
        entries.push(entry);
        write_pending_deletes(root, &entries);
    }
}

fn remove_file_or_defer_in_use(
    root: &Path,
    path: &Path,
    expected_id: wanxiang::FileIdentity,
) -> Result<(), String> {
    let Some(stat) = wanxiang::file_stat_identity(path) else {
        return Ok(());
    };
    if stat.0 != expected_id {
        return Ok(());
    }
    #[cfg(test)]
    let simulated_lock = SIMULATE_MODEL_IN_USE.load(std::sync::atomic::Ordering::SeqCst);
    #[cfg(not(test))]
    let simulated_lock = false;
    let remove_res = if simulated_lock {
        Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "simulated model file in use",
        ))
    } else {
        fs::remove_file(path)
    };
    match remove_res {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(err) if simulated_lock || crate::package_fs::windows_access_error(&err) => {
            record_pending_delete(root, path, stat);
            Ok(())
        }
        Err(err) => Err(format!("删除语法模型失败：{err}")),
    }
}

/// Retries deferred model deletions (e.g. Windows files previously held open by the IME).
/// Strictly verifies `(path, volume, index, size, mtime)` and known `models/<file>` path
/// before unlinking. Non-matching entries are dropped while keeping the file; a damaged
/// pending-deletes file is removed.
pub(crate) fn retry_pending_model_deletes(root: &Path) {
    let entries = match load_pending_deletes(root) {
        Ok(entries) if entries.is_empty() => return,
        Ok(entries) => entries,
        Err(()) => {
            if let Ok(path) = wanxiang::safe_target(root, PENDING_DELETES_FILE) {
                let _ = fs::remove_file(&path);
            }
            return;
        }
    };
    #[cfg(test)]
    let simulated_lock = SIMULATE_MODEL_IN_USE.load(std::sync::atomic::Ordering::SeqCst);
    #[cfg(not(test))]
    let simulated_lock = false;

    let mut remaining = Vec::new();
    for entry in entries {
        if !is_known_model_store_path(&entry.path) {
            continue;
        }
        let Ok(full) = wanxiang::safe_target(root, &entry.path) else {
            continue;
        };
        let Some(stat) = wanxiang::file_stat_identity(&full) else {
            continue;
        };
        if !pending_entry_matches(&entry, &entry.path, stat) {
            continue;
        }
        if simulated_lock {
            remaining.push(entry);
            continue;
        }
        match fs::remove_file(&full) {
            Ok(()) => {}
            Err(err) if err.kind() == io::ErrorKind::NotFound => {}
            Err(_) => remaining.push(entry),
        }
    }
    write_pending_deletes(root, &remaining);
}

/// Collect exact KeyTao-managed locations where a hard link of `models/<file>` could exist:
/// depth 0 of `runtime/<key>/` and `runtime/builtin/<key>/`, plus KeyTao-created backup
/// locations (`migrations/uninstalled/<key>/...` and `migrations/repair-*/runtime/...`).
/// Never walks arbitrary user directories or matches by content hash.
fn exact_managed_model_alias_paths(root: &Path, spec: &GrammarModelSpec) -> Vec<PathBuf> {
    let mut names = vec![spec.file_name.to_owned()];
    if let Some(release) = reranker_release(spec.id) {
        names.push(release.runtime_file.to_owned());
    } else {
        names.push(format!("{}.gram", imported_override_language(spec.id)));
    }
    let mut paths = Vec::new();
    for dir in runtime_dirs_under(root) {
        for name in &names {
            paths.push(dir.join(name));
        }
    }
    let migrations = root.join("migrations");
    if fs::symlink_metadata(&migrations)
        .is_ok_and(|m| m.is_dir() && !crate::package_fs::is_link(&m))
    {
        // 1. migrations/uninstalled/<key>/<name> and migrations/uninstalled/<key>/<origin>/<name>
        let uninstalled = migrations.join("uninstalled");
        if fs::symlink_metadata(&uninstalled)
            .is_ok_and(|m| m.is_dir() && !crate::package_fs::is_link(&m))
            && let Ok(pkgs) = fs::read_dir(&uninstalled)
        {
            for pkg in pkgs.flatten() {
                let pkg_dir = pkg.path();
                if !fs::symlink_metadata(&pkg_dir)
                    .is_ok_and(|m| m.is_dir() && !crate::package_fs::is_link(&m))
                {
                    continue;
                }
                for name in &names {
                    paths.push(pkg_dir.join(name));
                }
                if let Ok(sub) = fs::read_dir(&pkg_dir) {
                    for origin in sub.flatten() {
                        let origin_dir = origin.path();
                        if fs::symlink_metadata(&origin_dir)
                            .is_ok_and(|m| m.is_dir() && !crate::package_fs::is_link(&m))
                        {
                            for name in &names {
                                paths.push(origin_dir.join(name));
                            }
                        }
                    }
                }
            }
        }
        // 2. migrations/repair-*/runtime/<key>/<name> and runtime/builtin/<key>/<name>
        if let Ok(entries) = fs::read_dir(&migrations) {
            for entry in entries.flatten() {
                if !entry.file_name().to_string_lossy().starts_with("repair-") {
                    continue;
                }
                let repair_dir = entry.path();
                if !fs::symlink_metadata(&repair_dir)
                    .is_ok_and(|m| m.is_dir() && !crate::package_fs::is_link(&m))
                {
                    continue;
                }
                for rt_dir in runtime_dirs_under(&repair_dir) {
                    for name in &names {
                        paths.push(rt_dir.join(name));
                    }
                }
            }
        }
    }
    paths
}
pub use keytao_core::library_usage::{RERANKER_25M_ID, RERANKER_ID};
// Native ime_lm filters default to sentence-model.safetensors. Only schemas
// selected in KeyTao should resolve the downloaded weights.
pub(crate) const RERANKER_RUNTIME_FILE: &str = keytao_core::MANAGED_SENTENCE_MODEL_FILE;
pub(crate) const RERANKER_MAX_SENTENCES: i32 = 9;

pub(crate) fn store_relative_path(file_name: &str) -> String {
    format!("{MODELS_DIR}/{file_name}")
}

/// Relative prefix from an isolated package runtime directory (`runtime/<key>` or
/// `runtime/builtin/<key>`) to `<control_root>/models/`.
pub(crate) fn models_relative_prefix(package_key: &str) -> &'static str {
    if package_key.starts_with("builtin/") {
        "../../../models/"
    } else {
        "../../models/"
    }
}

/// Relative `grammar/language` value for a KeyTao-managed `.gram` model in `models/`.
pub(crate) fn managed_grammar_language(package_key: &str, model_id: &str) -> String {
    format!("{}{model_id}", models_relative_prefix(package_key))
}

/// Relative `ime_lm_filter/model` value for a KeyTao-managed `.safetensors` reranker in `models/`.
pub(crate) fn managed_reranker_model_path(package_key: &str, model_id: &str) -> Option<String> {
    let spec = reranker_spec(model_id)?;
    Some(format!(
        "{}{}",
        models_relative_prefix(package_key),
        spec.file_name
    ))
}

fn runtime_dirs_under(root: &Path) -> Vec<PathBuf> {
    let runtime_root = root.join("runtime");
    let Ok(meta) = fs::symlink_metadata(&runtime_root) else {
        return Vec::new();
    };
    if crate::package_fs::is_link(&meta) || !meta.is_dir() {
        return Vec::new();
    }
    let mut dirs = Vec::new();
    let Ok(entries) = fs::read_dir(&runtime_root) else {
        return dirs;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if crate::package_fs::is_link(&meta) || !meta.is_dir() {
            continue;
        }
        if entry.file_name() == "builtin" {
            if let Ok(sub) = fs::read_dir(&path) {
                for sub_entry in sub.flatten() {
                    let sub_path = sub_entry.path();
                    if fs::symlink_metadata(&sub_path)
                        .is_ok_and(|m| m.is_dir() && !crate::package_fs::is_link(&m))
                    {
                        dirs.push(sub_path);
                    }
                }
            }
        } else {
            dirs.push(path);
        }
    }
    dirs
}

fn is_local_dir_path(dir: &Path) -> bool {
    dir.components().any(|c| {
        c.as_os_str()
            .to_str()
            .is_some_and(|s| crate::scheme::is_local_scheme_key(s) || s.starts_with("repair-local-"))
    })
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum ModelStoreStatus {
    Stored(PathBuf),
    /// Not enough space to copy `runtime/<key>/<file>` into `models/`; keep the
    /// bare name and the runtime file for this deploy and retry next deploy.
    HeldBackInRuntime(String),
    Unavailable,
}

/// If `models/<file>` is missing and an older installation left the sole copy at
/// depth 0 of a runtime directory, hard-link or copy it into `models/`. Never
/// renames out of a live `runtime/<key>/` (neither own nor foreign); rename is
/// allowed only for committed backups and legacy root files. On insufficient
/// disk space (`verify_disk_space` or `ENOSPC`), returns `HeldBackInRuntime` so
/// the deploy keeps the bare name and runtime file without failing.
pub(crate) fn ensure_model_in_store(
    root: &Path,
    spec: &GrammarModelSpec,
    runtime_hint: Option<&Path>,
) -> ModelStoreStatus {
    ensure_model_in_store_inner(root, spec, runtime_hint, false)
}

fn ensure_model_in_store_inner(
    root: &Path,
    spec: &GrammarModelSpec,
    runtime_hint: Option<&Path>,
    hint_is_backup: bool,
) -> ModelStoreStatus {
    let Ok(stored) = wanxiang::safe_target(root, &store_relative_path(spec.file_name)) else {
        return ModelStoreStatus::Unavailable;
    };
    if is_pending_delete(root, &stored) {
        return ModelStoreStatus::Unavailable;
    }
    if let Ok(meta) = fs::symlink_metadata(&stored)
        && meta.is_file()
        && !crate::package_fs::is_link(&meta)
    {
        return if is_model_file_intact(&stored) {
            ModelStoreStatus::Stored(stored)
        } else {
            ModelStoreStatus::Unavailable
        };
    }
    let is_reranker = reranker_spec(spec.id).is_some();
    if !is_reranker {
        migrate_legacy_root_model(root, spec.file_name, spec.manifest_file);
        if !is_pending_delete(root, &stored) && is_model_file_intact(&stored) {
            return ModelStoreStatus::Stored(stored);
        }
    }
    let manifest = read_model_manifest(root, spec).ok().flatten();
    let private_name = if let Some(release) = reranker_release(spec.id) {
        release.runtime_file.to_owned()
    } else {
        format!("{}.gram", imported_override_language(spec.id))
    };
    let mut search_dirs = Vec::new();
    if let Some(hint) = runtime_hint {
        search_dirs.push((hint.to_path_buf(), true));
    }
    for dir in runtime_dirs_under(root) {
        if !search_dirs.iter().any(|(d, _)| d == &dir) {
            search_dirs.push((dir, false));
        }
    }
    for (dir, is_hint) in search_dirs {
        let is_local = is_local_dir_path(&dir);
        let candidate_names: &[&str] = if is_local {
            &[private_name.as_str()]
        } else {
            &[spec.file_name, private_name.as_str()]
        };
        for &name in candidate_names {
            let candidate = dir.join(name);
            let Ok(meta) = fs::symlink_metadata(&candidate) else {
                continue;
            };
            if crate::package_fs::is_link(&meta) || !meta.is_file() || meta.len() == 0 {
                continue;
            }
            if !is_model_file_intact(&candidate) {
                continue;
            }
            let verified = if is_reranker {
                verified_reranker_for(spec.id, &candidate)
            } else if let Some(model) = manifest.as_ref() {
                meta.len() == model.size
                    && (model.matches_stat(&candidate)
                        || wanxiang::fingerprint(&candidate)
                            .is_ok_and(|(sha, _)| sha == model.sha256))
            } else {
                false
            };
            if !verified {
                continue;
            }
            // Rename is allowed strictly for committed backups, never out of a live runtime.
            let allow_rename = is_hint && hint_is_backup;
            match wanxiang::move_or_copy_into_store(&candidate, &stored, allow_rename) {
                Ok(_) if is_model_file_intact(&stored) => {
                    return ModelStoreStatus::Stored(stored);
                }
                Err(wanxiang::StoreCopyError::NoSpace(_)) if is_hint && !hint_is_backup => {
                    return ModelStoreStatus::HeldBackInRuntime(name.to_owned());
                }
                _ => {}
            }
        }
    }
    ModelStoreStatus::Unavailable
}

fn compiled_bare_model_references(staging_dir: &Path) -> std::collections::BTreeSet<String> {
    let mut used = std::collections::BTreeSet::new();
    let Ok(entries) = fs::read_dir(staging_dir) else {
        return used;
    };
    for entry in entries.flatten() {
        let Ok(file_type) = entry.file_type() else {
            continue;
        };
        if !file_type.is_file() {
            continue;
        }
        let name = entry.file_name();
        if !name.to_string_lossy().ends_with(".schema.yaml") {
            continue;
        }
        let Ok(bytes) = fs::read(entry.path()) else {
            continue;
        };
        let Ok(doc) = serde_yaml::from_slice::<serde_yaml::Value>(&bytes) else {
            continue;
        };
        if let Some(lang) = doc["grammar"]["language"].as_str()
            && !lang.is_empty()
            && keytao_core::managed_models_relative_target(lang).is_none()
        {
            used.insert(format!("{lang}.gram"));
        }
        if let Some(filters) = doc["engine"]["filters"].as_sequence() {
            for filter in filters.iter().filter_map(|v| v.as_str()) {
                let (class, namespace) = filter.split_once('@').unwrap_or((filter, "filter"));
                if class != "ime_lm_filter" {
                    continue;
                }
                let configured = namespace
                    .split('/')
                    .try_fold(&doc, |node, k| node.get(k))
                    .and_then(|node| node["model"].as_str())
                    .unwrap_or(RERANKER.file_name);
                if keytao_core::managed_models_relative_target(configured).is_none() {
                    used.insert(configured.to_owned());
                }
            }
        }
    }
    used
}

fn package_owns_top_level_file(core: &Core, key: &str, file_name: &str) -> bool {
    if key.starts_with("builtin/") {
        return false;
    }
    let store = crate::package_store::PackageStore::new(core);
    let path = if crate::addon_store::IDS.contains(&key) {
        store.checked_addon_path(key)
    } else {
        store.checked_package_path(key)
    };
    let Ok(pkg_dir) = path else {
        return false;
    };
    pkg_dir
        .join("files")
        .join(file_name)
        .try_exists()
        .unwrap_or(false)
}

/// Strip KeyTao-owned managed model files at depth 0 of a committed backup directory
/// (e.g. `migrations/uninstalled/<key>`, `migrations/repair-.../runtime/<key>`, or
/// `migrations/<version>`). Must ONLY be called AFTER the operation has committed.
/// Never removes `spec.file_name` by content hash — only removes KeyTao's private
/// `.keytao-shared-*` / `.keytao-sentence-model*.safetensors` alias or a file with
/// the exact `file_identity` of `models/<file>`. Ensures `models/<file>` holds a
/// copy first so the last copy is never deleted, and never removes symlinks.
pub(crate) fn strip_managed_models_in_backup(root: &Path, backup_dir: &Path) {
    if !fs::symlink_metadata(backup_dir)
        .is_ok_and(|m| m.is_dir() && !crate::package_fs::is_link(&m))
    {
        return;
    }
    for spec in CATALOG
        .iter()
        .chain(RERANKERS.iter().map(|release| &release.spec))
    {
        let is_reranker = reranker_spec(spec.id).is_some();
        let private_name = if let Some(release) = reranker_release(spec.id) {
            release.runtime_file.to_owned()
        } else {
            format!("{}.gram", imported_override_language(spec.id))
        };
        let manifest = read_model_manifest(root, spec).ok().flatten();
        for (name, is_private_alias) in [(spec.file_name, false), (private_name.as_str(), true)] {
            let target = backup_dir.join(name);
            let Ok(meta) = fs::symlink_metadata(&target) else {
                continue;
            };
            if crate::package_fs::is_link(&meta) || !meta.is_file() {
                continue;
            }
            // Rescue to models/ first if models/<file> is absent; never delete the last copy.
            let ModelStoreStatus::Stored(stored) =
                ensure_model_in_store_inner(root, spec, Some(backup_dir), true)
            else {
                continue;
            };
            // On no-hardlink filesystems, ensure_model_in_store_inner may have renamed target into models/.
            if fs::symlink_metadata(&target).is_err() {
                continue;
            }
            let removable = wanxiang::same_file_identity(&target, &stored)
                || (is_private_alias
                    && if is_reranker {
                        verified_reranker_for(spec.id, &target)
                    } else {
                        manifest.as_ref().is_some_and(|m| {
                            meta.len() == m.size
                                && (m.matches_stat(&target)
                                    || wanxiang::fingerprint(&target)
                                        .is_ok_and(|(sha, _)| sha == m.sha256))
                        })
                    });
            if removable {
                let _ = fs::remove_file(&target);
            }
        }
    }
}

/// Remove legacy depth-0 KeyTao-placed model links/copies inside `runtime/<key>/`
/// strictly AFTER a deployment has been published. Never removes user-owned files,
/// files still referenced by the published build, or the sole copy of a model.
pub(crate) fn cleanup_legacy_runtime_models_after_deploy(core: &Core, root: &Path, key: &str) {
    if hold_back_relative_model_paths() {
        return;
    }
    let Some(runtime) = keytao_core::RuntimeDirs::isolated_user_data_dir(root, key) else {
        return;
    };
    if !fs::symlink_metadata(&runtime)
        .is_ok_and(|m| m.is_dir() && !crate::package_fs::is_link(&m))
    {
        return;
    }
    let shared = crate::deploy::deploy_shared_data_dir(core, root);
    let staging_dir = keytao_core::RuntimeDirs::for_package(root, &shared, key)
        .map(|dirs| dirs.staging_dir)
        .unwrap_or_else(|| runtime.join("build"));
    let still_referenced = compiled_bare_model_references(&staging_dir);
    let imported = crate::scheme::is_local_scheme_key(key);

    for spec in CATALOG
        .iter()
        .chain(RERANKERS.iter().map(|release| &release.spec))
    {
        let is_reranker = reranker_spec(spec.id).is_some();
        let private_name = if let Some(release) = reranker_release(spec.id) {
            release.runtime_file.to_owned()
        } else {
            format!("{}.gram", imported_override_language(spec.id))
        };
        let candidates = [(spec.file_name, false), (private_name.as_str(), true)];
        let manifest = read_model_manifest(root, spec).ok().flatten();

        for (name, is_private_alias) in candidates {
            if still_referenced.contains(name) {
                continue;
            }
            if !is_private_alias && package_owns_top_level_file(core, key, name) {
                continue;
            }
            let target = runtime.join(name);
            let Ok(meta) = fs::symlink_metadata(&target) else {
                continue;
            };
            if crate::package_fs::is_link(&meta) || !meta.is_file() {
                continue;
            }
            // Ensure `models/<file>` holds a copy before removing any runtime file.
            let ModelStoreStatus::Stored(stored) = ensure_model_in_store(root, spec, Some(&runtime))
            else {
                continue;
            };
            let same_identity = wanxiang::same_file_identity(&target, &stored);
            let removable = if same_identity {
                true
            } else if is_private_alias {
                if is_reranker {
                    verified_reranker_for(spec.id, &target)
                } else {
                    manifest.as_ref().is_some_and(|m| {
                        meta.len() == m.size
                            && (m.matches_stat(&target)
                                || wanxiang::fingerprint(&target)
                                    .is_ok_and(|(sha, _)| sha == m.sha256))
                    })
                }
            } else if !imported {
                if is_reranker {
                    verified_reranker_for(spec.id, &target)
                } else {
                    manifest.as_ref().is_some_and(|m| {
                        meta.len() == m.size
                            && (m.matches_stat(&target)
                                || wanxiang::fingerprint(&target)
                                    .is_ok_and(|(sha, _)| sha == m.sha256))
                    })
                }
            } else {
                false
            };
            if removable && let Some(target_id) = wanxiang::file_identity(&target) {
                let _ = remove_file_or_defer_in_use(root, &target, target_id);
            }
        }
    }
}

/// Migrates a legacy managed `.gram` placed directly under `root/` into `root/models/`
/// so Rime never sees unrequested `.gram` files at the control root.
pub(crate) fn migrate_legacy_root_model(root: &Path, file_name: &str, manifest_file: &str) {
    let Ok(legacy) = wanxiang::safe_target(root, file_name) else {
        return;
    };
    let Ok(manifest) = wanxiang::safe_target(root, manifest_file) else {
        return;
    };
    let Ok(stored) = wanxiang::safe_target(root, &store_relative_path(file_name)) else {
        return;
    };
    if !legacy.is_file() {
        return;
    }
    #[cfg(target_os = "android")]
    let Ok(_lease) = wanxiang::stage_lease(root) else {
        return;
    };
    let Some(owner) = fs::read(manifest).ok()
        .and_then(|bytes| serde_json::from_slice::<GrammarModel>(&bytes).ok())
    else { return };
    let Some(legacy_stat) = wanxiang::file_stat_identity(&legacy) else {
        return;
    };
    let matches_owner = |path: &Path| {
        fs::metadata(path).is_ok_and(|meta| meta.len() == owner.size)
            && wanxiang::fingerprint(path).is_ok_and(|(sha, _)| sha == owner.sha256)
    };
    if !matches_owner(&legacy) {
        return;
    }
    match wanxiang::move_or_copy_into_store(&legacy, &stored, true) {
        Ok(wanxiang::StorePlacement::Moved) => {}
        Ok(_) => {
            if wanxiang::file_stat_identity(&legacy) == Some(legacy_stat)
                && (wanxiang::same_file_identity(&legacy, &stored) || matches_owner(&stored))
            {
                let _ = fs::remove_file(&legacy);
            }
        }
        Err(_) => {}
    }
}

#[derive(Clone, Copy, Debug)]
pub struct GrammarModelSpec {
    pub id: &'static str,
    pub file_name: &'static str,
    pub manifest_file: &'static str,
    pub name: &'static str,
    pub short_name: &'static str,
    pub description: &'static str,
    pub repo_url: &'static str,
    pub default_size: u64,
    pub wanxiang_tuned: bool,
}

pub const CATALOG: &[GrammarModelSpec] = &[
    GrammarModelSpec {
        id: WANXIANG_HANS_ID,
        file_name: "wanxiang-lts-zh-hans.gram",
        manifest_file: ".keytao-wanxiang-grammar.json",
        name: "万象语法模型（简体）",
        short_name: "万象·简体",
        description: "简体大语料模型，整句与长句准确率高，适合万象、雾凇、白霜及各类双拼主力使用。",
        repo_url: "https://github.com/amzxyz/rime-wanxiang-data",
        default_size: 390_786_092,
        wanxiang_tuned: true,
    },
    GrammarModelSpec {
        id: WANXIANG_HANT_ID,
        file_name: "wanxiang-lts-zh-hant.gram",
        manifest_file: ".keytao-grammar-wanxiang-lts-zh-hant.json",
        name: "万象语法模型（繁体）",
        short_name: "万象·繁体",
        description: "万象同源繁体大语料模型，适合繁体拼音、注音、仓颉等繁体整句输入场景。",
        repo_url: "https://github.com/amzxyz/rime-wanxiang-data",
        default_size: 409_859_116,
        wanxiang_tuned: true,
    },
    GrammarModelSpec {
        id: OCTAGRAM_HANS_ID,
        file_name: "zh-hans-t-essay-bgw.gram",
        manifest_file: ".keytao-grammar-zh-hans-t-essay-bgw.json",
        name: "八股文·简体词级（Rime 官方）",
        short_name: "八股文·简体",
        description: "Rime 官方轻量简体词级模型，体积小、内存与流量占用低，适合移动端或轻量整句纠错。",
        repo_url: "https://github.com/lotem/rime-octagram-data",
        default_size: 40_925_228,
        wanxiang_tuned: false,
    },
    GrammarModelSpec {
        id: OCTAGRAM_HANT_ID,
        file_name: "zh-hant-t-essay-bgw.gram",
        manifest_file: ".keytao-grammar-zh-hant-t-essay-bgw.json",
        name: "八股文·繁体词级（Rime 官方）",
        short_name: "八股文·繁体",
        description: "Rime 官方轻量繁体词级模型，搭配朙月、地球拼音等繁体方案开箱即用。",
        repo_url: "https://github.com/lotem/rime-octagram-data",
        default_size: 41_415_724,
        wanxiang_tuned: false,
    },
];

pub const RERANKER: GrammarModelSpec = GrammarModelSpec {
    id: RERANKER_ID,
    file_name: "sentence-model.safetensors",
    manifest_file: "models/.keytao-metasequoia-4m.json",
    name: "水杉候选重排（4M）",
    short_name: "水杉 4M",
    description: "适合简体全拼、双拼整句。首选为自动组句时，根据上文在多个完整候选中择优。精确命中的词条保留原序。可与语法模型同时开启。",
    repo_url: "https://github.com/metasequoiaime/chinese-ime-lm",
    default_size: 4_486_280,
    wanxiang_tuned: false,
};

struct RerankerRelease {
    spec: GrammarModelSpec,
    runtime_file: &'static str,
    sha256: &'static str,
}

const RERANKERS: &[RerankerRelease] = &[
    RerankerRelease {
        spec: RERANKER,
        runtime_file: RERANKER_RUNTIME_FILE,
        sha256: "86ac529510cb3b4968a5e6ade83ec8080f5b34a0a681e75c362accbbd387d1c1",
    },
    RerankerRelease {
        spec: GrammarModelSpec {
            id: RERANKER_25M_ID,
            file_name: "sentence-model-25m.safetensors",
            manifest_file: "models/.keytao-metasequoia-25m.json",
            name: "水杉候选重排（25M）",
            short_name: "水杉 25M",
            repo_url: "https://huggingface.co/msime/pinyin-ime-reranker-25M",
            default_size: 25_480_184,
            ..RERANKER
        },
        runtime_file: keytao_core::MANAGED_SENTENCE_25M_MODEL_FILE,
        sha256: "0a6ecba69bf1d39c7eb49549c716477dd6c03fdf05757773e1f50435262fb469",
    },
];

fn reranker_release(id: &str) -> Option<&'static RerankerRelease> {
    RERANKERS.iter().find(|release| release.spec.id == id)
}

pub(crate) fn reranker_spec(id: &str) -> Option<&'static GrammarModelSpec> {
    reranker_release(id).map(|release| &release.spec)
}

#[cfg(test)]
pub(crate) fn reranker_runtime_file(id: &str) -> Option<&'static str> {
    reranker_release(id).map(|release| release.runtime_file)
}

pub fn find_spec(id: &str) -> Option<&'static GrammarModelSpec> {
    CATALOG.iter().find(|spec| spec.id == id)
}

#[derive(Debug, Serialize)]
pub struct GrammarModelItem {
    pub id: String,
    pub name: String,
    pub short_name: String,
    pub description: String,
    pub repo_url: String,
    pub installed: bool,
    #[serde(default)]
    pub damaged: bool,
    pub version: String,
    pub size: u64,
    pub parameters: Vec<ModelParameter>,
}

#[derive(Debug, Serialize)]
pub struct GrammarModelsOverview {
    pub available: bool,
    pub models: Vec<GrammarModelItem>,
    pub package_models: BTreeMap<String, String>,
    pub reranker_packages: std::collections::BTreeSet<String>,
    pub schema_models: BTreeMap<String, BTreeMap<String, String>>,
    pub reranker_schemas: BTreeMap<String, std::collections::BTreeSet<String>>,
    pub reranker_models: BTreeMap<String, BTreeMap<String, String>>,
    pub schema_model_parameters: BTreeMap<String, SchemaModelParameters>,
    pub migration_errors: Vec<String>,
}

pub(crate) fn downloadable_spec(id: &str) -> Option<&'static GrammarModelSpec> {
    find_spec(id).or_else(|| reranker_spec(id))
}

pub(crate) fn model_path(root: &Path, id: &str) -> Option<PathBuf> {
    let spec = downloadable_spec(id)?;
    if reranker_spec(id).is_some() {
        let path = wanxiang::safe_target(root, &store_relative_path(spec.file_name)).ok()?;
        if is_pending_delete(root, &path) {
            return None;
        }
        return is_model_file_intact(&path).then_some(path);
    }
    if spec.id == WANXIANG_HANS_ID {
        return wanxiang::shared_grammar_model_path(root);
    }
    migrate_legacy_root_model(root, spec.file_name, spec.manifest_file);
    let stored = wanxiang::safe_target(root, &store_relative_path(spec.file_name)).ok()?;
    if is_pending_delete(root, &stored) {
        return None;
    }
    is_model_file_intact(&stored).then_some(stored)
}

pub(crate) fn verified_reranker_for(id: &str, path: &Path) -> bool {
    let Some(release) = reranker_release(id) else { return false };
    fs::symlink_metadata(path)
        .is_ok_and(|m| m.is_file() && !crate::package_fs::is_link(&m) && m.len() == release.spec.default_size)
        && wanxiang::fingerprint(path).is_ok_and(|(hash, _)| hash == release.sha256)
}

pub(crate) fn read_model_manifest(root: &Path, spec: &GrammarModelSpec) -> Result<Option<GrammarModel>, String> {
    let path = wanxiang::safe_target(root, spec.manifest_file)?;
    let bytes = match fs::read(&path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(format!("读取语法模型记录失败：{error}")),
    };
    let model: GrammarModel =
        serde_json::from_slice(&bytes).map_err(|error| format!("语法模型记录损坏：{error}"))?;
    if model.size == 0 || model.size > wanxiang::MAX_GRAMMAR_BYTES || !wanxiang::valid_hash(&model.sha256) {
        return Err("语法模型安装记录无效".into());
    }
    Ok(Some(model))
}

fn write_model_manifest(
    root: &Path,
    spec: &GrammarModelSpec,
    model: Option<&GrammarModel>,
) -> Result<(), String> {
    let path = wanxiang::safe_target(root, spec.manifest_file)?;
    if let Some(model) = model {
        let bytes = serde_json::to_vec_pretty(model).map_err(|error| error.to_string())?;
        crate::scheme_files::write_file_atomic(&path, &bytes)
            .map_err(|error| format!("保存语法模型记录失败：{error}"))?;
    } else {
        match fs::remove_file(&path) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(format!("删除语法模型记录失败：{error}")),
        }
    }
    Ok(())
}

pub fn status(core: &Core, root: &Path) -> Result<GrammarModelsOverview, CoreError> {
    let result = || -> Result<_, String> {
        let available = wanxiang::grammar_supported();
        let (schema_models, reranker_models, schema_model_parameters, migration_errors) = crate::runtime_materialize::resolve_model_settings(core, root)
            .map_err(|error| error.to_string())?;
        let mut reranker_schemas = BTreeMap::<_, std::collections::BTreeSet<_>>::new();
        for (package, schemas) in &reranker_models {
            for (schema, model) in schemas {
                if model == RERANKER_ID {
                    reranker_schemas.entry(package.clone()).or_default().insert(schema.clone());
                }
            }
        }
        let package_models = crate::runtime_materialize::all_package_grammar_models(root)
            .map_err(|error| error.to_string())?;
        let rerankers = if keytao_core::ime_lm_available() { RERANKERS } else { &[] };
        let mut models = Vec::with_capacity(CATALOG.len() + rerankers.len());
        let reranker_packages = crate::runtime_materialize::reranker_packages(root)
            .map_err(|error| error.to_string())?;
        for spec in CATALOG.iter().chain(rerankers.iter().map(|release| &release.spec)) {
            if spec.id == WANXIANG_HANS_ID {
                let wx = wanxiang::grammar_status_for(core, root)
                    .map_err(|error| error.to_string())?;
                models.push(GrammarModelItem {
                    id: spec.id.into(),
                    name: spec.name.into(),
                    short_name: spec.short_name.into(),
                    description: spec.description.into(),
                    repo_url: spec.repo_url.into(),
                    installed: wx.installed,
                    damaged: wx.damaged,
                    version: wx.version,
                    size: if wx.installed { wx.size } else { spec.default_size },
                    parameters: spec.parameters(),
                });
                continue;
            }
            let reranker = reranker_spec(spec.id).is_some();
            if !reranker {
                migrate_legacy_root_model(root, spec.file_name, spec.manifest_file);
            }
            let path = wanxiang::safe_target(root, &store_relative_path(spec.file_name))?;
            let pending_del = is_pending_delete(root, &path);
            let present_size = if pending_del {
                None
            } else {
                match fs::symlink_metadata(&path) {
                    Ok(meta) if meta.is_file() && !crate::package_fs::is_link(&meta) => {
                        Some(meta.len())
                    }
                    Ok(_) => return Err(format!("语法模型路径不是文件：{}", spec.file_name)),
                    Err(error) if error.kind() == io::ErrorKind::NotFound => None,
                    Err(error) => return Err(format!("读取语法模型失败：{error}")),
                }
            };
            let manifest = read_model_manifest(root, spec)?;
            let intact = present_size.is_some() && is_model_file_intact(&path);
            let installed = intact;
            let damaged = present_size.is_some() && !intact;
            models.push(GrammarModelItem {
                id: spec.id.into(),
                name: spec.name.into(),
                short_name: spec.short_name.into(),
                description: spec.description.into(),
                repo_url: spec.repo_url.into(),
                installed,
                damaged,
                version: if installed {
                    manifest
                        .filter(|m| present_size == Some(m.size))
                        .map_or_else(String::new, |m| m.version)
                } else {
                    String::new()
                },
                size: if installed {
                    present_size.unwrap_or(spec.default_size)
                } else {
                    spec.default_size
                },
                parameters: spec.parameters(),
            });
        }
        Ok(GrammarModelsOverview {
            available,
            models,
            package_models,
            reranker_packages,
            schema_models,
            reranker_schemas,
            reranker_models,
            schema_model_parameters,
            migration_errors,
        })
    };
    result().map_err(CoreError::Other)
}

pub(crate) async fn download_spec_model(
    core: &Core,
    root: &Path,
    spec: &GrammarModelSpec,
    cancel: &mut tokio::sync::watch::Receiver<u64>,
) -> Result<(tempfile::TempPath, GrammarModel), String> {
    AppOperation::run_async(
        "download_grammar_model",
        download_spec_model_inner(core, root, spec, cancel),
    )
    .await
}

async fn download_spec_model_inner(
    core: &Core,
    root: &Path,
    spec: &GrammarModelSpec,
    cancel: &mut tokio::sync::watch::Receiver<u64>,
) -> Result<(tempfile::TempPath, GrammarModel), String> {
    wanxiang::verify_disk_space(wanxiang::available_disk_space(root)?, spec.default_size)?;
    let lookup = async {
        let package = crate::cdn::model_package(spec.id).await?;
        let response = crate::cdn::send(package.file.request()?).await?;
        Ok::<_, String>((package, response))
    };
    let (package, response) = tokio::select! {
        biased;
        _ = cancel.changed() => return Err(crate::download::DOWNLOAD_CANCELLED.into()),
        lookup = lookup => lookup?,
    };
    let expected = package.file.size.unwrap_or_default();
    if response
        .content_length()
        .is_some_and(|size| size != expected)
    {
        return Err("语法模型发布大小与下载大小不符".into());
    }
    let path = wanxiang::save_grammar_stream(
        root,
        response.bytes_stream(),
        expected,
        cancel,
        &|percent, message| {
            core.emit(CoreEvent::InstallProgress(InstallProgress {
                stage: "wanxiang-grammar-download".into(),
                percent: u32::from(percent),
                message: message.into(),
            }));
        },
    )
    .await?;
    let (sha256, size) = wanxiang::fingerprint(path.as_ref())?;
    if !package.file.sha256.is_some_and(|digest| digest.eq_ignore_ascii_case(&sha256)) {
        return Err(crate::cdn::DIGEST_MISMATCH.into());
    }
    let model = GrammarModel::from_file(package.version, size, sha256, path.as_ref());
    Ok((path, model))
}

pub async fn manage_model(
    core: &Arc<Core>,
    model_id: &str,
    installed: bool,
    host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    let spec = downloadable_spec(model_id)
        .ok_or_else(|| CoreError::Other(format!("不支持的语法模型：{model_id}")))?;
    let result: Result<_, String> = async {
        let reranker = reranker_release(spec.id);
        let supported = if reranker.is_some() { keytao_core::ime_lm_available() } else { wanxiang::grammar_supported() };
        if installed && !supported {
            return Err("当前平台未加载语法模型插件".into());
        }
        let root = host.user_root()?;
        if installed {
            crate::deploy::ensure_not_using_libjd(core, &root)
                .map_err(|error| error.to_string())?;
        }
        crate::package_migration::ensure_before_write(core, &root)
            .await
            .map_err(|error| error.to_string())?;
        if spec.id == WANXIANG_HANS_ID {
            wanxiang::migrate_isolated_grammar(core, &root)?;
        }
        let mut cancel = core.download_cancel.subscribe();
        cancel.borrow_and_update();
        core.emit(CoreEvent::InstallProgress(InstallProgress {
            stage: "wanxiang-grammar-download".into(),
            percent: 0,
            message: if installed {
                format!("正在准备{}…", spec.short_name)
            } else {
                format!("正在删除{}…", spec.short_name)
            },
        }));

        if reranker.is_none() {
            migrate_legacy_root_model(&root, spec.file_name, spec.manifest_file);
        }
        let relative_path = store_relative_path(spec.file_name);
        let target_path = wanxiang::safe_target(&root, &relative_path)?;
        if installed {
            let mut receipt = InstallReceipt::new(&root)?;
            let target_meta = fs::symlink_metadata(&target_path)
                .ok()
                .filter(|m| m.is_file() && !crate::package_fs::is_link(m));
            let existing_manifest = read_model_manifest(&root, spec)?;
            let target_present = target_meta.is_some() && !is_pending_delete(&root, &target_path);
            let target_intact = target_present && is_model_file_intact(&target_path);
            let model = if target_intact {
                let (sha256, size) = wanxiang::fingerprint(&target_path)?;
                if reranker.is_some_and(|release| sha256 != release.sha256 || size != spec.default_size) {
                    return Err("已有水杉模型与发行文件不符，已保留原文件".into());
                }
                wanxiang::verify_download_with_limit(size, Some(size), wanxiang::MAX_GRAMMAR_BYTES)?;
                match existing_manifest {
                    Some(mut existing) if existing.sha256 == sha256 && existing.size == size => {
                        if let Some((secs, nanos)) = wanxiang::file_mtime(&target_path) {
                            existing.mtime_secs = Some(secs);
                            existing.mtime_nanos = Some(nanos);
                        }
                        existing
                    }
                    Some(_) | None => {
                        return Err("语法模型已修改或没有所有权记录，已保留原文件".into());
                    }
                }
            } else {
                let (path, mut model) =
                    match download_spec_model(core, &receipt.work, spec, &mut cancel).await {
                        Ok(done) => done,
                        Err(error) => {
                            crate::cdn::forget_manifests().await;
                            return Err(error);
                        }
                    };
                if cancel.has_changed().unwrap_or(false) {
                    return Err(crate::download::DOWNLOAD_CANCELLED.into());
                }
                if reranker.is_some_and(|release| {
                    model.sha256 != release.sha256 || model.size != spec.default_size
                }) {
                    return Err("水杉候选重排模型校验失败".into());
                }
                receipt.replace(&relative_path, path.as_ref(), model.sha256.clone())?;
                if let Some((secs, nanos)) = wanxiang::file_mtime(&target_path) {
                    model.mtime_secs = Some(secs);
                    model.mtime_nanos = Some(nanos);
                }
                model
            };
            write_model_manifest(&root, spec, Some(&model))?;
            receipt.finish()?;
            clear_pending_delete(&root, &relative_path);
            for pkg in crate::runtime_materialize::installed_packages_using_grammar_model(
                core, &root, spec.id,
            )
            .map_err(|error| error.to_string())?
            {
                core.emit(CoreEvent::InstallProgress(InstallProgress {
                    stage: "wanxiang-grammar-deploy".into(),
                    percent: 95,
                    message: format!("正在部署 {pkg}…"),
                }));
                host.deploy_package(&pkg).await?;
            }
        } else {
            let known_model = read_model_manifest(&root, spec)?;
            let affected = crate::runtime_materialize::installed_packages_using_grammar_model(
                core, &root, spec.id,
            )
            .map_err(|error| error.to_string())?;
            let target_meta = fs::symlink_metadata(&target_path)
                .ok()
                .filter(|m| m.is_file() && !crate::package_fs::is_link(m));
            let target_is_regular = target_meta.is_some();
            let target_size = target_meta.as_ref().map(fs::Metadata::len);
            let target_present = target_is_regular && !is_pending_delete(&root, &target_path);
            let target_intact = target_present && is_model_file_intact(&target_path);
            if target_intact
                && !known_model.as_ref().is_some_and(|model| {
                    model.matches_stat(&target_path)
                        || (target_size == Some(model.size)
                            && wanxiang::fingerprint(&target_path)
                                .is_ok_and(|(sha, size)| sha == model.sha256 && size == model.size))
                })
            {
                return Err("语法模型已修改或没有所有权记录，已保留原文件".into());
            }
            if spec.id == WANXIANG_HANS_ID && wanxiang::legacy_grammar_needs_redeploy(core, &root)? {
                host.deploy_package(wanxiang::SCHEMA_ID).await?;
            }
            for pkg in affected {
                core.emit(CoreEvent::InstallProgress(InstallProgress {
                    stage: "wanxiang-grammar-deploy".into(),
                    percent: 95,
                    message: format!("正在重新部署 {pkg}…"),
                }));
                let ids = crate::runtime_materialize::available_schema_ids(core, &root, &pkg).map_err(|e| e.to_string())?;
                let previous = crate::runtime_materialize::choices_for(&root, &pkg, &ids).map_err(|e| e.to_string())?;
                let mut next = previous.clone();
                if reranker.is_some() {
                    next.rerankers.retain(|_, id| id != spec.id);
                } else {
                    next.models.retain(|_, id| id != spec.id);
                }
                deploy_choices(&root, &pkg, &previous, &next, host).await.map_err(|e| e.to_string())?;
            }
            crate::runtime_materialize::forget_uninstalled_model(&root, spec.id).map_err(|e| e.to_string())?;
            if target_is_regular && let Some(stored_id) = wanxiang::file_identity(&target_path) {
                for alias in exact_managed_model_alias_paths(&root, spec) {
                    if wanxiang::file_identity(&alias) == Some(stored_id) {
                        let _ = remove_file_or_defer_in_use(&root, &alias, stored_id);
                    }
                }
                remove_file_or_defer_in_use(&root, &target_path, stored_id)?;
            }
            write_model_manifest(&root, spec, None)?;
        }

        core.emit(CoreEvent::InstallProgress(InstallProgress {
            stage: "done".into(),
            percent: 100,
            message: if installed {
                format!("{}已安装", spec.short_name)
            } else {
                format!("{}已删除", spec.short_name)
            },
        }));
        status(core, &root).map_err(|error| error.to_string())
    }
    .await;
    result.map_err(CoreError::Other)
}

pub fn has_pending_model_deployments(root: &Path) -> Result<bool, CoreError> {
    Ok(!crate::runtime_materialize::pending_model_deployments(root)?.is_empty())
}

pub async fn refresh_schema_model_status(
    core: &Core, root: &Path, host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    use crate::runtime_materialize as runtime;
    let mut overview = status(core, root)?;
    for key in runtime::pending_model_deployments(root)? {
        let deploy = async {
            if runtime::package_installed(core, root, &key)? {
                let deployed = runtime::choices_for(root, &key, &[])?;
                host.deploy_package(&key).await.map_err(CoreError::Other)?;
                verify_explicit_patches(root, &key, &Default::default(), &deployed).map_err(CoreError::Other)?;
                runtime::finish_model_migration(root, &key, &deployed)?;
            }
            Ok::<(), CoreError>(())
        }.await;
        if let Err(error) = deploy {
            overview.migration_errors.push(format!("{key}：{error}"));
        }
    }
    Ok(overview)
}

fn schema_for_edit(
    core: &Core, root: &Path, key: &str, requested: Option<&str>,
) -> Result<(String, crate::runtime_materialize::ModelChoices), CoreError> {
    use crate::runtime_materialize as runtime;
    if key == crate::addon::EASY_EN_ADDON_ID || !runtime::package_installed(core, root, key)? {
        return Err(CoreError::Other("请选择已安装的独立 Rime 方案".into()));
    }
    let ids = runtime::available_schema_ids(core, root, key)?;
    let id = match requested {
        Some(id) if ids.iter().any(|candidate| candidate == id) => id.to_owned(),
        Some(_) => return Err(CoreError::Other("所选输入方案不在当前方案包中或未启用".into())),
        None => runtime::preferred_schema(root, key, &ids)
            .ok_or_else(|| CoreError::Other("没有可用的输入方案".into()))?,
    };
    Ok((id, runtime::choices_for(root, key, &ids)?))
}

pub async fn set_reranker_model(
    core: &Core, key: &str, schema_id: Option<&str>, model_id: &str, enabled: bool, host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    let spec = reranker_spec(model_id)
        .ok_or_else(|| CoreError::Other(format!("不支持的候选重排模型：{model_id}")))?;
    let root = host.user_root().map_err(CoreError::Other)?;
    crate::deploy::ensure_not_using_libjd(core, &root)?;
    crate::package_migration::ensure_before_write(core, &root).await?;
    let (id, previous) = schema_for_edit(core, &root, key, schema_id)?;
    if enabled && (!keytao_core::ime_lm_available() || model_path(&root, model_id).is_none()) {
        return Err(CoreError::Other(format!("启用前需安装水杉插件和{}", spec.name)));
    }
    let mut next = previous.clone();
    if enabled {
        next.rerankers.insert(id, model_id.into());
    } else if next.rerankers.get(&id).is_some_and(|selected| selected == model_id) {
        next.rerankers.remove(&id);
    }
    deploy_choices(&root, key, &previous, &next, host).await?;
    if enabled && previous != next {
        keytao_core::library_usage::model_enabled(&root, model_id);
    }
    status(core, &root)
}

pub async fn set_schema_model(
    core: &Core, key: &str, schema_id: &str, model_id: Option<&str>, host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    set_model(core, key, Some(schema_id), model_id, host).await
}

pub async fn set_schema_model_parameters(
    core: &Core, key: &str, schema_id: &str, model_id: &str, parameters: ModelParameters,
    host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    let spec = downloadable_spec(model_id)
        .ok_or_else(|| CoreError::Other(format!("不支持的语法模型：{model_id}")))?;
    spec.validate_parameters(&parameters)?;
    let root = host.user_root().map_err(CoreError::Other)?;
    crate::deploy::ensure_not_using_libjd(core, &root)?;
    crate::package_migration::ensure_before_write(core, &root).await?;
    let (id, previous) = schema_for_edit(core, &root, key, Some(schema_id))?;
    let mut next = previous.clone();
    let models = next.parameters.entry(id.clone()).or_default();
    if parameters.is_empty() {
        models.remove(model_id);
        if models.is_empty() {
            next.parameters.remove(&id);
        }
    } else {
        models.insert(model_id.into(), parameters);
    }
    deploy_choices(&root, key, &previous, &next, host).await?;
    status(core, &root)
}

pub async fn set_package_model(
    core: &Core, key: &str, model_id: Option<&str>, host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    set_model(core, key, None, model_id, host).await
}

async fn set_model(
    core: &Core, key: &str, schema_id: Option<&str>, model_id: Option<&str>, host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    crate::deploy::ensure_not_using_libjd(core, &root)?;
    crate::package_migration::ensure_before_write(core, &root).await?;
    let (id, previous) = schema_for_edit(core, &root, key, schema_id)?;
    if key == wanxiang::SCHEMA_ID || (model_id == Some(WANXIANG_HANS_ID) && model_path(&root, WANXIANG_HANS_ID).is_none()) {
        wanxiang::migrate_isolated_grammar(core, &root).map_err(CoreError::Other)?;
    }
    let mut next = previous.clone();
    if model_id == Some(IMPORTED_MODEL_DEFAULT) && crate::scheme::is_local_scheme_key(key) {
        next.models.remove(&id);
    } else if let Some(model) = model_id {
        let spec = find_spec(model).ok_or_else(|| CoreError::Other(format!("不支持的语法模型：{model}")))?;
        if !wanxiang::grammar_supported() { return Err(CoreError::Other("当前平台未加载语法模型插件".into())); }
        if model_path(&root, model).is_none() {
            return Err(CoreError::Other(format!("请先在「语法模型」中下载{}", spec.name)));
        }
        next.models.insert(id, model.into());
    } else if imported_model_defaults(core, key)?.is_some() {
        next.models.insert(id, IMPORTED_MODEL_OFF.into());
    } else {
        next.models.remove(&id);
    }
    if key == wanxiang::SCHEMA_ID && model_id.is_none() && previous == next
        && wanxiang::legacy_grammar_needs_redeploy(core, &root).map_err(CoreError::Other)? {
        host.deploy_package(key).await.map_err(CoreError::Other)?;
    }
    deploy_choices(&root, key, &previous, &next, host).await?;
    if let Some(model) = model_id && find_spec(model).is_some() && previous != next {
        keytao_core::library_usage::model_enabled(&root, model);
    }
    status(core, &root)
}

async fn deploy_choices(
    root: &Path, key: &str, previous: &crate::runtime_materialize::ModelChoices,
    next: &crate::runtime_materialize::ModelChoices, host: &impl SchemeHost,
) -> Result<(), CoreError> {
    use crate::runtime_materialize as runtime;
    runtime::set_choices(root, key, previous, next)?;
    if !runtime::pending_model_deployments(root)?.contains(key) { return Ok(()); }
    if let Err(error) = host.deploy_package(key).await.and_then(|_| verify_explicit_patches(root, key, previous, next)) {
        runtime::set_choices(root, key, next, previous)?;
        host.deploy_package(key).await.map_err(|restore| CoreError::Other(format!("{error}；恢复原部署失败：{restore}")))?;
        runtime::finish_model_migration(root, key, previous)?;
        return Err(CoreError::Other(error));
    }
    runtime::finish_model_migration(root, key, next)?;
    Ok(())
}

fn verify_explicit_patches(
    root: &Path, key: &str,
    previous: &crate::runtime_materialize::ModelChoices,
    next: &crate::runtime_materialize::ModelChoices,
) -> Result<(), String> {
    let runtime = crate::packages::safe_path(root, &format!("runtime/{key}"))?;
    let changed = next.models.keys().chain(next.rerankers.keys()).collect::<std::collections::BTreeSet<_>>();
    for id in changed {
        if previous.models.get(id) == next.models.get(id)
            && previous.rerankers.get(id) == next.rerankers.get(id)
            && previous.parameters.get(id) == next.parameters.get(id) { continue; }
        let read = |relative: &str| -> Result<serde_yaml::Value, String> {
            let path = crate::packages::safe_path(&runtime, relative)?;
            let bytes = fs::read(path).map_err(|error| error.to_string())?;
            crate::upload_bundle::read_rime_yaml(&bytes).map_err(|error| error.to_string())
        };
        if read(&format!("{id}.schema.yaml"))?.get("__patch").is_none() { continue; }
        // An explicit root patch disables Rime's automatic schema.custom dependency.
        let build_dir = keytao_core::RuntimeDirs::build_dir(&runtime)?;
        let compiled_path = crate::packages::safe_path(&build_dir, &format!("{id}.schema.yaml"))?;
        let compiled_bytes = fs::read(compiled_path).map_err(|error| error.to_string())?;
        let compiled =
            crate::upload_bundle::read_rime_yaml(&compiled_bytes).map_err(|error| error.to_string())?;
        let linked = compiled["__build_info"]["timestamps"].get(format!("{id}.custom")).is_some();
        let grammar = compiled["grammar"]["language"].as_str().unwrap_or_default();
        let wrong_reranker = next.rerankers.get(id).is_some_and(|model| {
            let managed_ok = managed_reranker_model_path(key, model)
                .is_some_and(|file| compiled_uses_reranker(&compiled, &file));
            let held_back_ok = model_path(root, model).is_none()
                && reranker_release(model).is_some_and(|release| {
                    [release.spec.file_name, release.runtime_file]
                        .into_iter()
                        .any(|name| runtime.join(name).is_file() && compiled_uses_reranker(&compiled, name))
                });
            !managed_ok && !held_back_ok
        });
        if !linked || wrong_reranker || next.models.get(id).is_some_and(|model| {
            if model == IMPORTED_MODEL_OFF {
                !grammar.is_empty()
            } else {
                let expected = deployed_grammar_language(
                    key,
                    model,
                    crate::scheme::is_local_scheme_key(key),
                );
                let held_back_ok = model_path(root, model).is_none()
                    && (grammar == model || grammar == imported_override_language(model))
                    && runtime.join(format!("{grammar}.gram")).is_file();
                grammar != expected && !held_back_ok
            }
        }) {
            return Err(format!("「{id}」的方案补丁未应用模型设置。请在方案根节点的 __patch 末尾加入 {id}.custom:/patch? 后重新部署。"));
        }
    }
    Ok(())
}

fn compiled_uses_reranker(compiled: &serde_yaml::Value, file: &str) -> bool {
    let Some(filters) = compiled["engine"]["filters"].as_sequence() else { return false };
    filters.iter().filter_map(|filter| filter.as_str()).any(|ticket| {
        let (class, namespace) = ticket.split_once('@').unwrap_or((ticket, "filter"));
        class == "ime_lm_filter" && namespace.split('/')
            .try_fold(compiled, |node, key| node.get(key))
            .and_then(|node| node["model"].as_str()) == Some(file)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use keytao_core::RuntimeDirs;

    #[cfg(all(not(target_os = "ios"), any(target_os = "macos", target_os = "linux")))]
    #[tokio::test]
    async fn schema_model_migration_and_switching_compile_each_child_independently() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        use crate::scheme_host::tests::AddonHost;
        use std::sync::atomic::Ordering;

        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();
        let key = "builtin/keytao";
        let a = "keytao";
        let b = "keytao-yjl";
        let shared = crate::deploy::deploy_shared_data_dir(&host.core, root);
        let defaults = shared.join("default.yaml");
        let data = fs::read_to_string(&defaults).unwrap().replace("  - schema: keytao\n", "  - schema: keytao\n  - schema: keytao-yjl\n");
        fs::write(defaults, data).unwrap();
        let grammar = OCTAGRAM_HANS_ID;
        let a_schema = shared.join(format!("{a}.schema.yaml"));
        let base = fs::read_to_string(&a_schema).unwrap().replace("[table_translator]", "[table_translator, table_translator@custom_table]");
        let source = format!("{base}custom_table: {{dictionary: keytao}}\nlayout: {{grammar: {{language: {grammar}, collocation_penalty: -8.75}}}}\ngrammar: {{__include: layout/grammar}}\n");
        fs::write(&a_schema, &source).unwrap();
        fs::write(shared.join(format!("{b}.schema.yaml")), source.replace("schema_id: keytao,", "schema_id: keytao-yjl,")).unwrap();
        let spec = find_spec(grammar).unwrap();
        let weights = root.join(store_relative_path(spec.file_name));
        fs::create_dir_all(weights.parent().unwrap()).unwrap();
        fs::write(&weights, valid_test_gram_bytes(b"fixture weights")).unwrap();
        let (sha, size) = wanxiang::fingerprint(&weights).unwrap();
        write_model_manifest(root, spec, Some(&GrammarModel::from_file("local".into(), size, sha, &weights))).unwrap();
        manage_model(&host.core, grammar, true, &host).await.unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, key).unwrap();
        fs::create_dir_all(&runtime).unwrap();
        fs::write(runtime.join(".keytao-current-schema"), b).unwrap();
        let old = crate::managed_custom::set_patch("", "wanxiang-grammar", Some(&managed_patch_for(grammar, None).unwrap())).unwrap();
        for id in [a, b] {
            fs::write(runtime.join(format!("{id}.custom.yaml")), &old).unwrap();
        }
        fs::write(root.join(RuntimeDirs::SETTINGS_FILE), serde_json::json!({
            "package_grammar_models": {key: grammar}, "unrelated": "keep"
        }).to_string()).unwrap();
        let compiled = |schema: &str| -> serde_yaml::Value {
            let build = RuntimeDirs::build_dir(&runtime).unwrap();
            serde_yaml::from_slice(&fs::read(build.join(format!("{schema}.schema.yaml"))).unwrap()).unwrap()
        };
        let score = |value: &serde_yaml::Value| value.as_f64().or_else(|| value.as_str()?.parse().ok());
        host.fail_deploys.store(1, Ordering::SeqCst);
        let pending = refresh_schema_model_status(&host.core, root, &host).await.unwrap();
        assert_eq!(pending.migration_errors.len(), 1);
        let migrated = refresh_schema_model_status(&host.core, root, &host).await.unwrap();
        assert!(migrated.migration_errors.is_empty());
        assert_eq!(migrated.schema_models[key], BTreeMap::from([(b.to_owned(), grammar.into())]));
        let expected_grammar = managed_grammar_language(key, grammar);
        assert_eq!(compiled(a)["grammar"]["language"].as_str(), Some(""));
        assert_eq!(compiled(b)["grammar"]["language"].as_str(), Some(expected_grammar.as_str()));
        fs::write(runtime.join(".keytao-current-schema"), a).unwrap();
        assert_eq!(status(&host.core, root).unwrap().schema_models, migrated.schema_models);
        assert!(set_schema_model(&host.core, key, "foreign", Some(grammar), &host).await.is_err());

        let overrides = ModelParameters::from([("collocation_penalty".into(), -27), ("max_homographs".into(), 11)]);
        let deployments = host.deploys.load(Ordering::SeqCst);
        let saved = set_schema_model_parameters(&host.core, key, a, grammar, overrides.clone(), &host).await.unwrap();
        assert_eq!(saved.schema_model_parameters[key][a][grammar], overrides);
        assert_eq!(saved.schema_models, migrated.schema_models);
        assert_eq!(host.deploys.load(Ordering::SeqCst), deployments);
        set_schema_model(&host.core, key, a, Some(grammar), &host).await.unwrap();
        set_schema_model(&host.core, key, a, Some(grammar), &host).await.unwrap();
        assert_eq!(score(&compiled(a)["grammar"]["collocation_penalty"]), Some(-27.0));
        assert_eq!(compiled(a)["translator"]["max_homographs"].as_i64(), Some(11));
        assert_eq!(compiled(a)["custom_table"]["max_homographs"].as_i64(), Some(11));
        assert_eq!(score(&compiled(b)["grammar"]["collocation_penalty"]), Some(-8.75));
        assert_eq!(compiled(b)["translator"]["max_homographs"].as_i64(), Some(7));
        assert!(compiled(b)["custom_table"]["max_homographs"].is_null());
        host.fail_deploys.store(1, Ordering::SeqCst);
        assert!(set_schema_model_parameters(&host.core, key, a, grammar, ModelParameters::new(), &host).await.is_err());
        assert_eq!(status(&host.core, root).unwrap().schema_model_parameters[key][a][grammar], overrides);
        assert_eq!(score(&compiled(a)["grammar"]["collocation_penalty"]), Some(-27.0));
        set_schema_model(&host.core, key, a, None, &host).await.unwrap();
        assert_eq!(score(&compiled(a)["grammar"]["collocation_penalty"]), Some(-8.75));
        set_schema_model(&host.core, key, a, Some(grammar), &host).await.unwrap();
        assert_eq!(score(&compiled(a)["grammar"]["collocation_penalty"]), Some(-27.0));
        let reset = set_schema_model_parameters(&host.core, key, a, grammar, ModelParameters::new(), &host).await.unwrap();
        assert!(reset.schema_model_parameters.is_empty());
        assert_eq!(score(&compiled(a)["grammar"]["collocation_penalty"]), Some(-8.75));
        let usage = serde_json::from_slice::<serde_json::Value>(&fs::read(root.join(".keytao-library-usage.json")).unwrap()).unwrap();
        assert_eq!(usage["models"][grammar], 2);
        assert!(crate::package_orphans::report(&host.core, root).unwrap().files.iter()
            .all(|file| !file.path.starts_with(".keytao-library-usage.")));
        // Simulate a process exit after persisting a user edit but before deploy.
        let before = crate::runtime_materialize::choices_for(root, key, &[]).unwrap();
        let mut after = before.clone();
        after.models.remove(b);
        crate::runtime_materialize::set_choices(root, key, &before, &after).unwrap();
        assert!(crate::runtime_materialize::pending_model_deployments(root).unwrap().contains(key));
        assert_eq!(compiled(b)["grammar"]["language"].as_str(), Some(expected_grammar.as_str()));
        let recovered = refresh_schema_model_status(&host.core, root, &host).await.unwrap();
        assert!(recovered.migration_errors.is_empty());
        assert!(!crate::runtime_materialize::pending_model_deployments(root).unwrap().contains(key));
        assert!(!runtime.join(spec.file_name).exists());
        assert_eq!(compiled(a)["grammar"]["language"].as_str(), Some(expected_grammar.as_str()));
        assert_eq!(compiled(b)["grammar"]["language"].as_str(), Some(""));
        let other = find_spec(WANXIANG_HANS_ID).unwrap();
        let expected_other = managed_grammar_language(key, other.id);
        let other_path = root.join(store_relative_path(other.file_name));
        fs::write(&other_path, valid_test_gram_bytes(b"other weights")).unwrap();
        let (other_sha, other_size) = wanxiang::fingerprint(&other_path).unwrap();
        write_model_manifest(root, other, Some(&GrammarModel::from_file("local".into(), other_size, other_sha, &other_path))).unwrap();
        manage_model(&host.core, other.id, true, &host).await.unwrap();
        set_schema_model(&host.core, key, b, Some(other.id), &host).await.unwrap();
        manage_model(&host.core, grammar, false, &host).await.unwrap();
        assert_eq!(compiled(a)["grammar"]["language"].as_str(), Some(""));
        assert_eq!(compiled(b)["grammar"]["language"].as_str(), Some(expected_other.as_str()));
        assert!(!runtime.join(spec.file_name).exists());
        assert!(!runtime.join(other.file_name).exists());
        assert!(root.join(store_relative_path(other.file_name)).is_file());
        assert_eq!(serde_json::from_slice::<serde_json::Value>(&fs::read(root.join(RuntimeDirs::SETTINGS_FILE)).unwrap()).unwrap()["unrelated"], "keep");

        if let Some(weights) = std::env::var_os("KEYTAO_TEST_RERANKER_WEIGHTS") {
            fs::copy(weights, root.join(store_relative_path(RERANKER.file_name))).unwrap();
            manage_model(&host.core, RERANKER_ID, true, &host).await.unwrap();
            let native = fs::read_to_string(&a_schema).unwrap().replace("engine: {translators: [table_translator, table_translator@custom_table]}", "engine: {translators: [script_translator@sentences, table_translator], filters: [ime_lm_filter]}\nsentences: {dictionary: keytao, sentence_cutoff_threshold: 0.23}");
            fs::write(&a_schema, native.replace("filters: [ime_lm_filter]", "filters: [simplifier, uniquifier]")).unwrap();
            fs::write(runtime.join(format!("{a}.custom.yaml")), "patch:\n  engine/filters/@last: reverse_lookup_filter\n").unwrap();
            host.deploy_package(key).await.unwrap();
            let mut expected = compiled(a)["engine"]["filters"].as_sequence().unwrap().clone();
            assert!(expected.iter().any(|filter| filter.as_str() == Some("simplifier")));
            assert!(expected.iter().any(|filter| filter.as_str() == Some("reverse_lookup_filter")));
            set_reranker_model(&host.core, key, Some(a), RERANKER_ID, true, &host).await.unwrap();
            expected.push(serde_yaml::Value::from("ime_lm_filter@ime_lm_filter"));
            assert_eq!(compiled(a)["engine"]["filters"].as_sequence(), Some(&expected));
            set_reranker_model(&host.core, key, Some(a), RERANKER_ID, false, &host).await.unwrap();
            fs::write(&a_schema, &native).unwrap();
            // Replace A's native filter list and append the same filter in B's
            // custom patch. Both configurations must yield exactly one filter.
            let replace = "patch:\n  engine/filters: [uniquifier]\n";
            let append = "patch:\n  engine/filters/+: [uniquifier, ime_lm_filter]\n";
            fs::write(runtime.join(format!("{a}.custom.yaml")), replace).unwrap();
            fs::write(runtime.join(format!("{b}.custom.yaml")), append).unwrap();
            let count_filter = |id: &str, name: &str| compiled(id)["engine"]["filters"]
                .as_sequence().unwrap().iter().filter(|filter| filter.as_str() == Some(name)).count();
            // Previous versions linked this basename, which every native ime_lm
            // filter resolves by default. The new deployment retires that link.
            fs::hard_link(root.join(store_relative_path(RERANKER.file_name)), runtime.join(RERANKER.file_name)).unwrap();
            set_reranker_model(&host.core, key, Some(a), RERANKER_ID, true, &host).await.unwrap();
            assert_eq!(compiled(a)["sentences"]["max_sentences"].as_i64(), Some(9));
            assert_eq!(score(&compiled(a)["sentences"]["sentence_cutoff_threshold"]), Some(0.23));
            let parameters = ModelParameters::from([("max_sentences".into(), 3), ("sentence_cutoff_percent".into(), 44)]);
            set_schema_model_parameters(&host.core, key, a, RERANKER_ID, parameters, &host).await.unwrap();
            assert_eq!(compiled(a)["sentences"]["max_sentences"].as_i64(), Some(3));
            assert_eq!(score(&compiled(a)["sentences"]["sentence_cutoff_threshold"]), Some(0.44));
            let expected_rr = managed_reranker_model_path(key, RERANKER_ID).unwrap();
            assert_eq!(compiled(a)["ime_lm_filter"]["model"].as_str(), Some(expected_rr.as_str()));
            assert_eq!(count_filter(a, "ime_lm_filter@ime_lm_filter"), 1);
            assert_eq!(count_filter(a, "ime_lm_filter"), 0);
            assert_eq!(count_filter(a, "uniquifier"), 1, "{}", fs::read_to_string(runtime.join(format!("{a}.custom.yaml"))).unwrap());
            assert!(compiled(b)["ime_lm_filter"]["model"].is_null());
            assert!(compiled(b)["engine"]["filters"].as_sequence().unwrap().iter().any(|f| f.as_str() == Some("ime_lm_filter")));
            assert!(!runtime.join(RERANKER.file_name).exists());
            assert!(!runtime.join(RERANKER_RUNTIME_FILE).exists());
            set_reranker_model(&host.core, key, Some(b), RERANKER_ID, true, &host).await.unwrap();
            assert_eq!(count_filter(b, "ime_lm_filter@ime_lm_filter"), 1);
            assert_eq!(count_filter(b, "ime_lm_filter"), 0);
            assert_eq!(count_filter(b, "uniquifier"), 1);
            // A package update may now also ship the filter B already appends.
            fs::write(shared.join(format!("{b}.schema.yaml")), native.replace("schema_id: keytao,", "schema_id: keytao-yjl,")).unwrap();
            set_reranker_model(&host.core, key, Some(a), RERANKER_ID, false, &host).await.unwrap();
            assert!(compiled(a)["sentences"]["max_sentences"].is_null());
            assert_eq!(score(&compiled(a)["sentences"]["sentence_cutoff_threshold"]), Some(0.23));
            assert_eq!(compiled(b)["sentences"]["max_sentences"].as_i64(), Some(9));
            assert_eq!(count_filter(b, "ime_lm_filter@ime_lm_filter"), 1, "{}", serde_yaml::to_string(&compiled(b)["engine"]["filters"]).unwrap());
            assert_eq!(count_filter(b, "ime_lm_filter"), 0);
            assert_eq!(count_filter(b, "uniquifier"), 1);
            assert_eq!(count_filter(a, "ime_lm_filter"), 0);
            assert_eq!(crate::managed_custom::strip(&fs::read_to_string(runtime.join(format!("{a}.custom.yaml"))).unwrap()).unwrap(), replace);
            assert_eq!(compiled(b)["ime_lm_filter"]["model"].as_str(), Some(expected_rr.as_str()));
            assert!(!runtime.join(RERANKER_RUNTIME_FILE).exists());
            let alias = "patch:\n  engine/filters: [ime_lm_filter@private_model, uniquifier]\n";
            fs::write(runtime.join(format!("{b}.custom.yaml")), alias).unwrap();
            host.deploy_package(key).await.unwrap();
            assert_eq!(count_filter(b, "ime_lm_filter@private_model"), 1);
            assert_eq!(count_filter(b, "ime_lm_filter@ime_lm_filter"), 0);
            assert_eq!(compiled(b)["private_model"]["model"].as_str(), Some(expected_rr.as_str()));
            let large_file = reranker_runtime_file(RERANKER_25M_ID).unwrap();
            let expected_large_rr = managed_reranker_model_path(key, RERANKER_25M_ID).unwrap();
            let large_weights = std::env::var_os("KEYTAO_TEST_RERANKER_25M_WEIGHTS");
            if let Some(weights) = &large_weights {
                let large = reranker_spec(RERANKER_25M_ID).unwrap();
                fs::copy(weights, root.join(store_relative_path(large.file_name))).unwrap();
                let installed = manage_model(&host.core, large.id, true, &host).await.unwrap();
                assert!(installed.models.iter().any(|model| model.id == large.id && model.installed));
                let source = shared.join(format!("{b}.schema.yaml"));
                let original = fs::read_to_string(&source).unwrap();
                fs::write(&source, format!("{original}\n__patch: ['{b}.custom:/patch?', {{private_model/model: {expected_rr}}}]\n")).unwrap();
                let error = set_reranker_model(&host.core, key, Some(b), large.id, true, &host).await.unwrap_err();
                assert!(error.to_string().contains(&format!("{b}.custom:/patch?")), "{error}");
                assert_eq!(status(&host.core, root).unwrap().reranker_models[key][b], RERANKER_ID);
                assert_eq!(compiled(b)["private_model"]["model"].as_str(), Some(expected_rr.as_str()));
                fs::write(&source, format!("{original}\n__patch: ['{b}.custom:/patch?']\n")).unwrap();
                set_reranker_model(&host.core, key, Some(b), large.id, true, &host).await.unwrap();
                assert_eq!(compiled(b)["private_model"]["model"].as_str(), Some(expected_large_rr.as_str()));
                assert_eq!(compiled(b)["grammar"]["language"].as_str(), Some(expected_other.as_str()));
                set_reranker_model(&host.core, key, Some(b), RERANKER_ID, true, &host).await.unwrap();
                set_reranker_model(&host.core, key, Some(a), large.id, true, &host).await.unwrap();
                let mixed = set_reranker_model(&host.core, key, Some(a), RERANKER_ID, false, &host).await.unwrap();
                assert_eq!(mixed.reranker_models[key][a], large.id);
                assert_eq!(mixed.reranker_models[key][b], RERANKER_ID);
                assert_eq!(mixed.reranker_schemas[key], [b.to_owned()].into());
                assert_eq!(compiled(a)["ime_lm_filter"]["model"].as_str(), Some(expected_large_rr.as_str()));
                assert_eq!(compiled(b)["private_model"]["model"].as_str(), Some(expected_rr.as_str()));
            }
            manage_model(&host.core, RERANKER_ID, false, &host).await.unwrap();
            assert!(!runtime.join(RERANKER_RUNTIME_FILE).exists());
            assert_eq!(compiled(b)["grammar"]["language"].as_str(), Some(expected_other.as_str()));
            if large_weights.is_some() {
                let remaining = status(&host.core, root).unwrap();
                assert_eq!(remaining.reranker_models[key], BTreeMap::from([(a.into(), RERANKER_25M_ID.into())]));
                assert!(!runtime.join(large_file).exists());
                assert_eq!(compiled(a)["ime_lm_filter"]["model"].as_str(), Some(expected_large_rr.as_str()));
                manage_model(&host.core, RERANKER_25M_ID, false, &host).await.unwrap();
                assert!(!runtime.join(large_file).exists());
            }
        }
    }

    #[test]
    fn compiled_reranker_resolves_aliases_and_the_default_filter_namespace() {
        let compiled = serde_yaml::from_str("engine: {filters: [ime_lm_filter@own/model, ime_lm_filter, uniquifier]}\nown: {model: {model: personal.safetensors}}\nfilter: {model: managed.safetensors}\nime_lm_filter: {model: inactive.safetensors}\n").unwrap();
        assert!(compiled_uses_reranker(&compiled, "personal.safetensors"));
        assert!(compiled_uses_reranker(&compiled, "managed.safetensors"));
        assert!(!compiled_uses_reranker(&compiled, "inactive.safetensors"));
    }

    #[test]
    fn reranker_selection_is_independent_and_damaged_weights_are_rejected() {
        use crate::runtime_materialize::{package_grammar_model, reranker_packages, update_package_grammar_model, update_reranker};
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        update_package_grammar_model(root, "local-a", Some(OCTAGRAM_HANS_ID)).unwrap();
        update_reranker(root, "local-a", true).unwrap();
        update_reranker(root, "local-b", true).unwrap();
        update_reranker(root, "local-a", false).unwrap();
        assert_eq!(package_grammar_model(root, "local-a").unwrap().as_deref(), Some(OCTAGRAM_HANS_ID));
        assert_eq!(reranker_packages(root).unwrap(), ["local-b".to_string()].into());
        for release in RERANKERS {
            let spec = &release.spec;
            assert!(managed_patch_for(spec.id, None).is_none());
            assert!(spec.validate_parameters(&ModelParameters::from([("max_sentences".into(), 7)])).is_ok());
            let path = root.join(store_relative_path(spec.file_name));
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::File::create(&path).unwrap().set_len(spec.default_size).unwrap();
            assert!(model_path(root, spec.id).is_none());
            let private = root.join(release.runtime_file);
            fs::write(&private, b"personal weights").unwrap();
            let (sha256, size) = wanxiang::fingerprint(&private).unwrap();
            write_model_manifest(root, spec, Some(&GrammarModel::from_file("old".into(), size, sha256, &private))).unwrap();
            strip_managed_models_in_backup(root, root);
            assert_eq!(fs::read(&private).unwrap(), b"personal weights");
        }
    }

    #[tokio::test]
    #[cfg(target_os = "macos")]
    #[ignore = "Requires a bundled ime_lm plugin and the official model release"]
    async fn reranker_release_download_enable_disable_and_uninstall() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        use crate::scheme_host::tests::AddonHost;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();
        let key = "builtin/keytao";
        let runtime = RuntimeDirs::isolated_user_data_dir(root, key).unwrap();
        fs::create_dir_all(&runtime).unwrap();
        let contains_filter = || fs::read_dir(&runtime).unwrap().filter_map(Result::ok)
            .any(|entry| entry.file_name().to_string_lossy().ends_with(".custom.yaml")
                && fs::read_to_string(entry.path()).unwrap().contains("ime_lm_filter"));
        let install = manage_model(&host.core, RERANKER_ID, true, &host);
        let overview = crate::cdn::with_test_cdn_base(crate::cdn::DEFAULT_CDN_BASE_URL, install)
            .await.unwrap();
        assert!(overview.models.iter().any(|m| m.id == RERANKER_ID && m.installed));
        assert!(!runtime.join(RERANKER_RUNTIME_FILE).exists());
        assert!(!contains_filter());
        let gram = find_spec(OCTAGRAM_HANS_ID).unwrap();
        fs::write(root.join(store_relative_path(gram.file_name)), valid_test_gram_bytes(b"fixture")).unwrap();
        crate::runtime_materialize::update_package_grammar_model(root, key, Some(gram.id)).unwrap();
        let expected_gram = managed_grammar_language(key, gram.id);
        let expected_rr = managed_reranker_model_path(key, RERANKER_ID).unwrap();
        set_reranker_model(&host.core, key, None, RERANKER_ID, true, &host).await.unwrap();
        assert!(!runtime.join(RERANKER_RUNTIME_FILE).exists());
        assert!(contains_filter());
        let compiled = || -> serde_yaml::Value {
            let build = RuntimeDirs::build_dir(&runtime).unwrap();
            serde_yaml::from_slice(&fs::read(build.join("keytao.schema.yaml")).unwrap()).unwrap()
        };
        let enabled = compiled();
        assert_eq!(enabled["grammar"]["language"].as_str(), Some(expected_gram.as_str()));
        assert_eq!(enabled["ime_lm_filter"]["model"].as_str(), Some(expected_rr.as_str()));
        assert!(enabled["engine"]["filters"].as_sequence().unwrap()
            .iter().any(|filter| filter.as_str() == Some("ime_lm_filter@ime_lm_filter")));
        set_reranker_model(&host.core, key, None, RERANKER_ID, false, &host).await.unwrap();
        assert!(!runtime.join(RERANKER_RUNTIME_FILE).exists());
        assert!(!contains_filter());
        let disabled = compiled();
        assert_eq!(disabled["grammar"]["language"].as_str(), Some(expected_gram.as_str()));
        assert!(!disabled["engine"]["filters"].as_sequence().unwrap()
            .iter().any(|filter| filter.as_str().is_some_and(|name| name.starts_with("ime_lm_filter"))));
        assert!(model_path(root, RERANKER_ID).is_some());
        manage_model(&host.core, RERANKER_ID, false, &host).await.unwrap();
        assert!(model_path(root, RERANKER_ID).is_none());

        let release = reranker_release(RERANKER_25M_ID).unwrap();
        let stored = root.join(store_relative_path(release.spec.file_name));
        assert!(!stored.exists());
        let downloaded = manage_model(&host.core, RERANKER_25M_ID, true, &host).await.unwrap();
        let item = downloaded.models.iter().find(|item| item.id == RERANKER_25M_ID).unwrap();
        assert!(item.installed);
        assert_eq!(item.size, 25_480_184);
        assert_eq!(wanxiang::fingerprint(&stored).unwrap(), (release.sha256.into(), item.size));
        assert!(!runtime.join(release.runtime_file).exists());
        let removed = manage_model(&host.core, RERANKER_25M_ID, false, &host).await.unwrap();
        assert!(removed.models.iter().any(|item| item.id == RERANKER_25M_ID && !item.installed));
        assert!(!stored.exists());
        assert!(!root.join(release.spec.manifest_file).exists());
    }

    #[test]
    fn catalog_contains_four_models_with_distinct_ids_and_patches() {
        assert_eq!(CATALOG.len(), 4);
        for spec in CATALOG {
            assert!(find_spec(spec.id).is_some());
            let patch = managed_patch_for(spec.id, None).unwrap();
            assert!(patch.contains(&format!("grammar/language: {}", spec.id)));
            assert!(!spec.description.is_empty());
        }
        assert!(
            managed_patch_for(WANXIANG_HANS_ID, None)
                .unwrap()
                .contains("collocation_penalty: -14")
        );
        assert!(
            !managed_patch_for(OCTAGRAM_HANS_ID, None)
                .unwrap()
                .contains("collocation_penalty:")
        );
    }

    #[tokio::test]
    #[cfg(not(target_os = "ios"))]
    async fn switching_between_multiple_grammar_models_updates_runtime_cleanly() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        use crate::scheme_host::tests::AddonHost;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, "builtin/keytao").unwrap();
        fs::create_dir_all(&runtime).unwrap();

        for id in [WANXIANG_HANS_ID, OCTAGRAM_HANS_ID] {
            let spec = find_spec(id).unwrap();
            let path = root.join(store_relative_path(spec.file_name));
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(&path, valid_test_gram_bytes(format!("fixture-{id}").as_bytes())).unwrap();
            let (sha256, size) = wanxiang::fingerprint(&path).unwrap();
            write_model_manifest(
                root,
                spec,
                Some(&GrammarModel::from_file(
                    "LTS".into(),
                    size,
                    sha256,
                    &path,
                )),
            )
            .unwrap();
        }
        // Downloaded models live under models/, never directly in the Rime root.
        assert!(!root.join("wanxiang-lts-zh-hans.gram").exists());
        assert!(!root.join("zh-hans-t-essay-bgw.gram").exists());
        // Before enabling on builtin/keytao, neither model is linked into its runtime.
        assert!(!runtime.join("wanxiang-lts-zh-hans.gram").exists());
        assert!(!runtime.join("zh-hans-t-essay-bgw.gram").exists());

        let compiled_lang = || -> Option<String> {
            let build = RuntimeDirs::build_dir(&runtime).unwrap();
            let doc: serde_yaml::Value = serde_yaml::from_slice(
                &fs::read(build.join("keytao.schema.yaml")).unwrap(),
            )
            .unwrap();
            doc["grammar"]["language"].as_str().map(str::to_owned)
        };

        let overview = set_package_model(&host.core, "builtin/keytao", Some(OCTAGRAM_HANS_ID), &host)
            .await
            .unwrap();
        assert_eq!(
            overview.package_models.get("builtin/keytao").map(String::as_str),
            Some(OCTAGRAM_HANS_ID)
        );
        assert_eq!(
            compiled_lang().as_deref(),
            Some("../../../models/zh-hans-t-essay-bgw")
        );
        assert!(!runtime.join("zh-hans-t-essay-bgw.gram").exists());
        assert!(!runtime.join("wanxiang-lts-zh-hans.gram").exists());

        // Switching to Wanxiang Hans updates the compiled relative path without copying into runtime/.
        let overview = set_package_model(&host.core, "builtin/keytao", Some(WANXIANG_HANS_ID), &host)
            .await
            .unwrap();
        assert_eq!(
            overview.package_models.get("builtin/keytao").map(String::as_str),
            Some(WANXIANG_HANS_ID)
        );
        assert_eq!(
            compiled_lang().as_deref(),
            Some("../../../models/wanxiang-lts-zh-hans")
        );
        assert!(!runtime.join("wanxiang-lts-zh-hans.gram").exists());
        assert!(!runtime.join("zh-hans-t-essay-bgw.gram").exists());

        // Disabling clears grammar/language cleanly.
        let overview = set_package_model(&host.core, "builtin/keytao", None, &host)
            .await
            .unwrap();
        assert!(!overview.package_models.contains_key("builtin/keytao"));
        assert!(compiled_lang().as_deref().unwrap_or_default().is_empty());
        assert!(!runtime.join("wanxiang-lts-zh-hans.gram").exists());
        // Model remains stored under models/ and is never placed at root/.
        assert!(root.join(store_relative_path("wanxiang-lts-zh-hans.gram")).is_file());
        assert!(!root.join("wanxiang-lts-zh-hans.gram").exists());
    }

    #[test]
    #[cfg(not(target_os = "ios"))]
    fn legacy_root_migration_preserves_a_user_replacement() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let spec = find_spec(OCTAGRAM_HANS_ID).unwrap();
        let legacy = root.join(spec.file_name);
        fs::write(&legacy, b"old managed model").unwrap();
        let (sha256, size) = wanxiang::fingerprint(&legacy).unwrap();
        write_model_manifest(root, spec, Some(&GrammarModel::from_file("fixture".into(), size, sha256, &legacy))).unwrap();
        fs::write(&legacy, b"personal model").unwrap();
        migrate_legacy_root_model(root, spec.file_name, spec.manifest_file);
        assert_eq!(fs::read(legacy).unwrap(), b"personal model");
        assert!(!root.join(store_relative_path(spec.file_name)).exists());
    }

    #[tokio::test]
    #[cfg(not(target_os = "ios"))]
    async fn failed_uninstall_keeps_selected_package_and_shared_model_for_retry() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        use crate::scheme_host::tests::AddonHost;
        use std::sync::atomic::Ordering;
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();
        let key = "builtin/keytao";
        let runtime = RuntimeDirs::isolated_user_data_dir(root, key).unwrap();
        fs::create_dir_all(&runtime).unwrap();
        let spec = find_spec(OCTAGRAM_HANS_ID).unwrap();
        let shared = root.join(store_relative_path(spec.file_name));
        fs::create_dir_all(shared.parent().unwrap()).unwrap();
        fs::write(&shared, valid_test_gram_bytes(b"installed fixture")).unwrap();
        let (sha256, size) = wanxiang::fingerprint(&shared).unwrap();
        write_model_manifest(root, spec, Some(&GrammarModel::from_file("local".into(), size, sha256, &shared))).unwrap();
        manage_model(&host.core, spec.id, true, &host).await.unwrap();
        set_package_model(&host.core, key, Some(spec.id), &host).await.unwrap();
        host.fail_deploys.store(1, Ordering::SeqCst);
        assert!(manage_model(&host.core, spec.id, false, &host).await.is_err());
        assert!(!crate::runtime_materialize::pending_model_deployments(root).unwrap().contains(key));
        assert!(read_model_manifest(root, spec).unwrap().is_some());
        assert!(shared.is_file() && !runtime.join(spec.file_name).exists());
        assert_eq!(crate::runtime_materialize::package_grammar_model(root, key).unwrap().as_deref(), Some(spec.id));
        let overview = manage_model(&host.core, spec.id, false, &host).await.unwrap();
        assert!(!overview.package_models.contains_key(key));
        assert!(!shared.exists() && !runtime.join(spec.file_name).exists());
    }

    #[test]
    #[cfg(not(target_os = "ios"))]
    fn unselected_package_never_auto_links_models_from_store() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("bundled");
        fs::create_dir_all(&bundled).unwrap();
        let model = root.join(store_relative_path("zh-hans-t-essay-bgw.gram"));
        fs::create_dir_all(model.parent().unwrap()).unwrap();
        fs::write(&model, valid_test_gram_bytes(b"fixture-bgw")).unwrap();

        let runtime = RuntimeDirs::isolated_user_data_dir(root, "local-demo").unwrap();
        let mut sources = BTreeMap::new();
        sources.insert(
            "demo.schema.yaml".to_owned(),
            b"schema:\n  schema_id: demo\ngrammar:\n  language: zh-hans-t-essay-bgw\n".to_vec(),
        );
        sources.insert(
            "default.custom.yaml".to_owned(),
            b"patch:\n  schema_list:\n    - schema: demo\n".to_vec(),
        );
        crate::runtime_materialize::prepare_runtime_for_test(
            root,
            &bundled,
            "local-demo",
            sources,
            None,
            None,
        )
        .unwrap();
        // Because package_grammar_models has no entry for local-demo, the model must not be linked.
        assert!(!runtime.join("zh-hans-t-essay-bgw.gram").exists());
        assert!(!root.join("zh-hans-t-essay-bgw.gram").exists());
    }

    #[test]
    fn structural_model_validator_checks_gram_and_safetensors_headers_and_lengths() {
        let dir = tempfile::tempdir().unwrap();

        // --- .gram structural cases ---
        let full_gram = if let Some(real_path) = std::env::var_os("KEYTAO_TEST_REAL_GRAM") {
            fs::read(real_path).expect("read real .gram model")
        } else {
            valid_test_gram_bytes(&vec![0x5Au8; 4096])
        };
        let gram = dir.path().join("model.gram");

        // 1. Full file -> intact
        fs::write(&gram, &full_gram).unwrap();
        assert!(is_model_file_intact(&gram), "full .gram must be intact");

        // 2. Cut by 1 byte -> damaged
        fs::write(&gram, &full_gram[..full_gram.len() - 1]).unwrap();
        assert!(!is_model_file_intact(&gram), ".gram cut by 1 byte must be damaged");

        // 3. Cut in the middle -> damaged
        fs::write(&gram, &full_gram[..full_gram.len() / 2]).unwrap();
        assert!(!is_model_file_intact(&gram), ".gram cut in middle must be damaged");

        // 4. Only a header (44 bytes) -> damaged
        fs::write(&gram, &full_gram[..GRAM_HEADER_SIZE]).unwrap();
        assert!(!is_model_file_intact(&gram), ".gram header only must be damaged");

        // 5. Empty -> damaged
        fs::write(&gram, b"").unwrap();
        assert!(!is_model_file_intact(&gram), "empty .gram must be damaged");

        // 6. Text file -> damaged
        fs::write(&gram, b"not a real grammar database at all, just plain text\n").unwrap();
        assert!(!is_model_file_intact(&gram), "text .gram must be damaged");

        // 7. Extra bytes at the end -> intact (verified accepted by real librime-octagram)
        let mut with_extra = full_gram.clone();
        with_extra.extend_from_slice(b"EXTRA-BYTES");
        fs::write(&gram, &with_extra).unwrap();
        assert!(is_model_file_intact(&gram), ".gram with extra trailing bytes must be intact");

        // 8. Zero double_array_size or invalid offset (<4) -> damaged
        let mut zero_units = valid_test_gram_bytes(b"abcd");
        zero_units[36..40].copy_from_slice(&0u32.to_le_bytes());
        fs::write(&gram, &zero_units).unwrap();
        assert!(!is_model_file_intact(&gram), ".gram with 0 units must be damaged");

        let mut bad_offset = valid_test_gram_bytes(b"abcd");
        bad_offset[40..44].copy_from_slice(&0i32.to_le_bytes());
        fs::write(&gram, &bad_offset).unwrap();
        assert!(!is_model_file_intact(&gram), ".gram with offset=0 must be damaged");

        // --- .safetensors structural cases ---
        let st = dir.path().join("sentence-model.safetensors");
        let full_st = valid_test_safetensors_bytes(&vec![0x11u8; 256]);

        fs::write(&st, &full_st).unwrap();
        assert!(is_model_file_intact(&st), "full .safetensors must be intact");

        fs::write(&st, &full_st[..full_st.len() - 1]).unwrap();
        assert!(!is_model_file_intact(&st), ".safetensors cut by 1 byte must be damaged");

        fs::write(&st, &full_st[..full_st.len() / 2]).unwrap();
        assert!(!is_model_file_intact(&st), ".safetensors cut in middle must be damaged");

        let hdr_len = u64::from_le_bytes(full_st[..8].try_into().unwrap()) as usize;
        fs::write(&st, &full_st[..8 + hdr_len]).unwrap();
        assert!(!is_model_file_intact(&st), ".safetensors header only must be damaged");

        fs::write(&st, b"").unwrap();
        assert!(!is_model_file_intact(&st), "empty .safetensors must be damaged");

        fs::write(&st, b"plain text not safetensors").unwrap();
        assert!(!is_model_file_intact(&st), "text .safetensors must be damaged");

        let mut st_extra = full_st.clone();
        st_extra.extend_from_slice(b"EXTRA");
        fs::write(&st, &st_extra).unwrap();
        assert!(is_model_file_intact(&st), ".safetensors with trailing bytes must be intact");

        // Empty JSON object (no tensors) -> damaged
        let mut empty_tensors = Vec::new();
        empty_tensors.extend_from_slice(&2u64.to_le_bytes());
        empty_tensors.extend_from_slice(b"{}");
        fs::write(&st, &empty_tensors).unwrap();
        assert!(!is_model_file_intact(&st), ".safetensors with no tensors must be damaged");
    }
}
