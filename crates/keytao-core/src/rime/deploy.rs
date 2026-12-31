use super::*;
use crate::runtime_log::Level;
#[cfg(not(target_os = "android"))]
use librime_sys::RimeConfig;
use librime_sys::{rime_get_api, RimeApi};
use rime_api::create_session;
use std::collections::HashSet;
use std::ffi::{c_char, c_void, CStr, CString};
use std::path::{Path, PathBuf};
use std::time::Instant;

fn capture_deployment_log_with_table_dirs(
    user_dir: &Path,
    table_dirs: Vec<PathBuf>,
) -> deployment_log::DeploymentLog {
    // glog keeps the first setup's directory across runtime switches.
    let directory = lock_ignore_poison(&RIME_SETUP_LOG_DIR)
        .clone()
        .unwrap_or_else(|| rime_log_dir(user_dir));
    deployment_log::DeploymentLog::capture_with_table_dirs(directory, table_dirs)
}

fn runtime_table_dirs(dirs: &RuntimeDirs) -> Vec<PathBuf> {
    let mut table_dirs = vec![dirs.staging_dir.clone()];
    if dirs.prebuilt_data_dir != dirs.staging_dir {
        table_dirs.push(dirs.prebuilt_data_dir.clone());
    }
    table_dirs
}

/// Initialize and fully deploy librime.
/// `setup` + `initialize` run only on the first call; subsequent calls only
/// re-run `full_deploy_and_wait` so that newly installed schemas are picked up.
/// Android deploys one schema at a time to keep large dependency graphs from
/// exhausting the app process while producing the same build artifacts.
/// Blocking — run inside `tokio::task::spawn_blocking` when called from async code.
pub fn deploy(user_data_dir: String, shared_data_dir: String) -> Result<(), String> {
    deploy_for_process(user_data_dir, shared_data_dir, DeployProcess::InProcess)
}

pub fn deploy_for_process(
    user_data_dir: String,
    shared_data_dir: String,
    process: DeployProcess,
) -> Result<(), String> {
    let control_root = Path::new(&user_data_dir);
    runtime_log::init_for_engine(control_root);
    let dirs = RuntimeDirs::resolve(control_root, Path::new(&shared_data_dir))?;
    let user_dir = dirs.user_data_dir.as_path();
    let shared_dir = dirs.shared_data_dir.as_path();
    let package_shared = dirs.package_shared();
    let started = runtime_log::enabled(Level::Info).then(Instant::now);
    let schema_count = started
        .map(|_| parse_schema_list_from_dir(user_dir).len())
        .unwrap_or_default();
    crate::rt_log!(
        Level::Info,
        "rime",
        "deploy_start",
        schema_count = schema_count
    );
    let _deploy = lock_ignore_poison(&DEPLOY_LOCK);
    let result = (|| {
        let deploy_log =
            capture_deployment_log_with_table_dirs(control_root, runtime_table_dirs(&dirs));
        #[cfg(not(target_os = "android"))]
        let input_snapshot = if cfg!(target_os = "ios") {
            None
        } else {
            desktop_inputs::snapshot(user_dir, shared_dir)
        };
        #[cfg(not(target_os = "android"))]
        let selective = desktop_deploy_plan(user_dir, shared_dir);
        #[cfg(not(target_os = "android"))]
        begin_desktop_deployment(user_dir, shared_dir, selective.as_deref())?;
        #[cfg(target_os = "android")]
        begin_deployment(user_dir)?;

        #[cfg(target_os = "windows")]
        patch_windows_lua_compatibility(user_dir)?;

        setup_resolved_runtime(control_root, &dirs, process)?;

        #[cfg(target_os = "android")]
        {
            deploy_android_staged(user_dir, package_shared)
                .map_err(|error| deploy_log.failure_message(Some(&error)))?;
        }

        #[cfg(not(target_os = "android"))]
        {
            let selective_requested = selective.is_some();
            let deployed = if let Some(changed) = selective {
                deploy_desktop_selective(user_dir, &changed, package_shared)
            } else {
                Ok(None)
            }
            .map_err(|error| deploy_log.failure_message(Some(&format!("依赖部署失败：{error}"))))?;
            let deployed = if let Some(deployed) = deployed {
                deployed
            } else {
                if selective_requested {
                    begin_desktop_deployment(user_dir, shared_dir, None)?;
                }
                prepare_missing_desktop_schemas(user_dir, shared_dir)?;
                if !full_deploy_and_wait(user_dir)
                    .map_err(|error| deploy_log.failure_message(Some(&error)))?
                {
                    return Err(deploy_log.failure_message(None));
                }
                deploy_desktop_schema_dependencies(user_dir, None, package_shared)
                    .map_err(|error| {
                        deploy_log.failure_message(Some(&format!("依赖部署失败：{error}")))
                    })?
                    .ok_or("full deployment did not finish")?
            };
            patch_neutral_grammar(user_dir);
            if crate::isolated_deploy::sibling_learned_db_pending(control_root, &dirs) {
                validate_on_stage(control_root, &dirs, &deployed, process)
            } else {
                validate_deployed_schemas(user_dir, &deployed, dirs.active_package_key.is_some())
            }
            .map_err(|error| deploy_log.failure_message(Some(&format!("部署验证失败：{error}"))))?;
        }
        complete_resolved_deployment(user_dir, package_shared, || {
            #[cfg(not(target_os = "android"))]
            record_desktop_deployment(user_dir, shared_dir, input_snapshot.as_ref())?;
            prune_rime_build_artifacts(user_dir, Some(shared_dir)).map(|_| ())
        })?;
        Ok(())
    })();
    if result.is_err() {
        let _ = mark_deployment_failed(user_dir);
    }
    if let Some(started) = started {
        crate::rt_log!(
            Level::Info,
            "rime",
            "deploy_end",
            dur_ms = started.elapsed().as_secs_f64() * 1000.0,
            schema_count = schema_count,
            ok = result.is_ok()
        );
    }
    result
}

