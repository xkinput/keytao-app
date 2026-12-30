use super::*;
use crate::runtime_log::Level;
use serde::{Deserialize, Serialize};
use serde_yaml::{Mapping, Value};
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::time::Duration;

const WINDOWS_RIME_BUILD_REPAIR_MARKER: &str = ".keytao-windows-build-repair-v1";
const WINDOWS_RIME_BUILD_REPAIR_MARKER_CONTENT: &str = "complete-v1\n";
const WINDOWS_BUILD_ARTIFACT_REMOVE_RETRIES: usize = 100;
const WINDOWS_BUILD_ARTIFACT_REMOVE_RETRY_DELAY: Duration = Duration::from_millis(100);

fn retryable_windows_build_artifact_error(error: &std::io::Error) -> bool {
    cfg!(target_os = "windows")
        && (error.kind() == std::io::ErrorKind::PermissionDenied
            || matches!(error.raw_os_error(), Some(5 | 32 | 33 | 1224)))
}

#[cfg(target_os = "windows")]
pub(crate) fn retry_windows_build_io<T>(
    mut op: impl FnMut() -> std::io::Result<T>,
) -> std::io::Result<T> {
    let mut retries = 0;
    loop {
        match op() {
            Ok(value) => return Ok(value),
            Err(error)
                if retryable_windows_build_artifact_error(&error)
                    && retries < WINDOWS_BUILD_ARTIFACT_REMOVE_RETRIES =>
            {
                retries += 1;
                std::thread::sleep(WINDOWS_BUILD_ARTIFACT_REMOVE_RETRY_DELAY);
            }
            Err(error) => return Err(error),
        }
    }
}

pub(crate) fn remove_rime_build_artifact(path: &Path) -> Result<bool, String> {
    let mut retries = 0;
    loop {
        match std::fs::remove_file(path) {
            Ok(()) => return Ok(true),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(false),
            Err(error)
                if retryable_windows_build_artifact_error(&error)
                    && retries < WINDOWS_BUILD_ARTIFACT_REMOVE_RETRIES =>
            {
                retries += 1;
                std::thread::sleep(WINDOWS_BUILD_ARTIFACT_REMOVE_RETRY_DELAY);
            }
            Err(error) => {
                return Err(format!(
                    "remove {} after {retries} retries: {error}",
                    path.display()
                ));
            }
        }
    }
}

pub(crate) fn valid_rime_build_id(id: &str) -> bool {
    !id.is_empty()
        && id != "."
        && id != ".."
        && id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-' | b'.'))
}

pub(crate) const DEPLOYING_FILE: &str = ".keytao-deploying";
pub(crate) const DEPLOYED_FILE: &str = ".keytao-deployed";
pub(crate) const SKIPPED_SCHEMAS_FILE: &str = ".keytao-skipped-schemas.json";

pub(crate) fn skipped_schemas(user_data_dir: &Path) -> std::collections::BTreeMap<String, String> {
    skipped_schemas_with_shared(user_data_dir, user_data_dir)
}

fn skipped_schemas_with_shared(
    user_data_dir: &Path,
    shared_dir: &Path,
) -> std::collections::BTreeMap<String, String> {
    let Ok(dirs) = RuntimeDirs::resolve(user_data_dir, shared_dir) else {
        return std::collections::BTreeMap::new();
    };
    std::fs::read(dirs.staging_dir.join(SKIPPED_SCHEMAS_FILE))
        .ok()
        .and_then(|content| serde_json::from_slice(&content).ok())
        .unwrap_or_default()
}

/// Non-blocking warnings from the latest deployment, including deploy children.
pub fn deployment_warning(user_data_dir: &Path) -> Option<String> {
    deployment_warning_with_shared(user_data_dir, user_data_dir)
}

pub fn deployment_warning_with_shared(user_data_dir: &Path, shared_dir: &Path) -> Option<String> {
    let warnings = skipped_schemas_with_shared(user_data_dir, shared_dir);
    (!warnings.is_empty()).then(|| warnings.into_values().collect::<Vec<_>>().join("\n"))
}

