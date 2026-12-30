use super::*;
use crate::runtime_log::Level;
use librime_sys::{rime_get_api, RimeApi};
use std::ffi::{c_char, CStr, CString};
use std::path::{Path, PathBuf};
use std::time::Instant;

#[cfg(test)]
pub fn setup_only(user_data_dir: String, shared_data_dir: String) -> Result<(), String> {
    setup_only_for_process(user_data_dir, shared_data_dir, DeployProcess::InProcess)
}

#[cfg(test)]
pub(super) fn setup_only_for_process(
    user_data_dir: String,
    shared_data_dir: String,
    process: DeployProcess,
) -> Result<(), String> {
    let control_root = Path::new(&user_data_dir);
    let dirs = RuntimeDirs::resolve(control_root, Path::new(&shared_data_dir))?;
    setup_resolved_runtime(control_root, &dirs, process)
}

pub(crate) fn setup_resolved_runtime(
    control_root: &Path,
    dirs: &RuntimeDirs,
    process: DeployProcess,
) -> Result<(), String> {
    runtime_log::init_for_engine(control_root);
    let started = runtime_log::enabled(Level::Info).then(Instant::now);
    crate::rt_log!(Level::Info, "rime", "setup_start");
    let initialized_now = {
        let _rime = rime_api_lock();
        if dirs.active_package_key.is_none() {
            regenerate_rime_lua_for_ime(control_root);
        }
        let mut initialized = lock_ignore_poison(&RIME_INITIALIZED);
        if *initialized {
            false
        } else {
            initialize_rime(control_root, dirs, false)?;
            *initialized = true;
            true
        }
    };
    if initialized_now && process.needs_user_dictionary_cache() {
        initialize_user_dictionary_cache(&dirs.user_data_dir);
    }
    if let Some(started) = started {
        crate::rt_log!(
            Level::Info,
            "rime",
            "setup_end",
            dur_ms = started.elapsed().as_secs_f64() * 1000.0,
            initialized = initialized_now,
            librime = librime_runtime_version()
        );
    }
    Ok(())
}

/// Tear librime down, leaving the process without an instance.
///
/// Only for callers that already drained every live engine — see
/// [`crate::reinitialize`], the entry point that does.
pub(crate) fn finalize_rime() -> Result<(), String> {
    {
        let _rime = rime_api_lock();
        PROCESS_RIME.clear_backend_pool();
        backend::clear_validated_compiled_schemas();
        learning_rime::on_before_finalize_rime();
        let mut initialized = lock_ignore_poison(&RIME_INITIALIZED);
        if !*initialized {
            clear_user_dictionary_cache();
            return Ok(());
        }
        unsafe {
            let api = rime_get_api();
            let finalize = (*api)
                .finalize
                .ok_or("librime finalize API is unavailable")?;
            finalize();
        }
        *initialized = false;
        *lock_ignore_poison(&RIME_USER_DATA_DIR) = None;
        *lock_ignore_poison(&RIME_RUNTIME_DIRS) = None;
        #[cfg(windows)]
        drop(lock_ignore_poison(&RIME_BUILD_READER).take());
    }
    clear_user_dictionary_cache();
    Ok(())
}

/// Finalize librime and initialize it again.
///
/// librime caches compiled config, tables and prisms behind `weak_ptr`s that
/// are only re-read once the last reference is gone, so reloading after a
/// deployment means tearing the whole engine down. Callers must have dropped
/// every live session first, otherwise the sessions outlive their engine —
/// which is why the crate-level [`crate::reinitialize`] is the only public
/// way in.
pub(crate) fn reinitialize_rime(
    user_data_dir: String,
    shared_data_dir: String,
) -> Result<(), String> {
    let control_root = Path::new(&user_data_dir);
    let dirs = RuntimeDirs::resolve(control_root, Path::new(&shared_data_dir))?;
    reinitialize_resolved_runtime(control_root, &dirs)
}

pub(crate) fn reinitialize_resolved_runtime(
    control_root: &Path,
    dirs: &RuntimeDirs,
) -> Result<(), String> {
    {
        let _rime = rime_api_lock();
        if dirs.active_package_key.is_none() {
            regenerate_rime_lua_for_ime(control_root);
        }
        finalize_rime()?;
        let mut initialized = lock_ignore_poison(&RIME_INITIALIZED);
        initialize_rime(control_root, dirs, false)?;
        *initialized = true;
    }
    initialize_user_dictionary_cache(&dirs.user_data_dir);
    Ok(())
}

