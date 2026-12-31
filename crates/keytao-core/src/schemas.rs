use super::*;
use crate::runtime_log::Level;
use serde_yaml::{Mapping, Value};
use std::collections::HashSet;
use std::path::Path;
#[cfg(any(target_os = "linux", test))]
use std::path::PathBuf;
use std::sync::atomic::Ordering;

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
fn with_schema_switch_config<T>(
    user_dir: &Path,
    action: impl FnOnce(&RuntimeDirs) -> Result<T, String>,
) -> Result<T, String> {
    let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
    let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
    let dirs = initialized
        .as_ref()
        .filter(|dirs| dirs.user == user_dir)
        .cloned()
        .unwrap_or_else(|| RimeDataDirs {
            user: user_dir.into(),
            shared: default_shared_data_dir(),
        });
    rime::initialized_user_dir()?;
    let runtime = RuntimeDirs::resolve(user_dir, Path::new(&dirs.shared))?;
    let changed = PROCESS_RIME.using_libjd() || rime::loaded_package_changed(&runtime);
    let active = if initialized.as_ref() == Some(&dirs)
        && !changed
        && rime::is_initialized()
        && rime::loaded_user_dir_matches(&runtime)
    {
        rime::loaded_runtime().unwrap_or(runtime)
    } else {
        ImeRuntime::start_live_runtime(&mut initialized, &dirs, &runtime, changed, |chosen| {
            rime::setup_switch_config(user_dir, chosen)
        })?
    };
    action(&active)
}

/// Release the App's Rime configuration runtime when switching input engines.
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub fn release_idle_rime_config(user_dir: &Path) -> Result<(), String> {
    let _build = PROCESS_RIME
        .build
        .acquire()
        .ok_or("Rime engine build timed out")?;
    let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
    let Some(dirs) = initialized
        .as_ref()
        .filter(|dirs| dirs.user == user_dir)
        .cloned()
    else {
        return Ok(());
    };
    let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
    if PROCESS_RIME.using_libjd()
        || lock_ignore_poison(&PROCESS_RIME.sessions)
            .iter()
            .any(|session| session.inner.strong_count() != 0)
    {
        return Ok(());
    }
    rime::initialized_user_dir()?;
    PROCESS_RIME.shutdown_for_dir_change(&mut initialized, &dirs, true)
}

/// Read the visible F4 switches of the currently deployed schema.
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub fn list_schema_switches(user_dir: &Path) -> Result<Vec<SchemaSwitchSetting>, String> {
    if runtime_libjd::active_libjd_schema(user_dir).is_some() {
        return Ok(Vec::new());
    }
    let dirs = RuntimeDirs::resolve(user_dir, user_dir)?;
    let Some(schema_id) = deployed_schema_id_from_dir(user_dir) else {
        return Ok(Vec::new());
    };
    if !dirs
        .staging_dir
        .join(format!("{schema_id}.schema.yaml"))
        .is_file()
    {
        return Ok(Vec::new());
    }
    with_schema_switch_config(user_dir, |dirs| {
        rime::list_switch_settings(user_dir, dirs, &schema_id)
    })
}

/// Request a visible F4 switch change for the IME process.
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub fn set_schema_switch(
    user_dir: &Path,
    schema_id: &str,
    switch_name: &str,
    value: usize,
) -> Result<Vec<SchemaSwitchSetting>, String> {
    let dirs = RuntimeDirs::resolve(user_dir, user_dir)?;
    if deployed_schema_id_from_dir(user_dir).as_deref() != Some(schema_id)
        || !dirs
            .staging_dir
            .join(format!("{schema_id}.schema.yaml"))
            .is_file()
    {
        return Err("Rime schema is no longer deployed or selected".into());
    }
    with_schema_switch_config(user_dir, |dirs| {
        rime::set_switch_setting(user_dir, dirs, schema_id, switch_name, value)
    })
}

