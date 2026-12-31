use super::*;
use librime_sys::{rime_get_api, RimeApi, RimeConfig, RimeLeversApi, RimeUserDictIterator};
use std::collections::{BTreeSet, HashMap, HashSet};
use std::ffi::CString;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{LazyLock, Mutex};

pub(super) struct UserDictionaryCache {
    pub(super) user_data_dir: Option<PathBuf>,
    pub(super) entries: HashMap<String, HashSet<String>>,
    pub(super) source_available: bool,
}

pub(super) static USER_DICTIONARY_CACHE: LazyLock<Mutex<UserDictionaryCache>> =
    LazyLock::new(|| {
        Mutex::new(UserDictionaryCache {
            user_data_dir: None,
            entries: HashMap::new(),
            source_available: false,
        })
    });

pub(super) fn schema_user_dictionary_names_locked(schema_id: &str) -> Vec<String> {
    let Ok(schema_id) = CString::new(schema_id) else {
        return Vec::new();
    };
    unsafe {
        let api = rime_get_api();
        let Some(schema_open) = rime_api_member!(api, schema_open) else {
            return Vec::new();
        };
        let Some(config_close) = rime_api_member!(api, config_close) else {
            return Vec::new();
        };
        let mut config: RimeConfig = std::mem::zeroed();
        if schema_open(schema_id.as_ptr(), &mut config) == 0 {
            return Vec::new();
        }

        let mut namespaces = vec!["translator".to_owned()];
        for component in config_string_list_locked(&mut config, "engine/translators") {
            if let Some((_, namespace)) = component.split_once('@') {
                let namespace = namespace.trim();
                if !namespace.is_empty() {
                    namespaces.push(namespace.to_owned());
                }
            }
        }

        let mut names = Vec::new();
        for namespace in namespaces {
            if config_bool_locked(&mut config, &format!("{namespace}/enable_user_dict"))
                == Some(false)
            {
                continue;
            }
            let explicit_user_dict =
                config_string_locked(&mut config, &format!("{namespace}/user_dict"));
            let name = explicit_user_dict.or_else(|| {
                config_string_locked(&mut config, &format!("{namespace}/dictionary"))
                    .and_then(|name| name.split('.').next().map(str::to_owned))
            });
            if let Some(name) = name.filter(|name| name != "disabled") {
                if !names.contains(&name) {
                    names.push(name);
                }
            }
        }
        config_close(&mut config);
        names
    }
}

pub(super) fn user_dictionary_cache_available_for(user_data_dir: Option<&Path>) -> bool {
    let cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
    cache.source_available && cache.user_data_dir.as_deref() == user_data_dir
}

pub(super) fn initialize_user_dictionary_cache(user_data_dir: &Path) {
    let result = if engine_capabilities().candidate_deletion {
        load_user_dictionary_entries()
    } else {
        Err("librime has no delete_candidate_on_current_page entry point".into())
    };
    let mut cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
    cache.user_data_dir = Some(user_data_dir.to_path_buf());
    match result {
        Ok(entries) => {
            cache.entries = entries;
            cache.source_available = true;
        }
        Err(error) => {
            cache.entries.clear();
            cache.source_available = false;
            log_user_dictionary_degrade(&error);
        }
    }
}

pub(super) fn clear_user_dictionary_cache() {
    let mut cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
    cache.user_data_dir = None;
    cache.entries.clear();
    cache.source_available = false;
}