pub(super) fn initialize_rime(
    control_root: &Path,
    dirs: &RuntimeDirs,
    deployer_only: bool,
) -> Result<(), String> {
    #[cfg(windows)]
    let build_reader = isolated_deploy::VersionedBuildReader::acquire(dirs)?;
    let user_dir = dirs.user_data_dir.as_path();
    let lua_prepared = !lock_ignore_poison(&PROCESS_RIME.lua_retry_after)
        .as_ref()
        .is_some_and(|(root, _)| root == control_root);
    *lock_ignore_poison(&RIME_LUA_SIGNATURE) = lua_prepared
        .then(|| {
            rime_lua::signature_for_runtime(control_root, dirs)
                .ok()
                .flatten()
        })
        .flatten();
    *lock_ignore_poison(&RIME_DEPLOYMENT_SIGNATURE) =
        ReloadStamp::signature_at(&dirs.staging_dir.join(DEPLOYED_FILE));
    patch_neutral_grammar(user_dir);
    let log_dir = rime_log_dir(control_root);

    let _ = std::fs::create_dir_all(&dirs.staging_dir);
    if dirs.active_package_key.is_none() {
        let _ = std::fs::create_dir_all(&dirs.prebuilt_data_dir);
    }
    let _ = std::fs::create_dir_all(&log_dir);

    if dirs.active_package_key.as_deref().is_some_and(|key| {
        RuntimeDirs::isolated_user_data_dir(control_root, key).as_deref() == Some(user_dir)
    }) {
        ensure_installation_branding(control_root, user_dir);
    }
    setup_rime(dirs, &log_dir.to_string_lossy(), deployer_only, user_dir);
    *lock_ignore_poison(&RIME_RUNTIME_DIRS) = Some(dirs.clone());
    #[cfg(windows)]
    {
        *lock_ignore_poison(&RIME_BUILD_READER) = build_reader;
    }
    Ok(())
}

fn read_control_installation_id(control_root: &Path) -> Option<String> {
    let text = std::fs::read_to_string(control_root.join("installation.yaml")).ok()?;
    let value: serde_yaml::Value = serde_yaml::from_str(&text).ok()?;
    let id = value.as_mapping()?.get("installation_id")?.as_str()?.trim();
    (!id.is_empty()).then(|| id.to_owned())
}

fn patch_installation_id_yaml(
    text: &str,
    mapping: &serde_yaml::Mapping,
    installation_id: &str,
) -> Option<String> {
    let scalar = serde_json::to_string(installation_id).ok()?;
    let newline = if text.contains("\r\n") { "\r\n" } else { "\n" };
    let mut lines = Vec::new();
    let mut replaced = false;
    let mut in_replaced_value = false;
    for line in text.lines() {
        if in_replaced_value
            && line.starts_with(char::is_whitespace)
            && !line.trim_start().starts_with('#')
        {
            continue;
        }
        if !line.trim().is_empty() && !line.trim_start().starts_with('#') {
            in_replaced_value = false;
        }
        let key = line.split_once(':').map(|(key, _)| key);
        if key != Some("installation_id") {
            lines.push(line.to_owned());
            continue;
        }
        replaced = true;
        in_replaced_value = true;
        let comment = yaml_inline_comment(line);
        let suffix = if comment.is_empty() {
            String::new()
        } else {
            format!(" {comment}")
        };
        lines.push(format!("installation_id: {scalar}{suffix}"));
    }
    if !replaced {
        lines.push(format!("installation_id: {scalar}"));
    }
    let patched = format!("{}{newline}", lines.join(newline));
    if serde_yaml::from_str::<serde_yaml::Value>(&patched).ok()
        == Some(serde_yaml::Value::Mapping(mapping.clone()))
    {
        Some(patched)
    } else {
        serde_yaml::to_string(mapping).ok()
    }
}