pub(crate) fn deploy_resolved_runtime(
    control_root: &Path,
    dirs: &RuntimeDirs,
    mut progress: impl FnMut(DeployStep),
) -> Result<(), String> {
    deploy_resolved_runtime_inner(control_root, dirs, false, &mut progress)
}

/// Fast path when all compile-relevant inputs (configs, dicts, presets) are identical
/// to the seeded previous build and only runtime-interpreted files (e.g. `.lua`) changed:
/// skips `full_deploy_and_wait` while still running full librime schema/Lua validation.
pub(crate) fn deploy_validate_only_resolved_runtime(
    control_root: &Path,
    dirs: &RuntimeDirs,
    mut progress: impl FnMut(DeployStep),
) -> Result<(), String> {
    deploy_resolved_runtime_inner(control_root, dirs, true, &mut progress)
}

fn deploy_resolved_runtime_inner(
    control_root: &Path,
    dirs: &RuntimeDirs,
    validate_only: bool,
    progress: &mut impl FnMut(DeployStep),
) -> Result<(), String> {
    let _deploy = lock_ignore_poison(&DEPLOY_LOCK);
    let user_dir = dirs.user_data_dir.as_path();
    let shared_dir = dirs.shared_data_dir.as_path();
    let package_shared = dirs.package_shared();
    let deploy_log =
        capture_deployment_log_with_table_dirs(control_root, runtime_table_dirs(dirs));
    begin_deployment_with_invalidation(user_dir, false)?;
    #[cfg(target_os = "windows")]
    patch_windows_lua_compatibility(user_dir)?;
    {
        let _rime = rime_api_lock();
        let mut initialized = lock_ignore_poison(&RIME_INITIALIZED);
        if *initialized {
            return Err("librime is already initialized in the deployment worker".into());
        }
        // Materialization already prepared this package's Lua in the staged user directory.
        initialize_rime(control_root, dirs, false)?;
        *initialized = true;
    }
    let result = (|| {
        let deployed = if validate_only {
            let initial_schemas = parse_schema_list_from_dir(user_dir);
            if initial_schemas.is_empty() {
                return Err("no schema selected in default.custom.yaml".into());
            }
            // Verify every selected schema + dependency is already present in seeded build/.
            let mut visited = HashSet::new();
            let mut pending = std::collections::VecDeque::from(initial_schemas.clone());
            let mut present = Vec::new();
            while let Some(id) = pending.pop_front() {
                if !visited.insert(id.clone()) {
                    continue;
                }
                let compiled = compiled_schema_path(user_dir, &id)?;
                if !compiled.is_file() {
                    return Err(format!("seeded compiled schema missing: {id}"));
                }
                require_compiled_schema(&compiled, &id)?;
                present.push(id);
                pending.extend(schema_dependencies_from_file(&compiled));
            }
            require_any_compiled_schema(user_dir, &initial_schemas)?;
            present
        } else {
            progress(DeployStep::Compile);
            if !full_deploy_and_wait(user_dir)
                .map_err(|error| deploy_log.failure_message(Some(&error)))?
            {
                return Err(deploy_log.failure_message(None));
            }
            deploy_desktop_schema_dependencies(user_dir, None, package_shared)
                .map_err(|error| deploy_log.failure_message(Some(&error)))?
                .ok_or("full deployment did not finish")?
        };
        progress(DeployStep::Validate);
        validate_deployed_schemas(user_dir, &deployed, dirs.active_package_key.is_some())
            .map_err(|error| deploy_log.failure_message(Some(&error)))?;
        complete_resolved_deployment(user_dir, package_shared, || {
            progress(DeployStep::Prune);
            prune_rime_build_artifacts(user_dir, Some(shared_dir)).map(|_| ())
        })
    })();
    result.and(finalize_rime())
}

#[cfg(target_os = "android")]
struct AndroidDictionaryOverride {
    source: PathBuf,
    backup: PathBuf,
}

#[cfg(target_os = "android")]
impl Drop for AndroidDictionaryOverride {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.source);
        if std::fs::rename(&self.backup, &self.source).is_err()
            && std::fs::copy(&self.backup, &self.source).is_ok()
        {
            let _ = std::fs::remove_file(&self.backup);
        }
    }
}

#[cfg(target_os = "android")]
fn prepare_android_auxiliary_dictionary(
    user_dir: &Path,
    schema_id: &str,
) -> Result<Option<AndroidDictionaryOverride>, String> {
    // LiangFen is a character-only reverse lookup dependency in XMJD and TXJX.
    // Importing essay phrases cannot affect that lookup but exceeds low-memory devices.
    if schema_id != "liangfen" {
        return Ok(None);
    }

    let source = user_dir.join("liangfen.dict.yaml");
    let backup = user_dir.join(".liangfen.dict.yaml.keytao-backup");
    if backup.is_file() {
        let current = std::fs::read_to_string(&source).unwrap_or_default();
        if current.contains(android_auxiliary_dictionary_marker()) {
            let _ = std::fs::remove_file(&source);
            std::fs::rename(&backup, &source)
                .map_err(|error| format!("failed to restore LiangFen dictionary: {error}"))?;
        } else {
            let _ = std::fs::remove_file(&backup);
        }
    }

    let original = std::fs::read_to_string(&source)
        .map_err(|error| format!("failed to read LiangFen dictionary: {error}"))?;
    let Some(patched) = patch_android_auxiliary_dictionary(&original) else {
        return Ok(None);
    };

    std::fs::rename(&source, &backup)
        .map_err(|error| format!("failed to stage LiangFen dictionary: {error}"))?;
    if let Err(error) = std::fs::write(&source, patched) {
        let _ = std::fs::rename(&backup, &source);
        return Err(format!(
            "failed to write Android LiangFen dictionary: {error}"
        ));
    }
    Ok(Some(AndroidDictionaryOverride { source, backup }))
}