/// What the linked librime can do natively, see [`EngineCapabilities`].
///
/// Answerable before librime is initialized: it only inspects the ABI.
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub fn engine_capabilities() -> EngineCapabilities {
    rime::engine_capabilities()
}

#[cfg(not(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
)))]
pub fn engine_capabilities() -> EngineCapabilities {
    EngineCapabilities::none()
}

#[cfg(test)]
fn preferred_schema_location(user_data_dir: &Path) -> Option<(PathBuf, String)> {
    deployed_schema_id_from_dir(user_data_dir).map(|schema| (user_data_dir.to_path_buf(), schema))
}

pub fn deployed_schemas(root: &Path) -> Vec<SchemaInfo> {
    if let Some(schema) = runtime_libjd::active_libjd_schema(root) {
        return vec![schema];
    }
    let Ok(dirs) = RuntimeDirs::resolve(root, root) else {
        return Vec::new();
    };
    resolved_deployed_schemas(&dirs)
}

pub fn package_switchable_schemas(
    control_root: &Path,
    shared: &Path,
    data_root: Option<&Path>,
    package_key: &str,
) -> Vec<SchemaInfo> {
    if let Some(schema) =
        runtime_libjd::package_libjd_schema_in_store(control_root, data_root, Some(package_key))
    {
        return vec![schema];
    }
    let Some(dirs) = data_root
        .and_then(|data| RuntimeDirs::for_package_in_store(control_root, shared, data, package_key))
        .or_else(|| RuntimeDirs::for_package(control_root, shared, package_key))
    else {
        return Vec::new();
    };
    let deployed = resolved_deployed_schemas(&dirs);
    if !deployed.is_empty() {
        return deployed;
    }

    let mut ids = dirs
        .shared_data_dir
        .parent()
        .and_then(|pkg_dir| runtime_dirs::read_regular_file(&pkg_dir.join("package.json")))
        .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
        .and_then(|meta| meta.get("selected_schemas")?.as_array().cloned())
        .map(|arr| {
            arr.into_iter()
                .filter_map(|v| v.as_str().map(str::to_owned))
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();

    if ids.is_empty() {
        for name in ["default.custom.yaml", "default-custom.yaml", "default.yaml"] {
            if let Ok(content) = std::fs::read_to_string(dirs.shared_data_dir.join(name)) {
                let parsed = parse_schema_list(&content);
                if !parsed.is_empty() {
                    ids = parsed;
                    break;
                }
            }
        }
    }

    if ids.is_empty() {
        let normalized = package_key.strip_prefix("builtin/").unwrap_or(package_key);
        if dirs
            .shared_data_dir
            .join(format!("{normalized}.schema.yaml"))
            .is_file()
        {
            ids.push(normalized.to_owned());
        } else if let Ok(entries) = std::fs::read_dir(&dirs.shared_data_dir) {
            let mut sources = std::collections::BTreeSet::new();
            let mut deps = std::collections::BTreeSet::new();
            for entry in entries.flatten() {
                let Some(name) = entry.file_name().to_str().map(str::to_owned) else {
                    continue;
                };
                if let Some(id) = name.strip_suffix(".schema.yaml") {
                    sources.insert(id.to_owned());
                    if let Ok(content) = std::fs::read_to_string(entry.path()) {
                        deps.extend(parse_schema_dependencies(&content));
                    }
                }
            }
            ids.extend(sources.into_iter().filter(|id| !deps.contains(id)));
        }
    }

    ids.into_iter()
        .filter(|id| valid_rime_build_id(id))
        .map(|id| SchemaInfo {
            name: resolved_schema_name(&dirs, &id).unwrap_or_else(|| id.clone()),
            id,
        })
        .collect()
}

pub(crate) fn resolved_deployed_schemas(dirs: &RuntimeDirs) -> Vec<SchemaInfo> {
    let schemas = std::fs::read_to_string(dirs.staging_dir.join("default.yaml"))
        .ok()
        .map(|content| parse_schema_list(&content))
        .filter(|schemas| !schemas.is_empty())
        .unwrap_or_else(|| resolved_configured_schema_list(dirs));
    effective_schema_list(&dirs.user_data_dir, schemas)
        .into_iter()
        .map(|id| SchemaInfo {
            name: resolved_schema_name(dirs, &id).unwrap_or_else(|| id.clone()),
            id,
        })
        .collect()
}

pub fn current_schema_id_from_dir(root: &Path) -> Option<String> {
    if let Some(schema) = runtime_libjd::active_libjd_schema(root) {
        return Some(schema.id);
    }
    let dirs = RuntimeDirs::resolve(root, root).ok()?;
    std::fs::read_to_string(dirs.user_data_dir.join(".keytao-current-schema"))
        .ok()
        .map(|id| id.trim().to_owned())
        .filter(|id| {
            resolved_deployed_schemas(&dirs)
                .iter()
                .any(|schema| &schema.id == id)
        })
        .or_else(|| resolved_deployed_schema_id(&dirs))
}

pub fn write_current_schema(root: &Path, id: &str) -> Result<(), String> {
    if id == ".default" || !valid_rime_build_id(id) {
        return Err(format!("invalid current schema id: {id}"));
    }
    let dirs = RuntimeDirs::resolve(root, root)?;
    write_current_schema_in_dirs(&dirs, id)?;
    library_usage::schema_selected(root, &dirs, id);
    Ok(())
}

fn write_current_schema_in_dirs(dirs: &RuntimeDirs, id: &str) -> Result<(), String> {
    if id == ".default" || !valid_rime_build_id(id) {
        return Err(format!("invalid current schema id: {id}"));
    }
    std::fs::create_dir_all(&dirs.user_data_dir)
        .map_err(|error| format!("save current schema: {error}"))?;
    write_file_atomic(
        &dirs.user_data_dir.join(".keytao-current-schema"),
        id.as_bytes(),
    )
    .map_err(|error| format!("save current schema: {error}"))
}

pub(crate) fn persist_selected_schema(root: &Path, id: &str) -> Result<(), String> {
    let dirs = RuntimeDirs::resolve(root, root)?;
    persist_selected_schema_only(&dirs, id)
}

pub(crate) fn persist_selected_schema_in_dirs(dirs: &RuntimeDirs, id: &str) -> Result<(), String> {
    persist_selected_schema_only(dirs, id)?;
    write_current_schema_in_dirs(dirs, id)
}

fn persist_selected_schema_only(dirs: &RuntimeDirs, id: &str) -> Result<(), String> {
    if id == ".default" || !valid_rime_build_id(id) {
        return Err(format!("invalid current schema id: {id}"));
    }
    let path = dirs.user_data_dir.join("user.yaml");
    match std::fs::symlink_metadata(&path) {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            return Err(format!("refuse symbolic link: {}", path.display()));
        }
        Ok(_) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(format!("inspect {}: {error}", path.display())),
    }
    let mut value = match std::fs::read(&path) {
        Ok(bytes) => serde_yaml::from_slice::<Value>(&bytes)
            .map_err(|error| format!("parse {}: {error}", path.display()))?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            Value::Mapping(Mapping::new())
        }
        Err(error) => return Err(format!("read {}: {error}", path.display())),
    };
    let vars = value
        .as_mapping_mut()
        .ok_or("user.yaml must be a YAML mapping")?
        .entry(Value::String("var".into()))
        .or_insert_with(|| Value::Mapping(Mapping::new()))
        .as_mapping_mut()
        .ok_or("user.yaml var must be a YAML mapping")?;
    if vars
        .get(Value::String("previously_selected_schema".into()))
        .and_then(Value::as_str)
        == Some(id)
    {
        return Ok(());
    }
    vars.insert(
        Value::String("previously_selected_schema".into()),
        Value::String(id.into()),
    );
    let content = serde_yaml::to_string(&value).map_err(|error| error.to_string())?;
    std::fs::create_dir_all(&dirs.user_data_dir)
        .map_err(|error| format!("save {}: {error}", path.display()))?;
    write_file_atomic(&path, content.as_bytes())
        .map_err(|error| format!("save {}: {error}", path.display()))
}