pub(crate) fn effective_schema_list(user_data_dir: &Path, schemas: Vec<String>) -> Vec<String> {
    let skipped = skipped_schemas(user_data_dir);
    schemas
        .into_iter()
        .filter(|id| !skipped.contains_key(id))
        .collect()
}

#[derive(Serialize, Deserialize)]
struct DeploymentMarker {
    fingerprint: String,
    schemas: Vec<String>,
}

pub(crate) fn deployment_fingerprint(user_data_dir: &Path) -> Result<String, String> {
    // Mobile apps publish the bundle version only after refreshing shared assets.
    let bundled_version =
        match std::fs::read_to_string(user_data_dir.join("rime-data/.bundled-version")) {
            Ok(version) => version,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => String::new(),
            Err(error) => return Err(format!("read bundled version: {error}")),
        };
    Ok(format!(
        "keytao-core/{};bundled/{bundled_version}",
        env!("CARGO_PKG_VERSION")
    ))
}

pub(crate) fn schema_source_path(
    user_data_dir: &Path,
    package_shared: Option<&Path>,
    id: &str,
) -> PathBuf {
    let name = format!("{id}.schema.yaml");
    let path = user_data_dir.join(&name);
    match package_shared {
        Some(shared) if !path.is_file() => shared.join(name),
        _ => path,
    }
}

fn managed_primary_schemas(user_data_dir: &Path, skip_failed: bool, isolated: bool) -> Vec<String> {
    let schemas: Vec<_> = ["default.custom.yaml", "default-custom.yaml"]
        .into_iter()
        .find_map(|name| std::fs::read_to_string(user_data_dir.join(name)).ok())
        .map(|content| parse_schema_list(&content))
        .unwrap_or_default()
        .into_iter()
        .filter(|schema| valid_rime_build_id(schema))
        .collect();
    let schemas = if skip_failed {
        effective_schema_list(user_data_dir, schemas)
    } else {
        schemas
    };
    if isolated {
        schemas
    } else {
        managed_primary_schemas_from_list(user_data_dir, schemas)
    }
}

fn managed_primary_schemas_from_list(user_data_dir: &Path, schemas: Vec<String>) -> Vec<String> {
    let package_schemas = active_package_schema_ids(user_data_dir);
    let has_primary = schemas
        .iter()
        .any(|schema| is_keytao_managed_schema(schema) || package_schemas.contains(schema));
    schemas
        .into_iter()
        .filter(|schema| {
            is_keytao_managed_schema(schema)
                || package_schemas.contains(schema)
                || (!has_primary && is_addon_schema(schema))
        })
        .collect()
}

pub(crate) fn begin_deployment(user_data_dir: &Path) -> Result<(), String> {
    begin_deployment_with_invalidation(user_data_dir, true)
}

pub(crate) fn begin_deployment_with_invalidation(
    user_data_dir: &Path,
    invalidate: bool,
) -> Result<(), String> {
    let build = RuntimeDirs::resolve(user_data_dir, user_data_dir)?.staging_dir;
    std::fs::create_dir_all(&build)
        .map_err(|error| format!("create {}: {error}", build.display()))?;
    let sentinel = build.join(DEPLOYING_FILE);
    let timestamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    std::fs::write(&sentinel, format!("{timestamp}/{}\n", std::process::id()))
        .map_err(|error| format!("write {}: {error}", sentinel.display()))?;
    for name in [DEPLOYED_FILE, SKIPPED_SCHEMAS_FILE, ".keytao-deploy-failed"] {
        let marker = build.join(name);
        match std::fs::remove_file(&marker) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(format!("remove {}: {error}", marker.display())),
        }
    }
    if invalidate {
        schema_inputs::invalidate_changed_deploy_schemas(
            user_data_dir,
            &configured_schema_list_from_dir(user_data_dir),
        )?;
    }
    regenerate_active_rime_lua(user_data_dir)
}

fn write_deployed_marker(user_data_dir: &Path, schemas: &[String]) -> Result<(), String> {
    let build = RuntimeDirs::resolve(user_data_dir, user_data_dir)?.staging_dir;
    let marker = DeploymentMarker {
        fingerprint: deployment_fingerprint(user_data_dir)?,
        schemas: schemas.to_vec(),
    };
    let content = serde_json::to_vec(&marker).map_err(|error| error.to_string())?;
    write_file_atomic(&build.join(DEPLOYED_FILE), &content)
        .map_err(|error| format!("publish deployment marker: {error}"))
}