fn deploy_desktop_schema_dependencies(
    user_dir: &Path,
    changed: Option<&[String]>,
    package_shared: Option<&Path>,
) -> Result<Option<Vec<String>>, String> {
    let initial_schemas = parse_schema_list_from_dir(user_dir);
    if initial_schemas.is_empty() {
        return Err("no schema selected in default.custom.yaml".into());
    }

    let mut visited: HashSet<String> = initial_schemas.iter().cloned().collect();
    let mut pending = std::collections::VecDeque::new();
    let mut deployed = Vec::new();
    #[cfg(not(target_os = "android"))]
    let trusted = changed.and_then(|_| desktop_inputs::recorded_schema_ids(user_dir));
    #[cfg(target_os = "android")]
    let trusted: Option<std::collections::BTreeSet<String>> = None;
    for schema_id in &initial_schemas {
        let compiled = compiled_schema_path(user_dir, schema_id)?;
        let needs_deploy = changed.is_some_and(|ids| ids.contains(schema_id))
            || !compiled.is_file()
            || cfg!(target_os = "ios");
        if needs_deploy && !deploy_listed_schema_from(user_dir, schema_id, package_shared)? {
            continue;
        }
        require_compiled_schema(&compiled, schema_id)?;
        if changed.is_none() || needs_deploy {
            deployed.push(schema_id.clone());
        }
        pending.extend(schema_dependencies_from_file(&compiled));
    }
    require_any_compiled_schema(user_dir, &initial_schemas)?;

    while let Some(schema_id) = pending.pop_front() {
        if !visited.insert(schema_id.clone()) {
            continue;
        }

        if changed.is_some() && !trusted.as_ref().is_some_and(|ids| ids.contains(&schema_id)) {
            // New dependency edges can expose stale inactive builds, even through includes.
            return Ok(None);
        }

        let source = schema_source_path(user_dir, package_shared, &schema_id);
        if !source.is_file() {
            continue;
        }
        let compiled = compiled_schema_path(user_dir, &schema_id)?;
        if !compiled.is_file() || changed.is_some_and(|ids| ids.contains(&schema_id)) {
            deploy_schema_file(&source)?;
            deployed.push(schema_id.clone());
        } else if changed.is_none() {
            deployed.push(schema_id.clone());
        }
        require_compiled_schema(&compiled, &schema_id)?;
        pending.extend(schema_dependencies_from_file(&compiled));
    }
    Ok(Some(deployed))
}

#[cfg(not(target_os = "android"))]
fn desktop_deploy_signature(user_dir: &Path, shared_dir: &Path) -> Result<String, String> {
    let dirs = RuntimeDirs::resolve(user_dir, shared_dir)?;
    Ok(format!(
        "{};librime/{};shared/{}",
        deployment_fingerprint(user_dir)?,
        librime_runtime_version().ok_or("librime version is unavailable")?,
        dirs.shared_data_dir.display()
    ))
}

#[cfg(not(target_os = "android"))]
fn desktop_deploy_plan(user_dir: &Path, shared_dir: &Path) -> Option<Vec<String>> {
    let build = RuntimeDirs::resolve(user_dir, user_dir).ok()?.staging_dir;
    if cfg!(target_os = "ios")
        || build.join(DEPLOYING_FILE).exists()
        || build.join(".keytao-deploy-failed").exists()
        || !build.join(DEPLOYED_FILE).is_file()
    {
        return None;
    }
    let changed = desktop_inputs::changed_schemas(
        user_dir,
        shared_dir,
        &parse_schema_list_from_dir(user_dir),
        &desktop_deploy_signature(user_dir, shared_dir).ok()?,
    )?;
    // The granular schema deployer accepts user sources; shared-only changes use maintenance.
    changed
        .iter()
        .all(|id| user_dir.join(format!("{id}.schema.yaml")).is_file())
        .then_some(changed)
}

#[cfg(not(target_os = "android"))]
fn begin_desktop_deployment(
    user_dir: &Path,
    shared_dir: &Path,
    changed: Option<&[String]>,
) -> Result<(), String> {
    if cfg!(target_os = "ios") {
        return begin_deployment(user_dir);
    }
    let config_current =
        changed.is_some() && desktop_inputs::default_config_is_current(user_dir, shared_dir);
    let schemas = if let Some(changed) = changed {
        changed.to_vec()
    } else {
        let mut schemas = parse_schema_list_from_dir(user_dir);
        let mut index = 0;
        while index < schemas.len() {
            for dependency in
                schema_dependencies_from_file(&compiled_schema_path(user_dir, &schemas[index])?)
            {
                if !schemas.contains(&dependency) {
                    schemas.push(dependency);
                }
            }
            index += 1;
        }
        let fingerprints = schema_input_fingerprints(user_dir, &schemas)?;
        let desktop_changed = desktop_inputs::changed_schema_inputs(user_dir, shared_dir);
        schemas.retain(|id| {
            fingerprints.get(id).is_none_or(Option::is_none)
                || desktop_changed
                    .as_ref()
                    .is_some_and(|changed| changed.contains(id))
        });
        schemas
    };
    begin_deployment_with_invalidation(user_dir, changed.is_none())?;
    invalidate_rime_build_artifacts(user_dir, &schemas, &[])?;
    // ConfigFileUpdate only checks timestamps; content receipts also catch same-mtime edits.
    if !config_current {
        remove_rime_build_artifact(
            &RuntimeDirs::resolve(user_dir, user_dir)?
                .staging_dir
                .join("default.yaml"),
        )?;
    }
    Ok(())
}