pub(crate) fn publish_current_schema(root: &Path, id: &str) {
    if PROCESS_RIME.using_libjd() {
        return;
    }
    if let Err(error) =
        persist_selected_schema(root, id).and_then(|()| write_current_schema(root, id))
    {
        *lock_ignore_poison(&rime_lua::SAVE_RETRY) = Some((root.to_path_buf(), id.to_owned()));
        rime_lua::RELOAD_PENDING.store(true, Ordering::Release);
        crate::rt_log!(Level::Info, "error", "schema_selection_save", msg = error);
    } else {
        let mut retry = lock_ignore_poison(&rime_lua::SAVE_RETRY);
        if retry
            .as_ref()
            .is_some_and(|(saved_root, _)| saved_root == root)
        {
            *retry = None;
        }
    }
    match rime_lua::select(root, id) {
        Ok(true) => {
            #[cfg(any(
                target_os = "linux",
                target_os = "windows",
                target_os = "macos",
                target_os = "android",
                target_os = "ios"
            ))]
            {
                *lock_ignore_poison(&PROCESS_RIME.lua_retry_after) = None;
            }
            rime_lua::RELOAD_PENDING.store(true, Ordering::Release);
            if let Err(error) = ReloadStamp::write(root) {
                crate::rt_log!(Level::Info, "error", "schema_lua_reload", msg = error);
            }
        }
        Ok(false) => {}
        Err(error) => {
            rime_lua::RELOAD_PENDING.store(true, Ordering::Release);
            crate::rt_log!(Level::Info, "error", "schema_lua_prepare", msg = error);
        }
    }
}