fn load_user_dictionary_entries() -> Result<HashMap<String, HashSet<String>>, String> {
    static EXPORT_SEQUENCE: AtomicU64 = AtomicU64::new(0);

    let dictionary_names = {
        let _rime = rime_api_lock();
        // SAFETY: the librime lock is held and the module/API pointers are
        // checked before any function pointer is called.
        let levers = unsafe { user_dictionary_api_locked()? };
        let mut iterator: RimeUserDictIterator = unsafe { std::mem::zeroed() };
        let iterator_init = unsafe { (*levers).user_dict_iterator_init.unwrap() };
        let iterator_destroy = unsafe { (*levers).user_dict_iterator_destroy.unwrap() };
        let next_user_dict = unsafe { (*levers).next_user_dict.unwrap() };
        if unsafe { iterator_init(&mut iterator) } == 0 {
            return Ok(HashMap::new());
        }
        let mut dictionary_names = Vec::new();
        loop {
            let dictionary_name = unsafe { next_user_dict(&mut iterator) };
            if dictionary_name.is_null() {
                break;
            }
            if let Some(dictionary_name) = cstr_to_str(dictionary_name) {
                dictionary_names.push(dictionary_name);
            }
        }
        unsafe { iterator_destroy(&mut iterator) };
        dictionary_names
    };

    let mut result = HashMap::new();
    for dictionary_name in dictionary_names {
        let sequence = EXPORT_SEQUENCE.fetch_add(1, Ordering::Relaxed);
        let export_path = std::env::temp_dir().join(format!(
            ".keytao-candidate-source-{}-{sequence}.txt",
            std::process::id()
        ));
        let export_file = UserDictionaryExportFile(export_path);
        export_user_dictionary(&dictionary_name, &export_file.0)?;
        // Export is the only librime operation. Reading and parsing the
        // potentially large text file must not monopolize RIME_API_LOCK.
        let contents = std::fs::read_to_string(&export_file.0).map_err(|error| {
            format!("could not read exported user dictionary {dictionary_name}: {error}")
        })?;
        result.insert(
            dictionary_name,
            contents
                .lines()
                .filter_map(active_user_dictionary_text)
                .collect(),
        );
    }
    Ok(result)
}

struct UserDictionaryExportFile(PathBuf);

impl Drop for UserDictionaryExportFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

fn export_user_dictionary(dictionary_name: &str, export_path: &Path) -> Result<(), String> {
    let dictionary_name = CString::new(dictionary_name)
        .map_err(|_| "user-dictionary name contains a NUL byte".to_string())?;
    let export_path = crate::runtime_dirs::librime_cstring(export_path, "user-dictionary export")?;
    let _rime = rime_api_lock();
    // SAFETY: the librime lock is held and the API was validated before use.
    let levers = unsafe { user_dictionary_api_locked()? };
    let export = unsafe { (*levers).export_user_dict.unwrap() };
    let exported = unsafe { export(dictionary_name.as_ptr(), export_path.as_ptr()) };
    if exported < 0 {
        Err(format!(
            "levers failed to export user dictionary {}",
            dictionary_name.to_string_lossy()
        ))
    } else {
        Ok(())
    }
}

unsafe fn user_dictionary_api_locked() -> Result<*const RimeLeversApi, String> {
    let api = rime_get_api();
    let find_module =
        rime_api_member!(api, find_module).ok_or("librime has no find_module entry point")?;
    let module_name = CString::new("levers").expect("static string has no NUL");
    let module = find_module(module_name.as_ptr());
    if module.is_null() {
        return Err("librime levers module is not registered".into());
    }
    let get_api = (*module)
        .get_api
        .ok_or("librime levers module has no get_api entry point")?;
    let levers = get_api() as *const RimeLeversApi;
    if levers.is_null() {
        return Err("librime levers module returned a null API".into());
    }
    for (available, name) in [
        (
            (*levers).user_dict_iterator_init.is_some(),
            "user_dict_iterator_init",
        ),
        (
            (*levers).user_dict_iterator_destroy.is_some(),
            "user_dict_iterator_destroy",
        ),
        ((*levers).next_user_dict.is_some(), "next_user_dict"),
        ((*levers).export_user_dict.is_some(), "export_user_dict"),
    ] {
        if !available {
            return Err(format!("librime levers module has no {name} entry point"));
        }
    }
    Ok(levers)
}

fn log_user_dictionary_degrade(error: &str) {
    static LOGGED: AtomicBool = AtomicBool::new(false);
    if !LOGGED.swap(true, Ordering::AcqRel) {
        eprintln!("KeyTao: user-dictionary candidate classification unavailable: {error}");
    }
}