#[cfg(not(target_os = "android"))]
fn record_desktop_deployment(
    user_dir: &Path,
    shared_dir: &Path,
    snapshot: Option<&desktop_inputs::SourceSnapshot>,
) -> Result<(), String> {
    if cfg!(target_os = "ios") {
        return Ok(());
    }
    desktop_inputs::record(
        user_dir,
        shared_dir,
        &parse_schema_list_from_dir(user_dir),
        &desktop_deploy_signature(user_dir, shared_dir)?,
        snapshot,
    )
}

#[cfg(not(target_os = "android"))]
fn prepare_missing_desktop_schemas(user_dir: &Path, shared_dir: &Path) -> Result<(), String> {
    if cfg!(target_os = "ios") {
        return Ok(());
    }
    let schemas = parse_schema_list_from_dir(user_dir);
    let mut missing = false;
    for id in &schemas {
        let name = format!("{id}.schema.yaml");
        if !user_dir.join(&name).is_file() && !shared_dir.join(&name).is_file() {
            deploy_listed_schema(user_dir, id)?;
            missing = true;
        }
    }
    if missing {
        let _rime = rime_api_lock();
        unsafe {
            let initialize = rime_api_member!(rime_get_api(), deployer_initialize)
                .ok_or("librime deployer initialization API is unavailable")?;
            initialize(std::ptr::null_mut());
        }
        deploy_config_file("default.yaml", "config_version")?;
        write_effective_default_schema_list(user_dir, &effective_schema_list(user_dir, schemas))?;
    }
    Ok(())
}

#[cfg(not(target_os = "android"))]
fn deploy_desktop_selective(
    user_dir: &Path,
    changed: &[String],
    package_shared: Option<&Path>,
) -> Result<Option<Vec<String>>, String> {
    {
        let _rime = rime_api_lock();
        prepare_deployment_log_directory()?;
        unsafe {
            let api = rime_get_api();
            let initialize = rime_api_member!(api, deployer_initialize)
                .ok_or("librime deployer initialization API is unavailable")?;
            let run = rime_api_member!(api, run_task)
                .ok_or("librime deployment task API is unavailable")?;
            initialize(std::ptr::null_mut());
            run(c"clean_old_log_files".as_ptr());
            if run(c"installation_update".as_ptr()) == 0 {
                return Err("failed to update Rime installation".into());
            }
        }
    }
    // A trusted same-version full deployment already upgraded legacy userdbs;
    // new legacy databases force full maintenance. Trash cleanup only moves old files.
    update_neutral_grammar(user_dir, false);
    let result = (|| {
        deploy_config_file("default.yaml", "config_version")?;
        let deployed = deploy_desktop_schema_dependencies(user_dir, Some(changed), package_shared)?;
        let _rime = rime_api_lock();
        unsafe {
            let api = rime_get_api();
            let open = rime_api_member!(api, user_config_open)
                .ok_or("librime user config API is unavailable")?;
            let close = rime_api_member!(api, config_close)
                .ok_or("librime config close API is unavailable")?;
            let set = rime_api_member!(api, config_set_int)
                .ok_or("librime config setter is unavailable")?;
            let mut config: RimeConfig = std::mem::zeroed();
            if open(c"user".as_ptr(), &mut config) == 0 {
                return Err("cannot open Rime user config".into());
            }
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs() as i32;
            let saved = set(&mut config, c"var/last_build_time".as_ptr(), now);
            close(&mut config);
            if saved == 0 {
                return Err("cannot save Rime last build time".into());
            }
        }
        Ok(deployed)
    })();
    patch_neutral_grammar(user_dir);
    result
}

fn validate_deployed_schema_files(user_dir: &Path) -> Result<Vec<String>, String> {
    let schemas = effective_schema_list(user_dir, parse_schema_list_from_dir(user_dir));
    if schemas.is_empty() {
        return Err("no schema selected in default.custom.yaml".into());
    }
    for schema_id in &schemas {
        require_compiled_schema(&compiled_schema_path(user_dir, schema_id)?, schema_id)?;
    }
    Ok(schemas)
}

/// Validate a package whose learned words still wait in its sibling folder.
/// A session opened in place would create an empty user dictionary there, and
/// the waiting one could never move in; so the session runs on a staged copy.
#[cfg(not(target_os = "android"))]
fn validate_on_stage(
    control_root: &Path,
    dirs: &RuntimeDirs,
    deployed: &[String],
    process: DeployProcess,
) -> Result<(), String> {
    crate::isolated_deploy::with_validation_stage(dirs, |staged| {
        reinitialize_resolved_runtime(control_root, staged)?;
        let isolated = dirs.active_package_key.is_some();
        let result = validate_deployed_schemas(&dirs.user_data_dir, deployed, isolated);
        result.and(finalize_rime())
    })?;
    setup_resolved_runtime(control_root, dirs, process)
}