fn ensure_installation_branding(control_root: &Path, user_dir: &Path) {
    let path = user_dir.join("installation.yaml");
    let inherited_id = read_control_installation_id(control_root);
    let metadata = std::fs::symlink_metadata(&path);
    let missing = metadata
        .as_ref()
        .is_err_and(|error| error.kind() == std::io::ErrorKind::NotFound);
    if missing {
        let mut branding =
            String::from("distribution_name: KeyTao\ndistribution_code_name: keytao\n");
        if let Some(id) = inherited_id.as_deref() {
            if let Ok(scalar) = serde_json::to_string(id) {
                branding.push_str("installation_id: ");
                branding.push_str(&scalar);
                branding.push('\n');
            }
        }
        #[cfg(not(target_os = "android"))]
        let result = schema_switch_request::create_file_atomic(&path, branding.as_bytes());
        #[cfg(target_os = "android")]
        let result = {
            // Android shared storage can reject hard links.
            use std::io::Write;
            std::fs::File::create_new(&path)
                .and_then(|mut file| file.write_all(branding.as_bytes()))
        };
        match result {
            Ok(()) => return,
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(error) => {
                eprintln!("KeyTao: could not write {}: {error}", path.display());
                return;
            }
        }
    }
    let Some(id) = inherited_id else {
        return;
    };
    if !std::fs::symlink_metadata(&path).is_ok_and(|meta| meta.is_file()) {
        return;
    }
    let Ok(text) = std::fs::read_to_string(&path) else {
        return;
    };
    let Ok(value) = serde_yaml::from_str::<serde_yaml::Value>(&text) else {
        return;
    };
    let mut mapping = match value {
        serde_yaml::Value::Null => serde_yaml::Mapping::new(),
        serde_yaml::Value::Mapping(mapping) => mapping,
        _ => return,
    };
    let has_id = match mapping.get("installation_id") {
        None | Some(serde_yaml::Value::Null) => false,
        Some(serde_yaml::Value::String(existing)) => !existing.trim().is_empty(),
        Some(_) => true,
    };
    if has_id {
        return;
    }
    mapping.insert("installation_id".into(), id.clone().into());
    let Some(updated) = patch_installation_id_yaml(&text, &mapping, &id) else {
        return;
    };
    if let Err(error) = crate::write_file_atomic(&path, updated.as_bytes()) {
        eprintln!("KeyTao: could not update {}: {error}", path.display());
    }
}

pub(crate) fn loaded_runtime() -> Option<RuntimeDirs> {
    lock_ignore_poison(&RIME_RUNTIME_DIRS).clone()
}

pub(crate) fn loaded_package_changed(wanted: &RuntimeDirs) -> bool {
    lock_ignore_poison(&RIME_RUNTIME_DIRS)
        .as_ref()
        .is_some_and(|loaded| loaded.active_package_key != wanted.active_package_key)
}

pub(crate) fn loaded_schema_root(control_root: &Path) -> PathBuf {
    lock_ignore_poison(&RIME_RUNTIME_DIRS)
        .as_ref()
        .filter(|dirs| dirs.active_package_key.is_some())
        .map_or_else(
            || control_root.to_path_buf(),
            |dirs| dirs.user_data_dir.clone(),
        )
}

pub(crate) fn loaded_deployment_is_current(dirs: &RuntimeDirs) -> bool {
    if dirs.active_package_key.is_some()
        && lock_ignore_poison(&RIME_RUNTIME_DIRS)
            .as_ref()
            .is_none_or(|loaded| loaded.staging_dir != dirs.staging_dir)
    {
        return false;
    }
    let current = ReloadStamp::signature_at(&dirs.staging_dir.join(DEPLOYED_FILE));
    current.is_some() && *lock_ignore_poison(&RIME_DEPLOYMENT_SIGNATURE) == current
}

pub(crate) fn loaded_lua_is_current(user_dir: &Path) -> bool {
    let signature = match loaded_runtime() {
        Some(dirs) if dirs.active_package_key.is_some() => {
            rime_lua::signature_for_runtime(user_dir, &dirs)
        }
        Some(_) => rime_lua::flat_signature_cached(user_dir),
        None => rime_lua::signature(user_dir),
    };
    signature.is_ok_and(|signature| *lock_ignore_poison(&RIME_LUA_SIGNATURE) == signature)
}