/// Strict cross-platform dictionary name check (M11): rejects path traversal,
/// Windows illegal characters, control characters, trailing dots/spaces, and
/// Windows reserved device names (`CON`, `PRN`, `AUX`, `NUL`, `COM1`..`COM9`,
/// `LPT1`..`LPT9`).
pub fn is_valid_user_dict_name(name: &str) -> bool {
    if name.is_empty()
        || name.len() > 128
        || name.starts_with('.')
        || name.ends_with('.')
        || name.ends_with(' ')
        || name.contains("..")
    {
        return false;
    }
    if name.bytes().any(|b| {
        b < 0x20
            || b == 0x7f
            || matches!(
                b,
                b'/' | b'\\' | b':' | b'*' | b'?' | b'"' | b'<' | b'>' | b'|'
            )
    }) {
        return false;
    }
    let stem = name.split('.').next().unwrap_or(name);
    let is_win_device = stem.eq_ignore_ascii_case("CON")
        || stem.eq_ignore_ascii_case("PRN")
        || stem.eq_ignore_ascii_case("AUX")
        || stem.eq_ignore_ascii_case("NUL")
        || (stem.len() == 4
            && (stem[..3].eq_ignore_ascii_case("COM") || stem[..3].eq_ignore_ascii_case("LPT"))
            && matches!(stem.as_bytes()[3], b'1'..=b'9'));
    !is_win_device
}

fn existing_userdb_names(runtime_root: &Path) -> BTreeSet<String> {
    let mut names = BTreeSet::new();
    let Ok(entries) = std::fs::read_dir(runtime_root) else {
        return names;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if let Some(stem) = name_str.strip_suffix(".userdb") {
            if is_valid_user_dict_name(stem) && entry.path().is_dir() {
                names.insert(stem.to_owned());
            }
        }
    }
    names
}

fn schema_user_dictionaries_from_yaml(path: &Path) -> Vec<String> {
    let Ok(text) = std::fs::read_to_string(path) else {
        return Vec::new();
    };
    let Ok(serde_yaml::Value::Mapping(root)) = serde_yaml::from_str::<serde_yaml::Value>(&text)
    else {
        return Vec::new();
    };
    let mut namespaces = vec!["translator".to_owned()];
    if let Some(translators) = root
        .get("engine")
        .and_then(|v| v.as_mapping())
        .and_then(|m| m.get("translators"))
        .and_then(|v| v.as_sequence())
    {
        for item in translators {
            if let Some(comp) = item.as_str() {
                if let Some((_, ns)) = comp.split_once('@') {
                    let ns = ns.trim();
                    if !ns.is_empty() && !namespaces.iter().any(|x| x == ns) {
                        namespaces.push(ns.to_owned());
                    }
                }
            }
        }
    }
    let mut names = Vec::new();
    for ns in namespaces {
        let Some(map) = root.get(&ns).and_then(|v| v.as_mapping()) else {
            continue;
        };
        if map.get("enable_user_dict").and_then(|v| v.as_bool()) == Some(false) {
            continue;
        }
        let explicit = map
            .get("user_dict")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        let name = explicit.or_else(|| {
            map.get("dictionary")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .and_then(|s| s.split('.').next())
                .map(str::to_owned)
        });
        if let Some(name) = name.filter(|n| n != "disabled" && is_valid_user_dict_name(n)) {
            if !names.contains(&name) {
                names.push(name);
            }
        }
    }
    names
}

fn runtime_schema_ids(runtime_root: &Path) -> BTreeSet<String> {
    let mut ids: BTreeSet<String> = parse_schema_list_from_dir(runtime_root)
        .into_iter()
        .collect();
    for info in deployed_schemas(runtime_root) {
        ids.insert(info.id);
    }
    ids
}

/// Collect dictionaries belonging to the active package without starting librime
/// (existing `*.userdb` folders plus configured schema translator dictionaries).
pub fn active_package_user_dictionaries(runtime_root: &Path) -> BTreeSet<String> {
    let mut dicts = existing_userdb_names(runtime_root);
    let build_dir = runtime_root.join("build");
    for schema_id in runtime_schema_ids(runtime_root) {
        for candidate in [
            build_dir.join(format!("{schema_id}.schema.yaml")),
            runtime_root.join(format!("{schema_id}.schema.yaml")),
        ] {
            dicts.extend(schema_user_dictionaries_from_yaml(&candidate));
        }
    }
    dicts
}

pub(crate) fn cached_user_dictionary_word_count(runtime_root: &Path) -> Option<u32> {
    let cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
    if !cache.source_available || cache.user_data_dir.as_deref() != Some(runtime_root) {
        return None;
    }
    let total: usize = cache.entries.values().map(HashSet::len).sum();
    Some(total.min(u32::MAX as usize) as u32)
}