pub fn deployed_schema_id_from_dir(dir: &Path) -> Option<String> {
    resolved_deployed_schema_id(&RuntimeDirs::resolve(dir, dir).ok()?)
}

pub(crate) fn resolved_deployed_schema_id(dirs: &RuntimeDirs) -> Option<String> {
    let dir = dirs.user_data_dir.as_path();
    let configured = effective_schema_list(dir, resolved_configured_schema_list(dirs));
    if configured.is_empty() {
        return None;
    }
    let deployed = std::fs::read_to_string(dirs.staging_dir.join("default.yaml"))
        .ok()
        .map(|content| parse_schema_list(&content))
        .filter(|schemas| !schemas.is_empty());
    let schemas = effective_schema_list(dir, deployed.as_ref().cloned().unwrap_or(configured));
    // A live selection still applies when saving user.yaml must be retried.
    let selected = lock_ignore_poison(&rime_lua::SAVE_RETRY)
        .as_ref()
        .filter(|(root, _)| root == dir)
        .map(|(_, id)| id.clone())
        .or_else(|| {
            std::fs::read_to_string(dirs.user_data_dir.join("user.yaml"))
                .ok()
                .and_then(|content| serde_yaml::from_str::<Value>(&content).ok())
                .and_then(|value| {
                    value["var"]["previously_selected_schema"]
                        .as_str()
                        .map(str::to_owned)
                })
                .or_else(|| {
                    if dirs.active_package_key.is_some() {
                        return None;
                    }
                    std::fs::read_to_string(dir.join(".keytao-current-schema"))
                        .ok()
                        .map(|id| id.trim().to_owned())
                })
        });
    if let Some(schema) = selected.filter(|schema| {
        valid_rime_build_id(schema)
            && schemas.contains(schema)
            && dirs
                .staging_dir
                .join(format!("{schema}.schema.yaml"))
                .is_file()
    }) {
        return Some(schema);
    }
    if !skipped_schemas(dir).is_empty() {
        return schemas.into_iter().next();
    }
    let pick = if dirs.active_package_key.is_some() {
        preferred_isolated_schema_from_list
    } else {
        preferred_schema_from_list
    };
    match deployed {
        Some(_) => pick(schemas),
        None => pick(resolved_configured_schema_list(dirs)),
    }
}