fn validate_deployed_schemas(
    user_dir: &Path,
    deployed: &[String],
    isolated: bool,
) -> Result<(), String> {
    let schemas = validate_deployed_schema_files(user_dir)?;
    // Validation selections persist in user.yaml, even when validation fails.
    let schema_to_keep = if isolated {
        deployed_schema_id_from_dir(user_dir)
            .filter(|schema| schemas.contains(schema))
            .or_else(|| preferred_isolated_schema_from_list(schemas.clone()))
    } else if schemas.iter().all(|schema| is_addon_schema(schema)) {
        schemas.first().cloned()
    } else {
        deployed_schema_id_from_dir(user_dir)
            .filter(|schema| schemas.contains(schema))
            .or_else(|| preferred_schema_from_list(schemas.clone()))
    };
    let schemas = validation_schema_list(&schemas, deployed, schema_to_keep.as_deref());
    let _rime = rime_api_lock();
    let session =
        create_session().map_err(|error| format!("create validation session: {error:?}"))?;
    let result = schemas
        .iter()
        .try_for_each(|schema_id| select_schema_checked(&session, schema_id));
    let restored = schema_to_keep
        .as_deref()
        .filter(|id| result.is_err() || schemas.last().map(String::as_str) != Some(id))
        .map_or(Ok(()), |schema_id| {
            select_schema_checked(&session, schema_id)
        });
    result.and(restored)
}

fn validation_schema_list(
    schemas: &[String],
    deployed: &[String],
    active: Option<&str>,
) -> Vec<String> {
    let mut validate: Vec<_> = schemas
        .iter()
        .filter(|id| deployed.contains(id) && Some(id.as_str()) != active)
        .cloned()
        .collect();
    if let Some(active) = active {
        validate.push(active.to_owned());
    }
    validate
}

#[cfg(target_os = "android")]
fn deploy_android_staged(user_dir: &Path, package_shared: Option<&Path>) -> Result<(), String> {
    deploy_config_file("default.yaml", "config_version")?;

    let initial_schemas = parse_schema_list_from_dir(user_dir);
    if initial_schemas.is_empty() {
        return Err("no schema selected in default.custom.yaml".into());
    }

    let mut pending = initial_schemas
        .iter()
        .cloned()
        .map(|schema| (schema, true))
        .collect::<std::collections::VecDeque<_>>();
    let mut deployed = HashSet::new();
    while let Some((schema_id, required)) = pending.pop_front() {
        if !deployed.insert(schema_id.clone()) {
            continue;
        }

        if required {
            if !deploy_listed_schema_from(user_dir, &schema_id, package_shared)? {
                continue;
            }
        } else {
            let source = schema_source_path(user_dir, package_shared, &schema_id);
            if !source.is_file() {
                continue;
            }
            let _dictionary_override =
                if package_shared.is_none() || user_dir.join("liangfen.dict.yaml").is_file() {
                    prepare_android_auxiliary_dictionary(user_dir, &schema_id)?
                } else {
                    None
                };
            deploy_schema_file(&source)?;
        }

        let compiled = compiled_schema_path(user_dir, &schema_id)?;
        for dependency in schema_dependencies_from_file(&compiled) {
            if !deployed.contains(&dependency) {
                pending.push_back((dependency, false));
            }
        }
    }
    require_any_compiled_schema(user_dir, &initial_schemas)?;
    Ok(())
}

#[cfg(test)]
mod listed_schema_tests {
    include!("../listed_schema_tests.rs");
}

#[cfg(all(
    test,
    any(target_os = "linux", target_os = "windows", target_os = "macos")
))]
mod desktop_deploy_tests {
    include!("../desktop_deploy_tests.rs");
}

#[cfg(any(not(target_os = "android"), test))]
fn deploy_listed_schema(user_dir: &Path, schema_id: &str) -> Result<bool, String> {
    deploy_listed_schema_from(user_dir, schema_id, None)
}

fn deploy_listed_schema_from(
    user_dir: &Path,
    schema_id: &str,
    package_shared: Option<&Path>,
) -> Result<bool, String> {
    let shared_dir = if cfg!(target_os = "android") {
        let _rime = rime_api_lock();
        unsafe {
            rime_api_member!(rime_get_api(), get_shared_data_dir)
                .and_then(|get| cstr_to_str(get()))
                .map(PathBuf::from)
        }
    } else {
        None
    };
    let source = schema_source_path(user_dir, package_shared, schema_id);
    deploy_listed_schema_at(user_dir, schema_id, shared_dir.as_deref(), source)
}

#[cfg(test)]
fn deploy_listed_schema_with_reuse(
    user_dir: &Path,
    schema_id: &str,
    shared_dir: Option<&Path>,
) -> Result<bool, String> {
    let source = schema_source_path(user_dir, None, schema_id);
    deploy_listed_schema_at(user_dir, schema_id, shared_dir, source)
}