/// Copy `<dict>.userdb` directories from `src_root` into `dst_root`, skipping `LOCK`.
/// When `hard_link_ldb` is true, immutable `.ldb` files are hard-linked (falling
/// back to copying if links are unsupported); all other files are copied.
pub(crate) fn copy_userdb_dirs(
    src_root: &Path,
    dst_root: &Path,
    hard_link_ldb: bool,
) -> Result<(), String> {
    crate::memory_mailbox::create_private_dir_all(dst_root)?;
    for dict in existing_userdb_names(src_root) {
        let src_dir = src_root.join(format!("{dict}.userdb"));
        let dst_dir = dst_root.join(format!("{dict}.userdb"));
        crate::memory_mailbox::create_private_dir_all(&dst_dir)?;
        let entries = std::fs::read_dir(&src_dir)
            .map_err(|e| format!("read userdb dir for snapshot: {e}"))?;
        for entry in entries.flatten() {
            let Ok(ft) = entry.file_type() else { continue };
            if !ft.is_file() {
                continue;
            }
            let name = entry.file_name();
            let Some(name_str) = name.to_str() else {
                continue;
            };
            if name_str == "LOCK" {
                continue;
            }
            let src_file = entry.path();
            let dst_file = dst_dir.join(&name);
            let linked = hard_link_ldb
                && name_str.ends_with(".ldb")
                && std::fs::hard_link(&src_file, &dst_file).is_ok();
            if !linked {
                std::fs::copy(&src_file, &dst_file)
                    .map_err(|e| format!("copy userdb file for snapshot: {e}"))?;
            }
        }
    }
    Ok(())
}

pub(crate) fn clear_userdbs_in_dir(runtime_root: &Path) -> Result<(), String> {
    let entries = match std::fs::read_dir(runtime_root) {
        Ok(entries) => entries,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(err) => return Err(format!("read runtime dir for clear: {err}")),
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str.ends_with(".userdb") && entry.path().is_dir() {
            std::fs::remove_dir_all(entry.path())
                .map_err(|err| format!("remove userdb directory: {err}"))?;
        }
    }
    Ok(())
}

pub(crate) fn clear_user_dictionary_cache_entries(runtime_root: &Path) {
    let mut cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
    if cache.user_data_dir.as_deref() == Some(runtime_root) {
        cache.entries.clear();
    }
}

fn prepare_offline_rime_locked() -> Result<(), String> {
    if !*lock_ignore_poison(&RIME_INITIALIZED) {
        return Ok(());
    }
    if PROCESS_RIME.ime_host_active.load(Ordering::Acquire) {
        return Err("Rime IME host is active in this process".into());
    }
    // Shut down non-IME App preview runtime cleanly following the standard
    // lock order (`initialized` -> `reload_barrier` -> `sessions` -> `rime_api_lock`).
    let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
    let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
    if PROCESS_RIME.ime_host_active.load(Ordering::Acquire) {
        return Err("Rime IME host is active in this process".into());
    }
    PROCESS_RIME.drop_live_engines();
    *initialized = None;
    PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
    finalize_rime()
}

unsafe fn backup_all_in_scratch_locked(
    scratch_user_dir: &Path,
    sync_dir: &Path,
    out_dir: &Path,
) -> Result<(), String> {
    let levers = user_dictionary_api_locked()?;
    let backup = (*levers)
        .backup_user_dict
        .ok_or("librime levers module has no backup_user_dict entry point")?;
    crate::memory_mailbox::create_private_dir_all(out_dir)?;
    for dict_name in existing_userdb_names(scratch_user_dir) {
        let c_name = CString::new(dict_name.as_str())
            .map_err(|_| "user dictionary name contains a NUL byte".to_string())?;
        if backup(c_name.as_ptr()) == 0 {
            return Err("librime backup_user_dict failed".into());
        }
        let backup_file = sync_dir.join(format!("{dict_name}.userdb.txt"));
        let bytes = std::fs::read(&backup_file)
            .map_err(|err| format!("read backed-up user dictionary snapshot: {err}"))?;
        crate::write_file_atomic(&out_dir.join(format!("{dict_name}.userdb.txt")), &bytes)
            .map_err(|err| format!("write memory exchange output snapshot: {err}"))?;
    }
    Ok(())
}