pub(super) fn setup_rime(
    dirs: &RuntimeDirs,
    log_dir: &str,
    deployer_only: bool,
    grammar_user_dir: &Path,
) {
    let configured_log_dir = PathBuf::from(log_dir);
    let use_octagram =
        !deployer_only && wanxiang_grammar_enabled_for_dirs(dirs, grammar_user_dir);
    let log_dir = CString::new(log_dir).expect("valid log dir");
    let distribution_name = CString::new("KeyTao").unwrap();
    let distribution_code_name = CString::new("keytao").unwrap();
    let distribution_version = CString::new("1.0.0").unwrap();
    let module_default = CString::new("default").unwrap();
    let module_lua = CString::new("lua").unwrap();
    let module_octagram = CString::new("octagram").unwrap();
    let mut modules = vec![module_default.as_ptr(), module_lua.as_ptr()];
    if use_octagram {
        modules.push(module_octagram.as_ptr());
    }
    if !deployer_only && unsafe { require_ime_lm_module() } {
        modules.push(c"ime_lm".as_ptr());
    }
    modules.push(std::ptr::null::<c_char>());

    dirs.with_rime_traits(|mut traits| {
        traits.log_dir = log_dir.as_ptr();
        traits.distribution_name = distribution_name.as_ptr();
        traits.distribution_code_name = distribution_code_name.as_ptr();
        traits.distribution_version = distribution_version.as_ptr();
        // glog retains this pointer after setup returns.
        traits.app_name = c"rime.keytao".as_ptr();
        traits.min_log_level = 1;
        traits.modules = if deployer_only {
            std::ptr::null_mut()
        } else {
            modules.as_mut_ptr()
        };

        unsafe {
            if !deployer_only {
                require_levers_module();
                require_lua_module();
                #[cfg(any(not(target_os = "ios"), keytao_ios_octagram))]
                if use_octagram {
                    require_octagram_module();
                }
            }

            let api = rime_get_api();
            {
                let mut setup_complete = lock_ignore_poison(&RIME_SETUP_COMPLETE);
                if !*setup_complete {
                    if let Some(setup) = (*api).setup {
                        prune_rime_logs(&configured_log_dir);
                        setup(&mut traits);
                        *lock_ignore_poison(&RIME_SETUP_LOG_DIR) = Some(configured_log_dir);
                    }
                    *setup_complete = true;
                }
            }
            if deployer_only {
                if let Some(initialize) = (*api).deployer_initialize {
                    initialize(&mut traits);
                }
            } else if let Some(initialize) = (*api).initialize {
                initialize(&mut traits);
            }
            #[cfg(target_os = "android")]
            if let Some(deployer_initialize) = (*api).deployer_initialize {
                traits.modules = std::ptr::null_mut();
                deployer_initialize(&mut traits);
            }
            if let Some(set_notification_handler) = (*api).set_notification_handler {
                set_notification_handler(Some(notification_handler), std::ptr::null_mut());
            }
            *lock_ignore_poison(&RIME_USER_DATA_DIR) = rime_user_data_dir_bytes(api).map(|bytes| {
                (
                    PathBuf::from(dirs.user_data_dir.to_string_lossy().as_ref()),
                    bytes,
                )
            });
        }
    });
}

pub(super) unsafe fn rime_user_data_dir_bytes(api: *const RimeApi) -> Option<Vec<u8>> {
    // Prefer `get_user_data_dir_s` (UTF-8): on Windows the deprecated `get_user_data_dir`
    // calls `std::filesystem::path::string()`, which throws a C++ exception across FFI
    // when the path contains characters outside the system ANSI code page.
    if let Some(get_s) = rime_api_member!(api, get_user_data_dir_s) {
        let mut buffer = vec![0u8; 32 * 1024];
        unsafe { get_s(buffer.as_mut_ptr().cast::<c_char>(), buffer.len()) };
        let len = buffer.iter().position(|&b| b == 0).unwrap_or(buffer.len());
        buffer.truncate(len);
        return Some(buffer);
    }
    let get = rime_api_member!(api, get_user_data_dir)?;
    let current = unsafe { get() };
    (!current.is_null()).then(|| unsafe { CStr::from_ptr(current) }.to_bytes().to_vec())
}

pub(super) unsafe fn rime_shared_data_dir(api: *const RimeApi) -> Option<PathBuf> {
    if let Some(get_s) = rime_api_member!(api, get_shared_data_dir_s) {
        let mut buffer = vec![0u8; 32 * 1024];
        unsafe { get_s(buffer.as_mut_ptr().cast::<c_char>(), buffer.len()) };
        let len = buffer.iter().position(|&b| b == 0).unwrap_or(buffer.len());
        return std::str::from_utf8(&buffer[..len])
            .ok()
            .filter(|s| !s.is_empty())
            .map(PathBuf::from);
    }
    let get = rime_api_member!(api, get_shared_data_dir)?;
    cstr_to_str(unsafe { get() }).map(PathBuf::from)
}