#[cfg(test)]
fn preferred_schema_id_from_dir(dir: &Path) -> Option<String> {
    preferred_schema_from_list(configured_schema_list_from_dir(dir))
}

pub(crate) fn preferred_isolated_schema_from_list(schemas: Vec<String>) -> Option<String> {
    let mut first_easy_en = None;
    for schema in schemas {
        if schema.trim().is_empty() {
            continue;
        }
        if schema == "easy_en" {
            if first_easy_en.is_none() {
                first_easy_en = Some(schema);
            }
            continue;
        }
        return Some(schema);
    }
    first_easy_en
}

pub(crate) fn preferred_schema_from_list(schemas: Vec<String>) -> Option<String> {
    let mut first_schema = None;
    let mut first_addon = None;
    for schema in schemas {
        if schema.trim().is_empty() {
            continue;
        }
        if is_addon_schema(&schema) {
            if first_addon.is_none() {
                first_addon = Some(schema);
            }
            continue;
        }
        if first_schema.is_none() {
            first_schema = Some(schema.clone());
        }
        if is_keytao_managed_schema(&schema) {
            return Some(schema);
        }
    }
    first_schema.or(first_addon)
}

#[cfg(any(
    target_os = "linux",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) fn has_base_default_yaml(dir: &Path) -> bool {
    dir.join("default.yaml").is_file()
}

#[cfg(target_os = "linux")]
pub(crate) fn nix_store_rime_data_dirs() -> Vec<PathBuf> {
    let mut paths: Vec<PathBuf> = std::fs::read_dir("/nix/store")
        .ok()
        .into_iter()
        .flatten()
        .filter_map(|entry| entry.ok())
        .filter_map(|entry| {
            entry
                .file_name()
                .into_string()
                .ok()
                .map(|name| (name, entry.path()))
        })
        .filter(|(name, _)| !name.ends_with(".drv") && name.contains("-rime-data-"))
        .map(|(_, path)| path.join("share/rime-data"))
        .filter(|path| has_base_default_yaml(path))
        .collect();
    paths.sort();
    paths.reverse();
    paths
}

pub fn parse_schema_list(content: &str) -> Vec<String> {
    if let Ok(value) = serde_yaml::from_str::<Value>(content) {
        if let Some(list) = value
            .get("patch")
            .and_then(|patch| patch.get("schema_list"))
            .or_else(|| value.get("schema_list"))
        {
            return schema_list_from_yaml(Some(list));
        }
    }
    let mut schemas = Vec::new();
    let mut in_list = false;
    for line in content.lines() {
        let t = line.trim();
        if t.contains("schema_list:") {
            in_list = true;
            continue;
        }
        if in_list {
            if let Some(rest) = t.strip_prefix("- schema:") {
                let schema = clean_yaml_scalar(rest);
                if !schema.is_empty() {
                    schemas.push(schema);
                }
            } else if !t.is_empty() && !t.starts_with('#') && !t.starts_with('-') {
                in_list = false;
            }
        }
    }
    schemas
}

pub fn parse_schema_name(content: &str) -> Option<String> {
    serde_yaml::from_str::<serde_json::Value>(content)
        .ok()?
        .get("schema")?
        .get("name")?
        .as_str()
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .map(ToOwned::to_owned)
}

fn resolved_schema_name(dirs: &RuntimeDirs, schema_id: &str) -> Option<String> {
    [
        dirs.staging_dir.join(format!("{schema_id}.schema.yaml")),
        schema_source_path(&dirs.user_data_dir, dirs.package_shared(), schema_id),
    ]
    .into_iter()
    .filter_map(|path| std::fs::read_to_string(path).ok())
    .find_map(|content| parse_schema_name(&content))
}