fn persist_standalone_addon_selection(user_data_dir: &Path) -> Result<(), String> {
    let schemas = effective_schema_list(
        user_data_dir,
        configured_schema_list_from_dir(user_data_dir),
    );
    let Some(schema) = schemas.first().filter(|_| {
        schemas.iter().all(|schema| is_addon_schema(schema))
            || !skipped_schemas(user_data_dir).is_empty()
    }) else {
        return Ok(());
    };
    let path = user_data_dir.join("user.yaml");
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
    let mapping = value
        .as_mapping_mut()
        .ok_or("user.yaml must be a YAML mapping")?;
    let vars = mapping
        .entry(Value::String("var".into()))
        .or_insert_with(|| Value::Mapping(Mapping::new()))
        .as_mapping_mut()
        .ok_or("user.yaml var must be a YAML mapping")?;
    if !schemas.iter().all(|schema| is_addon_schema(schema))
        && vars
            .get(Value::String("previously_selected_schema".into()))
            .and_then(Value::as_str)
            .is_some_and(|selected| schemas.iter().any(|schema| schema == selected))
    {
        return Ok(());
    }
    vars.insert(
        Value::String("previously_selected_schema".into()),
        Value::String(schema.clone()),
    );
    let content = serde_yaml::to_string(&value).map_err(|error| error.to_string())?;
    write_file_atomic(&path, content.as_bytes())
        .map_err(|error| format!("save {}: {error}", path.display()))
}

/// Publish readiness only after every deployment step has succeeded.
pub fn complete_deployment(user_data_dir: &Path) -> Result<(), String> {
    complete_deployment_with_cleanup(user_data_dir, || Ok(()))
}

/// Keep deployment gated until verification and compiled-output cleanup finish.
pub fn complete_deployment_with_cleanup(
    user_data_dir: &Path,
    cleanup: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    let dirs = RuntimeDirs::resolve(user_data_dir, user_data_dir)?;
    complete_resolved_deployment(&dirs.user_data_dir, dirs.package_shared(), cleanup)
}

pub(crate) fn complete_resolved_deployment(
    user_data_dir: &Path,
    package_shared: Option<&Path>,
    cleanup: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    let build = RuntimeDirs::resolve(user_data_dir, user_data_dir)?.staging_dir;
    let schemas = managed_primary_schemas(user_data_dir, true, package_shared.is_some());
    if schemas.is_empty()
        || !schemas.iter().all(|schema| {
            schema_source_path(user_data_dir, package_shared, schema).is_file()
                && build.join(format!("{schema}.schema.yaml")).is_file()
        })
    {
        return Err("managed primary schemas are not deployed".into());
    }
    let effective = effective_schema_list(
        user_data_dir,
        configured_schema_list_from_dir(user_data_dir),
    );
    write_effective_default_schema_list(user_data_dir, &effective)?;
    patch_neutral_grammar(user_data_dir);
    persist_standalone_addon_selection(user_data_dir)?;
    if let Err(error) = schema_inputs::record_resolved_schema_input_fingerprints(
        user_data_dir,
        &effective,
        package_shared,
    ) {
        crate::rt_log!(
            Level::Info,
            "rime",
            "schema_input_cache_write_failed",
            msg = error
        );
    }
    cleanup()?;
    write_deployed_marker(user_data_dir, &schemas)?;
    let sentinel = build.join(DEPLOYING_FILE);
    match std::fs::remove_file(&sentinel) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(format!("remove {}: {error}", sentinel.display())),
    }
}

pub(crate) fn write_effective_default_schema_list(
    user_data_dir: &Path,
    effective: &[String],
) -> Result<(), String> {
    let default_path = RuntimeDirs::resolve(user_data_dir, user_data_dir)?
        .staging_dir
        .join("default.yaml");
    if default_path.is_file() {
        let content = std::fs::read(&default_path).map_err(|error| error.to_string())?;
        let mut default: Value =
            serde_yaml::from_slice(&content).map_err(|error| error.to_string())?;
        if schema_list_from_yaml(default.get("schema_list")) != effective {
            default
                .as_mapping_mut()
                .ok_or("deployed default.yaml must be a mapping")?
                .insert(
                    Value::String("schema_list".into()),
                    make_schema_list_value(effective),
                );
            let content = serde_yaml::to_string(&default).map_err(|error| error.to_string())?;
            write_file_atomic(&default_path, content.as_bytes())
                .map_err(|error| format!("save effective schema list: {error}"))?;
        }
    }
    Ok(())
}