fn deploy_listed_schema_at(
    user_dir: &Path,
    schema_id: &str,
    shared_dir: Option<&Path>,
    source: PathBuf,
) -> Result<bool, String> {
    let mut table_dirs = vec![user_dir.join("build")];
    if let Some(shared) = shared_dir {
        table_dirs.push(shared.join("build"));
    }
    if let Ok(resolved) = RuntimeDirs::resolve(user_dir, shared_dir.unwrap_or(user_dir)) {
        for dir in runtime_table_dirs(&resolved) {
            if !table_dirs.contains(&dir) {
                table_dirs.push(dir);
            }
        }
    }
    let log = capture_deployment_log_with_table_dirs(user_dir, table_dirs);
    let compiled = compiled_schema_path(user_dir, schema_id)?;
    // librime can leave a previous build behind when a new config fails to compile.
    if !shared_dir
        .is_some_and(|shared| schema_inputs::schema_input_is_current(user_dir, schema_id, shared))
    {
        remove_rime_build_artifact(&compiled)?;
    }
    #[cfg(target_os = "android")]
    let _dictionary_override = if source.is_file() && user_dir.join("liangfen.dict.yaml").is_file()
    {
        prepare_android_auxiliary_dictionary(user_dir, schema_id)?
    } else {
        None
    };
    let result = if source.is_file() {
        deploy_schema_file(&source).and_then(|()| require_compiled_schema(&compiled, schema_id))
    } else {
        Err(format!("missing schema source: {}", source.display()))
    };
    if let Err(error) = result {
        remove_rime_build_artifact(&compiled)?;
        record_skipped_schema(user_dir, schema_id, &log, error)?;
        return Ok(false);
    }
    Ok(true)
}

fn record_skipped_schema(
    user_dir: &Path,
    schema_id: &str,
    log: &deployment_log::DeploymentLog,
    error: String,
) -> Result<(), String> {
    let detail = log.first_error().unwrap_or(error);
    let mut skipped = skipped_schemas(user_dir);
    skipped.insert(
        schema_id.to_owned(),
        format!("方案 {schema_id} 编译失败，已跳过：{detail}\n已从切换列表移除"),
    );
    let content = serde_json::to_vec(&skipped).map_err(|error| error.to_string())?;
    write_file_atomic(
        &RuntimeDirs::resolve(user_dir, user_dir)?
            .staging_dir
            .join(SKIPPED_SCHEMAS_FILE),
        &content,
    )
    .map_err(|error| format!("save skipped schemas: {error}"))
}

#[test]
fn skipped_schema_reports_first_error_and_clears_after_successful_deploy() {
    assert_skipped_schema_reports_first_error_and_clears(
        "rime.keytao.log.ERROR.20261120-020000.42.log",
        "E20261120 02:00:00.000001 123 config.cc:1] old error\n",
        concat!(
            "E20261120 02:01:00.000001 123 config.cc:1] copy on write failed; incompatible node type: commit\n",
            "E20261120 02:01:01.000001 123 config.cc:2] error building config: keytao_broken.schema\n",
        ),
    );
}

#[test]
fn skipped_schema_reports_first_spdlog_error_and_clears_after_successful_deploy() {
    assert_skipped_schema_reports_first_error_and_clears(
        "rime.keytao.20261120.42.ERROR.log",
        "[2026-11-20 02:00:00.000] [rime.keytao] [error] [config.cc:1] old error\n",
        concat!(
            "[2026-11-20 02:01:00.000] [rime.keytao] [error] [config.cc:1] copy on write failed; incompatible node type: commit\n",
            "[2026-11-20 02:01:01.000] [rime.keytao] [error] [config.cc:2] error building config: keytao_broken.schema\n",
        ),
    );
}