/// The trailing `# comment` of a YAML line, or an empty string.
pub fn yaml_inline_comment(line: &str) -> &str {
    line.match_indices('#')
        .find(|(offset, _)| {
            line[..*offset]
                .chars()
                .next_back()
                .is_some_and(char::is_whitespace)
                && serde_yaml::from_str::<serde_yaml::Value>(&line[..*offset]).is_ok()
        })
        .map(|(offset, _)| &line[offset..])
        .unwrap_or_default()
}

pub fn parse_schema_dependencies(content: &str) -> Vec<String> {
    let Ok(root) = serde_yaml::from_str::<serde_json::Value>(content) else {
        return Vec::new();
    };
    let Some(dependencies) = root
        .get("schema")
        .and_then(|schema| schema.get("dependencies"))
        .and_then(serde_json::Value::as_array)
    else {
        return Vec::new();
    };
    dependencies
        .iter()
        .filter_map(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|dependency| !dependency.is_empty())
        .map(ToOwned::to_owned)
        .collect()
}

pub(crate) fn configured_schema_list_from_dir(user_data_dir: &Path) -> Vec<String> {
    let Ok(dirs) = RuntimeDirs::resolve(user_data_dir, user_data_dir) else {
        return Vec::new();
    };
    resolved_configured_schema_list(&dirs)
}