fn list_userdb_txt_files(dir: &Path) -> Vec<PathBuf> {
    let mut files = Vec::new();
    let Ok(entries) = std::fs::read_dir(dir) else {
        return files;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_file()
            && path
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.ends_with(".userdb.txt"))
        {
            files.push(path);
        }
    }
    files.sort();
    files
}

/// App-side scratch export & merge: copies `snapshot_dir` (if present) into
/// `scratch_dir/rime_scratch` (never opening or touching any live userdb,
/// `installation.yaml`, or `sync_dir`), exports `out_before/`, runs
/// `prepare_incoming(out_before, in_dir)`, restores `in_dir/*.userdb.txt`,
/// and re-exports `out_after/`.
pub fn export_and_merge_user_dicts_in_scratch<F>(
    control_root: &Path,
    shared_dir: &Path,
    snapshot_dir: Option<&Path>,
    scratch_dir: &Path,
    prepare_incoming: F,
) -> Result<bool, String>
where
    F: FnOnce(&Path, &Path) -> Result<bool, String>,
{
    if crate::deployment_in_progress(control_root) {
        return Err("Rime deployment is busy".into());
    }
    let scratch_user = scratch_dir.join("rime_scratch");
    let scratch_sync = scratch_dir.join("sync");
    let scratch_log = scratch_dir.join("log");
    let out_before = scratch_dir.join("out_before");
    let out_after = scratch_dir.join("out_after");
    let in_dir = scratch_dir.join("in");
    for d in [
        &scratch_user,
        &scratch_sync,
        &scratch_log,
        &out_before,
        &in_dir,
    ] {
        crate::memory_mailbox::create_private_dir_all(d)?;
    }

    if let Some(snap) = snapshot_dir.filter(|p| p.is_dir()) {
        copy_userdb_dirs(snap, &scratch_user, false)?;
    }
    const SCRATCH_INSTALLATION_ID: &str = "keytao-memory-scratch";
    let compatible_sync =
        crate::runtime_dirs::librime_compatible_path(&scratch_sync, "scratch sync")?;
    let sync_scalar = serde_json::to_string(&compatible_sync.to_string_lossy())
        .map_err(|e| format!("encode scratch sync_dir: {e}"))?;
    let install_yaml = format!(
        "distribution_name: KeyTao\ndistribution_code_name: keytao\ninstallation_id: {SCRATCH_INSTALLATION_ID}\nsync_dir: {sync_scalar}\n"
    );
    crate::write_file_atomic(
        &scratch_user.join("installation.yaml"),
        install_yaml.as_bytes(),
    )
    .map_err(|e| format!("write scratch installation.yaml: {e}"))?;

    let _deploy = lock_ignore_poison(&DEPLOY_LOCK);
    prepare_offline_rime_locked()?;
    let _rime = rime_api_lock();
    if *lock_ignore_poison(&RIME_INITIALIZED) {
        return Err("Rime runtime is busy".into());
    }
    let scratch_dirs = RuntimeDirs::flat(&scratch_user, shared_dir);
    setup_rime(&scratch_dirs, &scratch_log, false, &scratch_user)?;
    *lock_ignore_poison(&RIME_INITIALIZED) = true;

    let outcome = (|| -> Result<bool, String> {
        unsafe {
            let api = rime_get_api();
            let initialize_deployer = rime_api_member!(api, deployer_initialize)
                .ok_or("librime deployer_initialize API is unavailable")?;
            let run_task =
                rime_api_member!(api, run_task).ok_or("librime run_task API is unavailable")?;
            initialize_deployer(std::ptr::null_mut());
            let _ = run_task(c"installation_update".as_ptr());
        }
        let sync_sub = scratch_sync.join(SCRATCH_INSTALLATION_ID);

        unsafe {
            backup_all_in_scratch_locked(&scratch_user, &sync_sub, &out_before)?;
        }

        let has_incoming = prepare_incoming(&out_before, &in_dir)?;
        if has_incoming {
            unsafe {
                let levers = user_dictionary_api_locked()?;
                let restore = (*levers)
                    .restore_user_dict
                    .ok_or("librime levers module has no restore_user_dict entry point")?;
                for path in list_userdb_txt_files(&in_dir) {
                    let Some(dict) = path
                        .file_name()
                        .and_then(|n| n.to_str())
                        .and_then(|n| n.strip_suffix(".userdb.txt"))
                    else {
                        continue;
                    };
                    if !is_valid_user_dict_name(dict) {
                        continue;
                    }
                    let c_path = crate::runtime_dirs::librime_cstring(&path, "snapshot restore")?;
                    if restore(c_path.as_ptr()) == 0 {
                        return Err("librime restore_user_dict failed".into());
                    }
                }
                backup_all_in_scratch_locked(&scratch_user, &sync_sub, &out_after)?;
            }
        }
        Ok(has_incoming)
    })();

    let fin = finalize_rime();
    match (outcome, fin) {
        (Ok(v), Ok(())) => Ok(v),
        (Err(e), _) => Err(e),
        (Ok(_), Err(e)) => Err(e),
    }
}