pub fn schema_install_state(user_data_dir: &Path) -> SchemaInstallState {
    schema_install_state_with_shared(user_data_dir, user_data_dir)
}

/// Report deployment freshness against the same bundled assets used for deployment.
pub fn schema_install_state_with_shared(
    user_data_dir: &Path,
    shared_dir: &Path,
) -> SchemaInstallState {
    if let Some(schema) = runtime_libjd::active_libjd_schema(user_data_dir) {
        return SchemaInstallState {
            installed: true,
            deployed: true,
            schemas: vec![schema.id],
        };
    }
    let Ok(dirs) = RuntimeDirs::resolve(user_data_dir, shared_dir) else {
        return SchemaInstallState::default();
    };
    let state = resolved_schema_install_state(&dirs);
    #[cfg(any(
        target_os = "linux",
        target_os = "windows",
        target_os = "macos",
        target_os = "android",
        target_os = "ios"
    ))]
    if state.deployed
        && dirs.active_package_key.is_some()
        && !isolated_deploy::package_receipt_matches(user_data_dir, &dirs)
    {
        return SchemaInstallState {
            deployed: false,
            ..state
        };
    }
    state
}

/// The IME can keep using the last committed build while source edits await deployment.
pub fn schema_build_is_available(user_data_dir: &Path) -> bool {
    RuntimeDirs::resolve(user_data_dir, user_data_dir)
        .is_ok_and(|dirs| resolved_schema_install_state(&dirs).deployed)
}

pub fn isolated_ime_schema_state(control_root: &Path, shared: &Path) -> Option<SchemaInstallState> {
    match RuntimeDirs::resolve(control_root, shared) {
        Ok(dirs) if dirs.active_package_key.is_some() => Some(resolved_schema_install_state(&dirs)),
        Ok(dirs) if dirs.user_data_dir == control_root => None,
        _ => Some(SchemaInstallState::default()),
    }
}

pub(crate) fn resolved_schema_install_state(dirs: &RuntimeDirs) -> SchemaInstallState {
    let package_shared = dirs.package_shared();
    let user_data_dir = dirs.user_data_dir.as_path();
    let build = &dirs.staging_dir;
    let marker = std::fs::read(build.join(DEPLOYED_FILE))
        .ok()
        .and_then(|content| serde_json::from_slice::<DeploymentMarker>(&content).ok());
    let committed = marker.as_ref().filter(|marker| {
        package_shared.is_some()
            && !build.join(DEPLOYING_FILE).exists()
            && build.join("default.yaml").is_file()
            && !marker.schemas.is_empty()
            && marker.schemas.iter().all(|id| {
                valid_rime_build_id(id) && build.join(format!("{id}.schema.yaml")).is_file()
            })
    });
    if let Some(marker) = committed {
        // A new source selection can fail to compile while the published build is still usable.
        return SchemaInstallState {
            installed: true,
            deployed: true,
            schemas: marker.schemas.clone(),
        };
    }
    let installed_schemas = managed_primary_schemas(user_data_dir, false, package_shared.is_some());
    let schemas = managed_primary_schemas(user_data_dir, true, package_shared.is_some());
    let skipped = skipped_schemas(user_data_dir);

    let installed = !installed_schemas.is_empty()
        && installed_schemas.iter().all(|schema| {
            schema_source_path(user_data_dir, package_shared, schema).is_file()
                || skipped.contains_key(schema)
        });
    let deployed = installed
        && !schemas.is_empty()
        && schemas
            .iter()
            .all(|schema| build.join(format!("{schema}.schema.yaml")).is_file())
        && !build.join(DEPLOYING_FILE).exists()
        && marker.is_some_and(|marker| {
            deployment_fingerprint(user_data_dir).is_ok_and(|current| marker.fingerprint == current)
                && schemas.iter().all(|schema| marker.schemas.contains(schema))
        });

    SchemaInstallState {
        installed,
        deployed,
        schemas,
    }
}