fn resolved_configured_schema_list(dirs: &RuntimeDirs) -> Vec<String> {
    [
        dirs.user_data_dir.join("default.custom.yaml"),
        dirs.user_data_dir.join("default-custom.yaml"),
        dirs.staging_dir.join("default.yaml"),
        dirs.user_data_dir.join("default.yaml"),
    ]
    .into_iter()
    .filter_map(|path| std::fs::read_to_string(path).ok())
    .find_map(|content| {
        let schemas = parse_schema_list(&content);
        let has_empty_schema_list = serde_yaml::from_str::<Value>(&content).is_ok_and(|value| {
            value
                .get("patch")
                .and_then(|patch| patch.get("schema_list"))
                .or_else(|| value.get("schema_list"))
                .is_some_and(|list| list.is_null() || list.as_sequence().is_some_and(Vec::is_empty))
        });
        (!schemas.is_empty() || has_empty_schema_list).then_some(schemas)
    })
    .unwrap_or_default()
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SchemaInstallState {
    pub installed: bool,
    pub deployed: bool,
    pub schemas: Vec<String>,
}

pub const ACTIVE_SCHEME_MANIFEST: &str = ".keytao-active-scheme.json";

/// Rebase a verified package snapshot after copying it into an isolated runtime.
pub fn rebase_active_scheme_manifest(root: &Path) -> Result<(), String> {
    rime_lua::rebase_manifest(root)
}

pub(crate) fn legacy_active_local_manifest(data_dir: &Path) -> Option<serde_json::Value> {
    let state: serde_json::Value =
        serde_json::from_slice(&std::fs::read(data_dir.join("app-state.json")).ok()?).ok()?;
    let key = state["active_scheme"].as_str()?;
    if !key.starts_with("local-") || !state["installed_packages"].as_object()?.contains_key(key) {
        return None;
    }
    let mut manifest: serde_json::Value =
        serde_json::from_slice(&std::fs::read(package_store::active_manifest(data_dir)).ok()?)
            .ok()?;
    if manifest["scheme_key"]
        .as_str()
        .is_some_and(|actual| actual != key)
    {
        return None;
    }
    manifest
        .as_object_mut()?
        .insert("scheme_key".into(), key.into());
    Some(manifest)
}

pub(crate) fn active_package_schema_ids(user_data_dir: &Path) -> HashSet<String> {
    let read = || -> Option<HashSet<String>> {
        let manifest = match std::fs::read(user_data_dir.join(ACTIVE_SCHEME_MANIFEST)) {
            Ok(bytes) => serde_json::from_slice::<serde_json::Value>(&bytes).ok()?,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                if default_user_data_dir().as_deref() != Some(user_data_dir) {
                    return None;
                }
                legacy_active_local_manifest(&dirs::data_local_dir()?.join("ink.rea.keytao-app"))?
            }
            Err(_) => return None,
        };
        if Path::new(manifest["root"].as_str()?) != user_data_dir.canonicalize().ok()? {
            return None;
        }
        if let Some(packages) = manifest["packages"].as_object() {
            return Some(
                packages
                    .values()
                    .filter_map(|package| package["schemas"].as_array())
                    .flatten()
                    .filter_map(serde_json::Value::as_str)
                    .filter(|id| valid_rime_build_id(id))
                    .map(str::to_owned)
                    .collect(),
            );
        }
        if manifest["scheme_key"].as_str()?.is_empty() {
            return None;
        }
        Some(
            manifest["manifest"]
                .as_object()?
                .keys()
                .filter_map(|name| name.strip_suffix(".schema.yaml"))
                .filter(|id| valid_rime_build_id(id))
                .map(str::to_owned)
                .collect(),
        )
    };
    read().unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn parse_schema_list_reads_schema_entries() {
        let content = "patch:\n  schema_list:\n    - schema: keytao\n    - schema: foo\n";
        assert_eq!(parse_schema_list(content), vec!["keytao", "foo"]);
    }

    #[test]
    fn parse_schema_list_strips_inline_comments() {
        let content = "patch:\n  schema_list:\n    - schema: keydo # 键道·我流\n";
        assert_eq!(parse_schema_list(content), vec!["keydo"]);
    }

    #[test]
    fn parse_schema_name_reads_the_display_name() {
        let content = "schema:\n  schema_id: keytao\n  name: 键道\n";
        assert_eq!(parse_schema_name(content).as_deref(), Some("键道"));
    }

    #[test]
    fn parse_schema_dependencies_reads_flow_and_block_sequences() {
        let flow = "schema:\n  schema_id: txjx\n  dependencies: [txjx.cx, txjx.danzi]\n";
        assert_eq!(
            parse_schema_dependencies(flow),
            vec!["txjx.cx", "txjx.danzi"]
        );

        let block =
            "schema:\n  schema_id: xmjd6\n  dependencies:\n    - pinyin_simp\n    - liangfen\n";
        assert_eq!(
            parse_schema_dependencies(block),
            vec!["pinyin_simp", "liangfen"]
        );
    }

    #[test]
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    fn preferred_schema_location_does_not_fall_back_to_default_root() {
        const ROOT_ENV: &str = "KEYTAO_SCHEMA_LOCATION_TEST_ROOT";
        if let Some(root) = std::env::var_os(ROOT_ENV) {
            let root = std::path::PathBuf::from(root);
            let default = super::default_user_data_dir().unwrap();
            assert!(default.starts_with(&root));
            std::fs::create_dir_all(&default).unwrap();
            std::fs::write(
                default.join("default.custom.yaml"),
                "patch:\n  schema_list:\n    - schema: keytao\n",
            )
            .unwrap();
            let custom = root.join("custom");
            std::fs::create_dir_all(&custom).unwrap();
            assert!(super::preferred_schema_location(&custom).is_none());
            return;
        }

        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("keytao-schema-root-{suffix}"));
        std::fs::create_dir_all(&root).unwrap();
        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "schemas::tests::preferred_schema_location_does_not_fall_back_to_default_root",
            ])
            .env(ROOT_ENV, &root)
            .env("HOME", root.join("home"))
            .env("XDG_DATA_HOME", root.join("xdg"))
            .output()
            .unwrap();
        std::fs::remove_dir_all(root).unwrap();
        assert!(
            output.status.success()
                && String::from_utf8_lossy(&output.stdout).contains("1 passed; 0 failed;"),
            "{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
    }

    #[test]
    fn preferred_schema_id_reads_current_user_schema() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-core-schema-test-{suffix}"));
        std::fs::create_dir_all(dir.join("build")).unwrap();
        std::fs::write(
            dir.join("build/default.yaml"),
            "patch:\n  schema_list:\n    - schema: keytao\n",
        )
        .unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: user_schema\n    - schema: xmjd6\n",
        )
        .unwrap();

        assert_eq!(
            preferred_schema_id_from_dir(&dir),
            Some("xmjd6".to_string())
        );

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn preferred_schema_honors_compiled_previous_selection_and_falls_back_when_missing() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-current-schema-{suffix}"));
        std::fs::create_dir_all(dir.join("build")).unwrap();
        std::fs::write(
            dir.join("build/default.yaml"),
            "schema_list:\n  - schema: keytao\n  - schema: selected\n",
        )
        .unwrap();
        std::fs::write(
            dir.join("user.yaml"),
            "var:\n  previously_selected_schema: selected\n",
        )
        .unwrap();
        assert_eq!(
            super::deployed_schema_id_from_dir(&dir).as_deref(),
            Some("keytao")
        );
        std::fs::write(dir.join("build/selected.schema.yaml"), "").unwrap();
        assert_eq!(
            super::deployed_schema_id_from_dir(&dir).as_deref(),
            Some("selected")
        );
        std::fs::remove_file(dir.join("build/selected.schema.yaml")).unwrap();
        assert_eq!(
            super::deployed_schema_id_from_dir(&dir).as_deref(),
            Some("keytao")
        );
        std::fs::write(dir.join("build/selected.schema.yaml"), "").unwrap();
        std::fs::write(
            dir.join("build/default.yaml"),
            "schema_list:\n  - schema: keytao\n",
        )
        .unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: selected\n",
        )
        .unwrap();
        assert_eq!(
            super::deployed_schema_id_from_dir(&dir).as_deref(),
            Some("keytao")
        );
        std::fs::remove_file(dir.join("build/default.yaml")).unwrap();
        assert_eq!(
            super::deployed_schema_id_from_dir(&dir).as_deref(),
            Some("selected")
        );
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn cleared_schema_list_does_not_restore_stale_compiled_addon() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-empty-schema-{suffix}"));
        std::fs::create_dir_all(dir.join("build")).unwrap();
        std::fs::write(
            dir.join("build/default.yaml"),
            "schema_list:\n  - schema: easy_en\n",
        )
        .unwrap();
        std::fs::write(dir.join("build/easy_en.schema.yaml"), "").unwrap();
        std::fs::write(
            dir.join("user.yaml"),
            "var:\n  previously_selected_schema: easy_en\n",
        )
        .unwrap();
        assert_eq!(
            super::deployed_schema_id_from_dir(&dir).as_deref(),
            Some("easy_en")
        );
        for content in ["patch:\n  schema_list: []\n", "patch:\n  schema_list:\n"] {
            std::fs::write(dir.join("default.custom.yaml"), content).unwrap();
            assert!(preferred_schema_id_from_dir(&dir).is_none());
            assert!(super::deployed_schema_id_from_dir(&dir).is_none());
            assert!(super::configured_schema_list_from_dir(&dir).is_empty());
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn preferred_schema_uses_addon_only_without_other_schemas() {
        for addon in [
            "easy_en",
            "wanxiang",
            "rime_ice",
            "rime_mint",
            "rime_frost",
            "triple_pinyin_lssp",
        ] {
            assert_eq!(
                preferred_schema_from_list(vec![addon.into(), "user_schema".into()]),
                Some("user_schema".into())
            );
            assert_eq!(
                preferred_schema_from_list(vec![addon.into(), "keytao".into()]),
                Some("keytao".into())
            );
            assert_eq!(
                preferred_schema_from_list(vec![addon.into()]),
                Some(addon.into())
            );
        }
        assert_eq!(
            preferred_schema_from_list(vec!["wanxiang".into(), "easy_en".into()]),
            Some("wanxiang".into())
        );
    }
}
