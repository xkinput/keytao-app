use super::*;
use librime_sys::{rime_get_api, RimeApi, RimeConfig, RimeLeversApi, RimeUserDictIterator};
use std::collections::{HashMap, HashSet};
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
    let export_path = CString::new(export_path.to_string_lossy().as_bytes())
        .map_err(|_| "user-dictionary export path contains a NUL byte".to_string())?;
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

fn active_user_dictionary_text(line: &str) -> Option<String> {
    if line.starts_with('#') {
        return None;
    }
    let mut fields = line.split('\t');
    let first = fields.next()?;
    let second = fields.next()?;
    let metadata = fields.next()?;
    let legacy_commits = metadata
        .split_whitespace()
        .find_map(|field| field.strip_prefix("c="));
    let (text, commits) = if let Some(commits) = legacy_commits {
        (second, commits.parse::<i64>().ok()?)
    } else {
        (first, metadata.trim().parse::<i64>().ok()?)
    };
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