/// Remove compiled outputs owned by schemas and dictionaries that are about to
/// be replaced. librime will recreate them during the next app-owned deploy.
pub fn invalidate_rime_build_artifacts(
    user_data_dir: &Path,
    schema_ids: &[String],
    dictionary_ids: &[String],
) -> Result<Vec<String>, String> {
    let build_dir = RuntimeDirs::resolve(user_data_dir, user_data_dir)?.staging_dir;
    if !build_dir.is_dir() {
        return Ok(Vec::new());
    }

    let mut relative_paths = HashSet::new();
    if !schema_ids.is_empty() || !dictionary_ids.is_empty() {
        relative_paths.insert("default.yaml".to_string());
    }
    for id in schema_ids
        .iter()
        .map(String::as_str)
        .filter(|id| valid_rime_build_id(id))
    {
        relative_paths.insert(format!("{id}.schema.yaml"));
        relative_paths.insert(format!("{id}.prism.bin"));
    }
    for id in dictionary_ids
        .iter()
        .map(String::as_str)
        .filter(|id| valid_rime_build_id(id))
    {
        relative_paths.insert(format!("{id}.table.bin"));
        relative_paths.insert(format!("{id}.reverse.bin"));
    }

    let mut removed = Vec::new();
    for relative in relative_paths {
        let path = build_dir.join(&relative);
        if remove_rime_build_artifact(&path)? {
            removed.push(format!("build/{relative}"));
        }
    }
    removed.sort();
    Ok(removed)
}

pub fn windows_rime_build_repair_required(user_data_dir: &Path) -> bool {
    let Ok(dirs) = RuntimeDirs::resolve(user_data_dir, user_data_dir) else {
        return true;
    };
    if dirs.active_package_key.is_some()
        || std::fs::read_to_string(user_data_dir.join(WINDOWS_RIME_BUILD_REPAIR_MARKER))
            .is_ok_and(|content| content == WINDOWS_RIME_BUILD_REPAIR_MARKER_CONTENT)
    {
        return false;
    }

    configured_schema_list_from_dir(user_data_dir)
        .into_iter()
        .any(|schema| {
            is_keytao_managed_schema(&schema)
                && user_data_dir
                    .join(format!("{schema}.schema.yaml"))
                    .is_file()
        })
}