fn part_dict_name(content: &str) -> Option<String> {
    for line in content.lines().take(16) {
        if let Some(rest) = line.strip_prefix("#@/db_name\t") {
            let name = rest.trim();
            if is_valid_user_dict_name(name) {
                return Some(name.to_owned());
            }
        }
    }
    None
}

fn parse_user_dictionary_line(line: &str) -> Option<(&str, i64)> {
    if line.starts_with('#') || line.is_empty() {
        return None;
    }
    let mut fields = line.split('\t');
    let first = fields.next()?;
    let second = fields.next()?;
    let metadata = fields.next()?;
    if let Some(commits) = metadata
        .split_whitespace()
        .find_map(|field| field.strip_prefix("c="))
    {
        Some((second, commits.parse::<i64>().ok()?))
    } else {
        Some((first, metadata.trim().parse::<i64>().ok()?))
    }
}

fn update_user_dictionary_cache_from_part(runtime_root: &Path, dict_name: &str, content: &str) {
    let mut cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
    if !cache.source_available || cache.user_data_dir.as_deref() != Some(runtime_root) {
        return;
    }
    let set = cache.entries.entry(dict_name.to_owned()).or_default();
    for line in content.lines() {
        if let Some((text, commits)) = parse_user_dictionary_line(line) {
            if commits > 0 && !text.is_empty() {
                set.insert(text.to_owned());
            } else if commits <= 0 {
                set.remove(text);
            }
        }
    }
}

/// IME-side take-in: restore ONE part file onto the live dictionary after live
/// engines have been dropped. No `installation_update`, no `backup_user_dict`,
/// no full `USER_DICTIONARY_CACHE` re-export.
pub(crate) fn import_user_dict_part_in_ime(
    runtime_root: &Path,
    part_path: &Path,
    active_dicts: &BTreeSet<String>,
) -> Result<(), String> {
    let content =
        std::fs::read_to_string(part_path).map_err(|e| format!("read memory import part: {e}"))?;
    let dict_name =
        part_dict_name(&content).ok_or_else(|| "invalid memory import part header".to_string())?;
    if !active_dicts.contains(&dict_name) {
        return Ok(());
    }
    let _deploy = lock_ignore_poison(&DEPLOY_LOCK);
    let _rime = rime_api_lock();
    unsafe {
        let levers = user_dictionary_api_locked()?;
        let restore = (*levers)
            .restore_user_dict
            .ok_or("librime levers module has no restore_user_dict entry point")?;
        let c_path = crate::runtime_dirs::librime_cstring(part_path, "memory import part")?;
        if restore(c_path.as_ptr()) == 0 {
            return Err("librime restore_user_dict failed".into());
        }
    }
    update_user_dictionary_cache_from_part(runtime_root, &dict_name, &content);
    Ok(())
}

fn active_user_dictionary_text(line: &str) -> Option<String> {
    let (text, commits) = parse_user_dictionary_line(line)?;
    (commits >= 0 && !text.is_empty()).then(|| text.to_owned())
}

#[cfg(test)]
mod tests {
    use super::active_user_dictionary_text;

    #[test]
    fn user_dictionary_snapshot_excludes_deleted_tombstones() {
        assert_eq!(
            active_user_dictionary_text("你好\tni hao\t3"),
            Some("你好".to_owned())
        );
        assert_eq!(active_user_dictionary_text("你好\tni hao\t-3"), None);
        assert_eq!(
            active_user_dictionary_text("ni hao \t你好\tc=3 d=1.5 t=8"),
            Some("你好".to_owned())
        );
        assert_eq!(active_user_dictionary_text("#@/tick\t8"), None);
    }
}