#[cfg(test)]
fn assert_skipped_schema_reports_first_error_and_clears(
    log_name: &str,
    old_log: &str,
    new_log: &str,
) {
    use std::io::Write;

    let root = std::env::temp_dir().join(format!(
        "keytao-skipped-warning-{log_name}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(root.join("build")).unwrap();
    std::fs::write(
        root.join("default.custom.yaml"),
        "patch: {schema_list: [{schema: keytao_broken}, {schema: keytao_good}]}",
    )
    .unwrap();
    for id in ["keytao_broken", "keytao_good"] {
        std::fs::write(
            root.join(format!("{id}.schema.yaml")),
            format!("schema: {{schema_id: {id}}}"),
        )
        .unwrap();
    }
    begin_deployment_with_invalidation(&root, false).unwrap();
    let log_path = root.join(log_name);
    std::fs::write(&log_path, old_log).unwrap();
    let log = deployment_log::DeploymentLog::capture(root.clone());
    std::fs::OpenOptions::new()
        .append(true)
        .open(&log_path)
        .unwrap()
        .write_all(new_log.as_bytes())
        .unwrap();
    record_skipped_schema(&root, "keytao_broken", &log, "generic failure".into()).unwrap();
    assert_eq!(
        deployment_warning(&root).as_deref(),
        Some("方案 keytao_broken 编译失败，已跳过：copy on write failed; incompatible node type: commit\n已从切换列表移除")
    );
    std::fs::copy(
        root.join("keytao_good.schema.yaml"),
        root.join("build/keytao_good.schema.yaml"),
    )
    .unwrap();
    std::fs::write(
        root.join("build/default.yaml"),
        "schema_list: [{schema: keytao_broken}, {schema: keytao_good}]",
    )
    .unwrap();
    complete_deployment(&root).unwrap();
    let state = schema_install_state(&root);
    assert!(state.deployed);
    assert_eq!(state.schemas, ["keytao_good"]);
    assert_eq!(
        parse_schema_list(&std::fs::read_to_string(root.join("build/default.yaml")).unwrap()),
        ["keytao_good"]
    );
    begin_deployment_with_invalidation(&root, false).unwrap();
    std::fs::copy(
        root.join("keytao_broken.schema.yaml"),
        root.join("build/keytao_broken.schema.yaml"),
    )
    .unwrap();
    complete_deployment(&root).unwrap();
    assert_eq!(deployment_warning(&root), None);
    assert_eq!(
        schema_install_state(&root).schemas,
        ["keytao_broken", "keytao_good"]
    );
    std::fs::remove_dir_all(root).unwrap();
}

fn require_any_compiled_schema(user_dir: &Path, schemas: &[String]) -> Result<(), String> {
    let build = RuntimeDirs::resolve(user_dir, user_dir)?.staging_dir;
    if effective_schema_list(user_dir, schemas.to_vec())
        .iter()
        .any(|id| build.join(format!("{id}.schema.yaml")).is_file())
    {
        Ok(())
    } else {
        Err(format!(
            "没有方案编译成功\n{}",
            deployment_warning(user_dir).unwrap_or_default()
        ))
    }
}

fn deploy_config_file(file_name: &str, version_key: &str) -> Result<(), String> {
    let _rime = rime_api_lock();
    let file_name = CString::new(file_name).map_err(|_| "invalid config file name")?;
    let version_key = CString::new(version_key).map_err(|_| "invalid config version key")?;
    unsafe {
        let api = rime_get_api();
        let deploy = (*api)
            .deploy_config_file
            .ok_or("librime deploy_config_file API is unavailable")?;
        if deploy(file_name.as_ptr(), version_key.as_ptr()) == 0 {
            return Err("failed to deploy default.yaml".into());
        }
    }
    Ok(())
}

fn deploy_schema_file(path: &Path) -> Result<(), String> {
    let _rime = rime_api_lock();
    let path_string = path.to_string_lossy();
    let path = CString::new(path_string.as_bytes()).map_err(|_| "invalid schema path")?;
    unsafe {
        let api = rime_get_api();
        let deploy = (*api)
            .deploy_schema
            .ok_or("librime deploy_schema API is unavailable")?;
        if deploy(path.as_ptr()) == 0 {
            return Err(format!("failed to deploy schema: {path_string}"));
        }
    }
    Ok(())
}

pub(crate) fn parse_schema_list_from_dir(user_dir: &Path) -> Vec<String> {
    let Ok(dirs) = RuntimeDirs::resolve(user_dir, user_dir) else {
        return Vec::new();
    };
    [
        user_dir.join("default.custom.yaml"),
        user_dir.join("default-custom.yaml"),
        user_dir.join("default.yaml"),
        dirs.staging_dir.join("default.yaml"),
    ]
    .iter()
    .filter_map(|path| std::fs::read_to_string(path).ok())
    .map(|content| parse_schema_list(&content))
    .find(|schemas| !schemas.is_empty())
    .unwrap_or_default()
}

fn schema_dependencies_from_file(path: &Path) -> Vec<String> {
    let Ok(content) = std::fs::read_to_string(path) else {
        return Vec::new();
    };
    parse_schema_dependencies(&content)
}

fn compiled_schema_path(user_dir: &Path, schema_id: &str) -> Result<PathBuf, String> {
    Ok(RuntimeDirs::resolve(user_dir, user_dir)?
        .staging_dir
        .join(format!("{schema_id}.schema.yaml")))
}

pub(super) fn require_compiled_schema(path: &Path, schema_id: &str) -> Result<(), String> {
    if path.is_file() {
        Ok(())
    } else {
        Err(format!(
            "schema {schema_id} was not compiled to {}",
            path.display()
        ))
    }
}

pub(super) extern "C" fn notification_handler(
    _obj: *mut c_void,
    _session_id: librime_sys::RimeSessionId,
    message_type: *const c_char,
    message_value: *const c_char,
) {
    let Some(message_type) = cstr_to_str(message_type) else {
        return;
    };
    let Some(message_value) = cstr_to_str(message_value) else {
        return;
    };
    if message_type == "deploy" {
        let mut result = lock_ignore_poison(&DEPLOY_RESULT);
        match message_value.as_str() {
            "success" => *result = Some(true),
            "failure" => *result = Some(false),
            _ => {}
        }
    }
}

pub(super) fn cstr_to_str(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr).to_str().ok().map(str::to_owned) }
}

fn prepare_deployment_log_directory() -> Result<(), String> {
    // RimeFinalize does not reset glog's process-wide log directory. A
    // previous user root may have been removed after switching runtimes;
    // librime 1.10's synchronous clean_old_log_files task would then throw
    // a C++ filesystem exception across the C API into Rust.
    if let Some(log_dir) = lock_ignore_poison(&RIME_SETUP_LOG_DIR).as_ref() {
        std::fs::create_dir_all(log_dir).map_err(|error| {
            format!(
                "Rime deployment failed: cannot prepare process-wide librime log directory {}: {error}",
                log_dir.display()
            )
        })?;
    }
    Ok(())
}