pub fn mark_windows_rime_build_repair_complete(user_data_dir: &Path) -> Result<(), String> {
    std::fs::create_dir_all(user_data_dir)
        .map_err(|error| format!("create {}: {error}", user_data_dir.display()))?;
    let marker = user_data_dir.join(WINDOWS_RIME_BUILD_REPAIR_MARKER);
    write_file_atomic(&marker, WINDOWS_RIME_BUILD_REPAIR_MARKER_CONTENT.as_bytes())
        .map_err(|error| format!("write {}: {error}", marker.display()))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(target_os = "windows")]
    use std::os::windows::fs::OpenOptionsExt;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn schema_install_state_requires_source_and_matching_deployment() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-schema-state-test-{suffix}"));
        let build = dir.join("build");
        std::fs::create_dir_all(&build).unwrap();

        let empty = schema_install_state(&dir);
        assert!(!empty.installed);
        assert!(!empty.deployed);
        assert!(empty.schemas.is_empty());

        std::fs::write(build.join("keytao.schema.yaml"), "schema: {}\n").unwrap();
        let build_only = schema_install_state(&dir);
        assert!(
            !build_only.installed,
            "build residue is not an installation"
        );
        assert!(
            !build_only.deployed,
            "build residue cannot be usable by itself"
        );

        std::fs::write(
            dir.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: keydo\n",
        )
        .unwrap();
        std::fs::write(dir.join("keydo.schema.yaml"), "schema: {}\n").unwrap();
        let source_only = schema_install_state(&dir);
        assert!(source_only.installed);
        assert!(
            !source_only.deployed,
            "a newly installed scheme needs manual deployment"
        );
        assert_eq!(source_only.schemas, vec!["keydo"]);

        std::fs::write(build.join("keydo.schema.yaml"), "schema: {}\n").unwrap();
        super::complete_deployment(&dir).unwrap();
        let ready = schema_install_state(&dir);
        assert!(ready.installed);
        assert!(ready.deployed);
        assert_eq!(ready.schemas, vec!["keydo"]);

        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn schema_install_state_tracks_standalone_addons_until_main_scheme_is_installed() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-addon-schema-state-{suffix}"));
        std::fs::create_dir_all(dir.join("build")).unwrap();
        for addon in [
            "easy_en",
            "wanxiang",
            "rime_ice",
            "rime_mint",
            "rime_frost",
            "triple_pinyin_lssp",
        ] {
            std::fs::write(
                dir.join("default.custom.yaml"),
                format!("patch:\n  schema_list:\n    - schema: {addon}\n"),
            )
            .unwrap();
            std::fs::write(dir.join(format!("{addon}.schema.yaml")), "schema: {}\n").unwrap();
            let installed = schema_install_state(&dir);
            assert!(installed.installed);
            assert!(!installed.deployed);
            assert_eq!(installed.schemas, [addon]);
            std::fs::write(
                dir.join(format!("build/{addon}.schema.yaml")),
                "schema: {}\n",
            )
            .unwrap();
            super::complete_deployment(&dir).unwrap();
            assert!(schema_install_state(&dir).deployed);

            std::fs::write(
                dir.join("default.custom.yaml"),
                format!("patch:\n  schema_list:\n    - schema: keytao\n    - schema: {addon}\n"),
            )
            .unwrap();
            std::fs::write(dir.join("keytao.schema.yaml"), "schema: {}\n").unwrap();
            std::fs::write(dir.join("build/keytao.schema.yaml"), "schema: {}\n").unwrap();
            std::fs::remove_file(dir.join(format!("{addon}.schema.yaml"))).unwrap();
            super::complete_deployment(&dir).unwrap();
            let main = schema_install_state(&dir);
            assert!(main.installed);
            assert!(main.deployed);
            assert_eq!(main.schemas, ["keytao"]);
        }
        std::fs::write(
            dir.join("default.custom.yaml"),
            "patch:\n  schema_list: []\n",
        )
        .unwrap();
        let empty = schema_install_state(&dir);
        assert!(!empty.installed);
        assert!(!empty.deployed);
        assert!(empty.schemas.is_empty());
        assert!(super::complete_deployment(&dir).is_err());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn complete_deployment_persists_standalone_default_without_changing_main_selection() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-addon-selection-{suffix}"));
        std::fs::create_dir_all(dir.join("build")).unwrap();
        for schema in ["wanxiang", "easy_en", "keytao"] {
            std::fs::write(dir.join(format!("{schema}.schema.yaml")), "schema: {}\n").unwrap();
            std::fs::write(
                dir.join(format!("build/{schema}.schema.yaml")),
                "schema: {}\n",
            )
            .unwrap();
        }
        let standalone = "patch:\n  schema_list:\n    - schema: wanxiang\n    - schema: easy_en\n";
        std::fs::write(dir.join("default.custom.yaml"), standalone).unwrap();
        let user_path = dir.join("user.yaml");
        let user =
            "custom_key: keep\nvar:\n  previously_selected_schema: easy_en\n  option: true\n";
        std::fs::write(&user_path, user).unwrap();
        super::complete_deployment(&dir).unwrap();
        let selected: serde_yaml::Value =
            serde_yaml::from_slice(&std::fs::read(&user_path).unwrap()).unwrap();
        assert_eq!(
            selected["var"]["previously_selected_schema"].as_str(),
            Some("wanxiang")
        );
        assert_eq!(selected["var"]["option"].as_bool(), Some(true));
        assert_eq!(selected["custom_key"].as_str(), Some("keep"));

        std::fs::write(dir.join("default.custom.yaml"), "patch:\n  schema_list:\n    - schema: keytao\n    - schema: easy_en\n    - schema: wanxiang\n").unwrap();
        std::fs::write(&user_path, user).unwrap();
        super::complete_deployment(&dir).unwrap();
        assert_eq!(std::fs::read_to_string(&user_path).unwrap(), user);

        std::fs::write(dir.join("default.custom.yaml"), standalone).unwrap();
        for invalid in ["[invalid", "scalar", "var: scalar\n"] {
            std::fs::write(&user_path, invalid).unwrap();
            super::begin_deployment(&dir).unwrap();
            assert!(super::complete_deployment(&dir).is_err());
            assert_eq!(std::fs::read_to_string(&user_path).unwrap(), invalid);
            assert!(!dir.join("build").join(super::DEPLOYED_FILE).exists());
            assert!(dir.join("build").join(super::DEPLOYING_FILE).exists());
        }
        #[cfg(unix)]
        {
            std::fs::remove_file(&user_path).unwrap();
            let target = dir.join("original-user.yaml");
            std::fs::write(&target, user).unwrap();
            std::os::unix::fs::symlink(&target, &user_path).unwrap();
            assert!(super::complete_deployment(&dir)
                .unwrap_err()
                .contains("symbolic link"));
            assert_eq!(std::fs::read_to_string(target).unwrap(), user);
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn schema_install_state_accepts_legacy_installed_local_manifest() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-legacy-local-state-{suffix}"));
        std::fs::create_dir_all(super::package_store::root(&dir)).unwrap();
        let mut state = serde_json::json!({
            "active_scheme": "local-example", "installed_packages": {"local-example": {}}
        });
        let state_path = dir.join("app-state.json");
        std::fs::write(&state_path, state.to_string()).unwrap();
        let manifest = serde_json::json!({
            "root": dir.canonicalize().unwrap(), "manifest": {"example.schema.yaml": "hash"}
        });
        std::fs::write(
            super::package_store::active_manifest(&dir),
            manifest.to_string(),
        )
        .unwrap();
        let restored = super::legacy_active_local_manifest(&dir).unwrap();
        assert_eq!(restored["scheme_key"], "local-example");
        std::fs::write(
            dir.join(super::ACTIVE_SCHEME_MANIFEST),
            restored.to_string(),
        )
        .unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: example\n",
        )
        .unwrap();
        std::fs::write(dir.join("example.schema.yaml"), "schema: {}\n").unwrap();
        assert!(schema_install_state(&dir).installed);
        state["installed_packages"] = serde_json::json!({});
        std::fs::write(&state_path, state.to_string()).unwrap();
        assert!(super::legacy_active_local_manifest(&dir).is_none());
        state["active_scheme"] = serde_json::json!("keytao");
        state["installed_packages"] = serde_json::json!({"keytao": {}});
        std::fs::write(&state_path, state.to_string()).unwrap();
        assert!(super::legacy_active_local_manifest(&dir).is_none());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn schema_install_state_ignores_shared_and_stale_user_schemas() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-shared-schema-state-{suffix}"));
        std::fs::create_dir_all(dir.join("shared")).unwrap();
        std::fs::create_dir_all(dir.join("build")).unwrap();
        std::fs::write(dir.join("shared/luna_pinyin.schema.yaml"), "schema: {}\n").unwrap();
        std::fs::write(dir.join("keytao.schema.yaml"), "schema: {}\n").unwrap();
        std::fs::write(dir.join("build/keytao.schema.yaml"), "schema: {}\n").unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: keytao\n    - schema: luna_pinyin\n    - schema: stale\n",
        ).unwrap();
        super::complete_deployment(&dir).unwrap();
        let state = schema_install_state(&dir);
        assert!(state.installed);
        assert!(state.deployed);
        assert_eq!(state.schemas, ["keytao"]);
        std::fs::remove_file(dir.join("keytao.schema.yaml")).unwrap();
        assert!(!schema_install_state(&dir).installed);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn schema_install_state_counts_only_registered_active_package_schemas() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-local-schema-state-{suffix}"));
        std::fs::create_dir_all(dir.join("build")).unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: example\n    - schema: auxiliary\n    - schema: luna_pinyin\n    - schema: stale\n",
        ).unwrap();
        std::fs::write(dir.join("example.schema.yaml"), "schema: {}\n").unwrap();
        let mut manifest = serde_json::json!({
            "root": dir.canonicalize().unwrap(), "scheme_key": "local-example",
            "manifest": {"example.schema.yaml": "hash", "auxiliary.schema.yaml": "hash", "nested/stale.schema.yaml": "hash"}
        });
        let marker = dir.join(super::ACTIVE_SCHEME_MANIFEST);
        assert!(!schema_install_state(&dir).installed);
        std::fs::write(&marker, manifest.to_string()).unwrap();
        let incomplete = schema_install_state(&dir);
        assert_eq!(incomplete.schemas, ["example", "auxiliary"]);
        assert!(!incomplete.installed);
        std::fs::write(dir.join("auxiliary.schema.yaml"), "schema: {}\n").unwrap();
        let installed = schema_install_state(&dir);
        assert!(installed.installed);
        assert!(!installed.deployed);
        for id in ["example", "auxiliary"] {
            std::fs::write(dir.join(format!("build/{id}.schema.yaml")), "schema: {}\n").unwrap();
        }
        super::complete_deployment(&dir).unwrap();
        assert!(schema_install_state(&dir).deployed);
        manifest["scheme_key"] = serde_json::json!("keytao");
        std::fs::write(&marker, manifest.to_string()).unwrap();
        assert!(schema_install_state(&dir).installed);
        std::fs::write(
            dir.join("default.custom.yaml"),
            "patch: {schema_list: [{schema: example}]}",
        )
        .unwrap();
        std::fs::remove_file(dir.join("auxiliary.schema.yaml")).unwrap();
        assert_eq!(schema_install_state(&dir).schemas, ["example"]);
        assert!(schema_install_state(&dir).installed);
        manifest["scheme_key"] = serde_json::json!("local-example");
        manifest["root"] = serde_json::json!(dir.join("other"));
        std::fs::write(&marker, manifest.to_string()).unwrap();
        assert!(!schema_install_state(&dir).installed);
        std::fs::write(&marker, "invalid json").unwrap();
        assert!(!schema_install_state(&dir).installed);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn invalidating_package_build_artifacts_preserves_unrelated_outputs() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-build-invalidate-test-{suffix}"));
        let build = dir.join("build");
        std::fs::create_dir_all(&build).unwrap();
        for name in [
            "default.yaml",
            "keydo.schema.yaml",
            "keydo.prism.bin",
            "keydo.table.bin",
            "keydo.reverse.bin",
            "keytao.schema.yaml",
            "keytao.table.bin",
        ] {
            std::fs::write(build.join(name), name).unwrap();
        }

        let removed =
            invalidate_rime_build_artifacts(&dir, &["keydo".to_string()], &["keydo".to_string()])
                .unwrap();

        assert_eq!(
            removed,
            vec![
                "build/default.yaml",
                "build/keydo.prism.bin",
                "build/keydo.reverse.bin",
                "build/keydo.schema.yaml",
                "build/keydo.table.bin",
            ]
        );
        assert!(build.join("keytao.schema.yaml").is_file());
        assert!(build.join("keytao.table.bin").is_file());
        std::fs::remove_dir_all(dir).ok();
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn invalidating_build_artifact_waits_for_windows_file_lock() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-build-lock-test-{suffix}"));
        let build = dir.join("build");
        std::fs::create_dir_all(&build).unwrap();
        let table = build.join("keydo.table.bin");
        std::fs::write(&table, "locked").unwrap();
        let locked = std::fs::OpenOptions::new()
            .read(true)
            .share_mode(0)
            .open(&table)
            .unwrap();
        let release = std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(300));
            drop(locked);
        });

        let removed = invalidate_rime_build_artifacts(&dir, &[], &["keydo".to_string()]).unwrap();

        release.join().unwrap();
        assert!(removed.contains(&"build/keydo.table.bin".to_string()));
        assert!(!table.exists());
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn windows_build_repair_is_required_until_marked_complete() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-windows-repair-test-{suffix}"));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: keydo\n",
        )
        .unwrap();
        std::fs::write(
            dir.join("keydo.schema.yaml"),
            "schema:\n  schema_id: keydo\n",
        )
        .unwrap();

        assert!(windows_rime_build_repair_required(&dir));
        mark_windows_rime_build_repair_complete(&dir).unwrap();
        assert!(!windows_rime_build_repair_required(&dir));
        std::fs::remove_dir_all(dir).ok();
    }
}