fn full_deploy_and_wait(user_dir: &Path) -> Result<bool, String> {
    let _rime = rime_api_lock();
    prepare_deployment_log_directory()?;
    {
        let mut result = lock_ignore_poison(&DEPLOY_RESULT);
        *result = None;
    }
    // Keep the runtime-only grammar block out of librime's prism checksum.
    update_neutral_grammar(user_dir, false);
    let result = (|| unsafe {
        let api = rime_get_api();
        let Some(start_maintenance) = (*api).start_maintenance else {
            return Ok(false);
        };
        if start_maintenance(1) == 0 {
            return Ok(false);
        }
        if let Some(join_maintenance_thread) = (*api).join_maintenance_thread {
            join_maintenance_thread();
        }
        Ok(*lock_ignore_poison(&DEPLOY_RESULT) == Some(true))
    })();
    patch_neutral_grammar(user_dir);
    result
}

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
pub(crate) fn sync_user_data_and_wait(user_dir: &Path) -> Result<(), String> {
    let _deploy = lock_ignore_poison(&DEPLOY_LOCK);
    let _rime = rime_api_lock();
    *lock_ignore_poison(&DEPLOY_RESULT) = None;
    // librime 1.17.0 rime_api_impl.h:127-134 schedules installation_update,
    // backup_config_files and user_dict_sync only; no workspace deployment.
    unsafe {
        let api = rime_get_api();
        let sync = rime_api_member!(api, sync_user_data)
            .ok_or("librime sync_user_data API is unavailable")?;
        let join = rime_api_member!(api, join_maintenance_thread)
            .ok_or("librime join_maintenance_thread API is unavailable")?;
        let initialize_deployer = rime_api_member!(api, deployer_initialize)
            .ok_or("librime deployer_initialize API is unavailable")?;
        // NULL preserves the configured paths and only loads task modules.
        initialize_deployer(std::ptr::null_mut());
        if sync() == 0 {
            return Err("Rime user data sync could not start".into());
        }
        join();
    }
    initialize_user_dictionary_cache(user_dir);
    // Deployer::Run aggregates task failures into the deploy notification.
    if *lock_ignore_poison(&DEPLOY_RESULT) != Some(true) {
        return Err("Rime user data sync failed".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {

    #[cfg(not(target_os = "android"))]
    #[test]
    fn deployment_validation_restores_the_intended_schema() {
        const CASE_ENV: &str = "KEYTAO_DEPLOY_SELECTION_TEST_CASE";
        const ROOT_ENV: &str = "KEYTAO_DEPLOY_SELECTION_TEST_ROOT";
        let cases: &[(&[&str], &str, &str)] = &[
            (&["wanxiang", "easy_en"], "easy_en", "wanxiang"),
            (&["rime_ice", "easy_en", "wanxiang"], "wanxiang", "rime_ice"),
            (&["keytao", "easy_en", "wanxiang"], "easy_en", "easy_en"),
            (&["keytao", "easy_en", "wanxiang"], "keytao", "keytao"),
            (&["keytao", "rime_ice"], "rime_ice", "rime_ice"),
        ];
        if let Ok(case) = std::env::var(CASE_ENV) {
            let root = std::path::PathBuf::from(std::env::var_os(ROOT_ENV).unwrap());
            let (schemas, selected, expected) = cases[case.parse::<usize>().unwrap()];
            let entries = schemas
                .iter()
                .map(|schema| format!("  - schema: {schema}\n"))
                .collect::<String>();
            std::fs::write(
                root.join("default.yaml"),
                format!("config_version: '1.0'\nschema_list:\n{entries}"),
            )
            .unwrap();
            std::fs::write(
                root.join("default.custom.yaml"),
                format!(
                    "patch:\n  schema_list:\n  {}",
                    entries.replace('\n', "\n  ")
                ),
            )
            .unwrap();
            for schema in schemas {
                std::fs::write(
                    root.join(format!("{schema}.schema.yaml")),
                    format!("schema:\n  schema_id: {schema}\n  name: {schema}\n  version: '1.0'\nengine:\n  processors: [ascii_composer, express_editor]\n  segmentors: [ascii_segmentor]\n  translators: [echo_translator]\n"),
                )
                .unwrap();
            }
            std::fs::write(
                root.join("user.yaml"),
                format!("var:\n  previously_selected_schema: {selected}\n"),
            )
            .unwrap();
            super::deploy(
                root.to_string_lossy().into_owned(),
                root.to_string_lossy().into_owned(),
            )
            .unwrap();
            let _rime = super::rime_api_lock();
            unsafe {
                (librime_sys::rime_get_api()
                    .as_ref()
                    .unwrap()
                    .finalize
                    .unwrap())()
            };
            let user: serde_yaml::Value =
                serde_yaml::from_slice(&std::fs::read(root.join("user.yaml")).unwrap()).unwrap();
            assert_eq!(
                user["var"]["previously_selected_schema"].as_str(),
                Some(expected)
            );
            assert_eq!(
                crate::deployed_schema_id_from_dir(&root).as_deref(),
                Some(expected)
            );
            return;
        }

        let suffix = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("keytao-deploy-selection-{suffix}"));
        for index in 0..cases.len() {
            let directory = root.join(index.to_string());
            std::fs::create_dir_all(&directory).unwrap();
            let output = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "rime::deploy::tests::deployment_validation_restores_the_intended_schema",
                ])
                .env(CASE_ENV, index.to_string())
                .env(ROOT_ENV, &directory)
                .output()
                .unwrap();
            assert!(
                output.status.success()
                    && String::from_utf8_lossy(&output.stdout).contains("1 passed; 0 failed;"),
                "case {index}: {}\n{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
        }
        std::fs::remove_dir_all(root).unwrap();
    }

    #[cfg(not(target_os = "android"))]
    #[test]
    fn deployment_file_validation_requires_all_selected_schemas() {
        let suffix = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-deploy-files-{suffix}"));
        std::fs::create_dir_all(dir.join("build")).unwrap();
        assert!(super::validate_deployed_schema_files(&dir).is_err());
        std::fs::write(
            dir.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: first\n    - schema: second\n",
        )
        .unwrap();
        std::fs::write(dir.join("build/first.schema.yaml"), "").unwrap();
        let error = super::validate_deployed_schema_files(&dir).unwrap_err();
        assert!(error.contains("second"), "{error}");
        std::fs::write(dir.join("build/second.schema.yaml"), "").unwrap();
        assert_eq!(
            super::validate_deployed_schema_files(&dir).unwrap(),
            ["first", "second"]
        );
        std::fs::remove_dir_all(dir).unwrap();
    }
}
