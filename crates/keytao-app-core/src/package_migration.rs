use crate::{
    Core, CoreError, package_activation, package_store::PackageStore, packages::safe_path,
};
use keytao_core::{ReloadStamp, RuntimeDirs, isolated_deploy, runtime_log::AppOperation};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::ErrorKind,
    path::{Path, PathBuf},
};

pub(crate) const MIGRATIONS_DIR: &str = "migrations";
pub(crate) const BACKUP_DIR: &str = "legacy-backup";
const BACKUP_COMPLETE: &str = "runtime/.keytao-backup-complete";

#[derive(Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
struct MigrationMarker {
    version: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    backup_dir: Option<String>,
    #[serde(default)]
    notified: bool,
}

pub async fn ensure_before_write(core: &Core, root: &Path) -> Result<(), CoreError> {
    ensure_before_write_tracked(core, root).await.map(|_| ())
}

pub(crate) async fn ensure_before_write_tracked(core: &Core, root: &Path) -> Result<u64, CoreError> {
    if let Err(error) = crate::rime_sync::ensure_installation(core, root) {
        tracing::warn!(%error, "Rime installation metadata creation will retry");
    }
    if RuntimeDirs::migration_complete(root) {
        return Ok(0);
    }
    AppOperation::run("migrate_scheme_packages", || {
        migrate_if_needed_tracked(core, root).map(|(_, delta)| delta)
    })
}

pub fn start_app(core: &Core, root: &Path) -> Result<(), CoreError> {
    let shared = crate::deploy::deploy_shared_data_dir(core, root);
    migrate_if_needed(core, root, &shared)?;
    crate::grammar_models::retry_pending_model_deletes(root);
    crate::wanxiang::reclaim_abandoned_work(root);
    crate::wanxiang::prune_stale_download_leftovers(root);
    keytao_core::isolated_deploy::prune_stale_deploy_artifacts(root);
    keytao_core::prune_rime_logs_for_root(root);
    crate::libjd::prune_legacy_engine_versions(&core.env().data_dir);
    crate::packages::restore_repaired_runtimes(core, root);
    if let Err(error) = crate::package_orphans::prune_orphan_runtime_builds(core, root) {
        tracing::warn!(%error, "Could not prune orphan runtime builds");
    }
    Ok(())
}

pub fn migrate_if_needed(core: &Core, root: &Path, _bundled: &Path) -> Result<bool, CoreError> {
    if let Err(error) = crate::rime_sync::ensure_installation(core, root) {
        tracing::warn!(%error, "Rime installation metadata creation will retry");
    }
    if RuntimeDirs::migration_complete(root) {
        return Ok(false);
    }
    AppOperation::run("migrate_scheme_packages", || {
        migrate_if_needed_inner(core, root)
    })
}

fn migrate_if_needed_inner(core: &Core, root: &Path) -> Result<bool, CoreError> {
    migrate_if_needed_tracked(core, root).map(|(migrated, _)| migrated)
}

fn migrate_if_needed_tracked(core: &Core, root: &Path) -> Result<(bool, u64), CoreError> {
    if !RuntimeDirs::needs_migration(root) {
        if fs::symlink_metadata(root).is_ok_and(|meta| meta.is_dir()) {
            if let Ok(root) = checked_root(root) {
                let _ = isolated_deploy::with_migration_lock(&root, || {
                    if !RuntimeDirs::migration_complete(&root) && !RuntimeDirs::needs_migration(&root)
                    {
                        initialize_fresh_isolated_marker(core, &root)
                            .map_err(|error| error.to_string())?;
                    }
                    Ok(())
                });
            }
        }
        return Ok((false, 0));
    }
    let root = checked_root(root)?;
    isolated_deploy::with_migration_lock(&root, || {
        if !RuntimeDirs::needs_migration(&root) {
            return Ok((false, 0));
        }
        let delta =
            backup_and_reset_to_isolated(core, &root).map_err(|error| error.to_string())?;
        Ok((true, delta))
    })
    .map_err(|error| {
        tracing::error!(%error, "Package directory backup migration failed");
        CoreError::Other(format!("方案目录迁移失败：{error}"))
    })
}

#[cfg(any(target_os = "linux", target_os = "macos", target_os = "windows"))]
pub fn migrate_default_if_needed(root: &Path, bundled: &Path) -> Result<bool, CoreError> {
    if !RuntimeDirs::needs_migration(root) {
        return Ok(false);
    }
    struct Sink;
    impl crate::EventSink for Sink {
        fn emit(&self, _: crate::CoreEvent) {}
    }
    let data_dir = dirs::data_local_dir()
        .ok_or_else(|| CoreError::Other("Cannot determine app data directory".into()))?
        .join("ink.rea.keytao-app");
    let core = Core::new_for_migration(
        crate::AppEnv {
            cache_dir: data_dir.join("cache"),
            data_dir,
            resource_dir: bundled.to_owned(),
            app_version: env!("CARGO_PKG_VERSION").into(),
            #[cfg(target_os = "linux")]
            platform: crate::Platform::Linux,
            #[cfg(target_os = "macos")]
            platform: crate::Platform::MacOs,
            #[cfg(target_os = "windows")]
            platform: crate::Platform::Windows,
        },
        std::sync::Arc::new(Sink),
    )?;
    migrate_if_needed(&core, root, bundled)
}

pub fn pending_backup_notice(root: &Path) -> Result<Option<String>, CoreError> {
    if !root.try_exists()? {
        return Ok(None);
    }
    let path = marker_path(root)?;
    let bytes = match fs::read(path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    let Ok(marker) = serde_json::from_slice::<MigrationMarker>(&bytes) else {
        return Ok(None);
    };
    if marker.version != RuntimeDirs::MIGRATION_VERSION || marker.notified {
        return Ok(None);
    }
    Ok(marker.backup_dir.filter(|dir| {
        let path = Path::new(dir);
        path.parent() == Some(root.join(MIGRATIONS_DIR).as_path())
            && path.file_name().and_then(|name| name.to_str()).is_some_and(|name| {
                safe_path(root, &format!("{MIGRATIONS_DIR}/{name}")).is_ok_and(|backup| backup.is_dir())
            })
    }))
}

pub fn dismiss_backup_notice(root: &Path) -> Result<(), CoreError> {
    if !root.try_exists()? {
        return Ok(());
    }
    let root = checked_root(root)?;
    isolated_deploy::with_migration_lock(&root, || {
        let path = marker_path(&root).map_err(|error| error.to_string())?;
        let bytes = match fs::read(&path) {
            Ok(bytes) => bytes,
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(error.to_string()),
        };
        let Ok(mut marker) = serde_json::from_slice::<MigrationMarker>(&bytes) else {
            return Ok(());
        };
        if !marker.notified {
            marker.notified = true;
            let serialized = serde_json::to_vec(&marker).map_err(|error| error.to_string())?;
            crate::scheme_files::write_file_atomic(&path, &serialized)
                .map_err(|error| error.to_string())?;
        }
        Ok(())
    })
    .map_err(CoreError::Other)
}

fn backup_and_reset_to_isolated(core: &Core, root: &Path) -> Result<u64, CoreError> {
    let _ = package_activation::recover(core);
    let marker_file = marker_path(root)?;
    let version_dir = fs::read(&marker_file)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<MigrationMarker>(&bytes).ok())
        .filter(|marker| marker.version == 0)
        .and_then(|marker| marker.backup_dir.map(PathBuf::from))
        .filter(|path| path.parent() == Some(root.join(MIGRATIONS_DIR).as_path()))
        .and_then(|path| path.file_name()?.to_str().map(str::to_owned))
        .unwrap_or_else(|| sanitize_version(&core.env().app_version));
    let backup_dir =
        safe_path(root, &format!("{MIGRATIONS_DIR}/{version_dir}")).map_err(CoreError::Other)?;
    fs::create_dir_all(&backup_dir)?;
    // Both startup paths must retry even after the last flat file has been archived.
    let mut marker = MigrationMarker {
        version: 0,
        backup_dir: Some(backup_dir.to_string_lossy().into_owned()),
        notified: false,
    };
    crate::scheme_files::write_file_atomic(&marker_file, &serde_json::to_vec(&marker)?)?;
    let mut retained = vec![marker_file.clone()];
    if let Ok(sync_dir) = crate::runtime_materialize::legacy_sync_dir(root) {
        retained.push(sync_dir);
    }
    if let Ok(lexical) = lexical_sync_path(root) {
        retained.push(lexical);
    }
    let mut adopted_flat = Vec::new();
    preserve_dictionary_data(core, root, &mut retained, &mut adopted_flat)?;

    move_root_entries(root, root, &backup_dir, &retained)?;
    if !adopted_flat.is_empty()
        && let Some(backup_name) = backup_dir.file_name().and_then(|n| n.to_str())
    {
        let _ =
            crate::packages::record_backup_adopted_entries(root, "", backup_name, &adopted_flat);
    }

    let store_root = PackageStore::new(core).root();
    let root_store = root.join("scheme-packages");
    let same_store = store_root == root_store
        || (store_root.canonicalize().ok().is_some()
            && store_root.canonicalize().ok() == root_store.canonicalize().ok());
    if !same_store && fs::symlink_metadata(&store_root).is_ok_and(|meta| meta.is_dir()) {
        let target_name = if backup_dir.join("scheme-packages").exists() {
            "app-scheme-packages"
        } else {
            "scheme-packages"
        };
        move_store_entries(&store_root, &backup_subdirectory(&backup_dir.join(target_name))?)?;
    }

    let (_, revision_delta) = core.update_state_with_revision_delta(|state| {
        state.installed_packages.clear();
        state.active_scheme = None;
        state.last_deploy = None;
        state.dismissed_scheme_updates.clear();
    })?;

    fs::create_dir_all(root.join("runtime/.unselected"))?;
    fs::create_dir_all(&root_store)?;
    let empty_manifest = serde_json::to_vec(&serde_json::json!({
        "active_package": serde_json::Value::Null,
        "runtime_migration_version": RuntimeDirs::MIGRATION_VERSION,
    }))?;
    crate::scheme_files::write_file_atomic(
        &root_store.join("active-manifest.json"),
        &empty_manifest,
    )?;
    if !same_store {
        fs::create_dir_all(&store_root)?;
        crate::scheme_files::write_file_atomic(
            &store_root.join("active-manifest.json"),
            &empty_manifest,
        )?;
    }

    safe_path(root, keytao_core::RELOAD_STAMP_FILE_NAME).map_err(CoreError::Other)?;
    ReloadStamp::write(root).map_err(CoreError::Other)?;

    marker.version = RuntimeDirs::MIGRATION_VERSION;
    crate::scheme_files::write_file_atomic(&marker_file, &serde_json::to_vec(&marker)?)?;

    // Only strip compiled build/ and KeyTao-owned models from the migration backup
    // AFTER the migration marker has committed, so any failure keeps build/ intact.
    let backed_up_build = backup_dir.join("build");
    if fs::symlink_metadata(&backed_up_build)
        .is_ok_and(|meta| meta.is_dir() && !crate::package_fs::is_link(&meta))
    {
        let _ = crate::package_fs::remove_dir_all(&backed_up_build);
    }
    crate::grammar_models::strip_managed_models_in_backup(root, &backup_dir);
    Ok(revision_delta)
}

fn sanitize_version(raw: &str) -> String {
    let trimmed = raw.trim();
    let candidate = if trimmed.is_empty() {
        env!("CARGO_PKG_VERSION")
    } else {
        trimmed
    };
    let sanitized: String = candidate
        .chars()
        .map(|ch| {
            if ch.is_ascii_alphanumeric() || matches!(ch, '.' | '-' | '_' | '+') {
                ch
            } else {
                '_'
            }
        })
        .collect();
    let clean = sanitized.trim_matches('.').trim_matches('_');
    if clean.is_empty() {
        format!("v{}", RuntimeDirs::MIGRATION_VERSION)
    } else {
        clean.to_owned()
    }
}

fn move_root_entries(
    root: &Path,
    source: &Path,
    destination: &Path,
    retained: &[PathBuf],
) -> Result<(), CoreError> {
    for entry in fs::read_dir(source)? {
        let entry = entry?;
        let from = entry.path();
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        if retained.iter().any(|path| from.starts_with(path)) {
            continue;
        }
        if root == source && preserved_during_migration(&name_str) {
            continue;
        }
        if retained.iter().any(|path| path.starts_with(&from)) && entry.file_type()?.is_dir() {
            let to = backup_subdirectory(&destination.join(&name))?;
            fs::create_dir_all(&to)?;
            move_root_entries(root, &from, &to, retained)?;
            continue;
        }
        let to = non_colliding_destination(&destination.join(&name))?;
        if let Some(parent) = to.parent() {
            fs::create_dir_all(parent)?;
        }
        move_path(&from, &to)?;
    }
    Ok(())
}

fn binds_user_dictionary(path: &Path) -> Result<bool, CoreError> {
    let config: serde_yaml::Value = match serde_yaml::from_reader(fs::File::open(path)?) {
        Ok(config) => config,
        Err(_) => return Ok(false),
    };
    Ok(config["patch"].as_mapping().is_some_and(|patch| {
        patch.iter().any(|(key, value)| {
            let field = key.as_str().and_then(|name| name.rsplit('/').next());
            matches!(field, Some("dictionary" | "user_dict"))
                || value.get("dictionary").is_some()
                || value.get("user_dict").is_some()
        })
    }))
}

fn preserve_dictionary_data(
    core: &Core,
    root: &Path,
    retained: &mut Vec<PathBuf>,
    adopted_flat: &mut Vec<String>,
) -> Result<(), CoreError> {
    let runtime = safe_path(root, "runtime").map_err(CoreError::Other)?;
    retained.push(runtime.join(".keytao-migration.lock"));
    retain_flat_dictionary_data(core, root, retained, adopted_flat)?;
    for entry in fs::read_dir(root)? {
        let entry = entry?;
        if entry
            .file_name()
            .to_string_lossy()
            .ends_with(".user.dict.yaml")
        {
            retained.push(entry.path());
        }
    }
    for (prefix, parent) in [("", runtime.clone()), ("builtin/", runtime.join("builtin"))] {
        if !fs::symlink_metadata(&parent)
            .is_ok_and(|meta| meta.is_dir() && !crate::package_fs::is_link(&meta))
        {
            continue;
        }
        for entry in fs::read_dir(parent)? {
            let entry = entry?;
            let key = format!("{prefix}{}", entry.file_name().to_string_lossy());
            let run = entry.path();
            if key == "builtin"
                || !entry.file_type()?.is_dir()
                || RuntimeDirs::isolated_user_data_dir(root, &key).as_ref() != Some(&run)
            {
                continue;
            }
            let manifest = crate::runtime_materialize::current_manifest(&run, &key).unwrap_or_default();
            // Subsequent retries and redeploys need the same ownership evidence.
            if !manifest.user_owned.is_empty() {
                retained.push(run.join(RuntimeDirs::MANIFEST_FILE));
                retained.push(run.join(".keytao-runtime.pending.json"));
            }
            for rel in isolated_deploy::collect_learned_runtime_entries(&run)? {
                retained.push(run.join(rel));
            }
            crate::runtime_materialize::walk_files(
                &run,
                "",
                crate::runtime_materialize::private_path,
                &mut |file, name| {
                    let keep = manifest.user_owned.contains_key(name)
                        || isolated_deploy::LUA_RUNTIME_STATE.contains(&name)
                        || (name.ends_with(".custom.yaml") && binds_user_dictionary(file)?)
                        || (name.ends_with(".dict.yaml")
                            && match manifest.fingerprint(name) {
                                Some(expected) => {
                                    crate::packages::sha256_reader(fs::File::open(file)?)?
                                        != *expected
                                }
                                None => true,
                            });
                    if keep {
                        retained.push(file.to_owned());
                    }
                    Ok(())
                },
            )?;
        }
    }
    Ok(())
}

fn retain_flat_dictionary_data(
    core: &Core,
    root: &Path,
    retained: &mut Vec<PathBuf>,
    adopted_flat: &mut Vec<String>,
) -> Result<(), CoreError> {
    let records = package_activation::read_all(core, root).unwrap_or_default();
    let active = RuntimeDirs::active_package_key(root)
        .or_else(|| {
            package_activation::read(core, root)
                .ok()
                .flatten()
                .map(|record| record.key)
        })
        .or_else(|| core.state().active_scheme)
        .or_else(|| (records.len() == 1).then(|| records.keys().next().unwrap().clone()));
    let mut owners = BTreeMap::<String, BTreeSet<&str>>::new();
    let mut stock_dictionaries = BTreeMap::<&str, Vec<(&str, &str)>>::new();
    let packages: BTreeSet<_> = records.keys().chain(&active).map(String::as_str).collect();
    for key in packages {
        if RuntimeDirs::isolated_user_data_dir(root, key).is_none() {
            continue;
        }
        let activation = records.get(key);
        let mut claim = |name: String| {
            owners.entry(name).or_default().insert(key);
        };
        let mut schemas = BTreeSet::new();
        schemas.insert(
            match key {
                "xmjd" | "xmjd-feiding" => "xmjd6",
                other => other.strip_prefix("builtin/").unwrap_or(other),
            }
            .to_owned(),
        );
        if let Some(active) = activation {
            schemas.extend(
                active
                    .owned
                    .iter()
                    .filter_map(|file| file.path.strip_suffix(".schema.yaml").map(str::to_owned)),
            );
        }
        let mut dictionaries = schemas.clone();
        for schema in &schemas {
            let custom_name = format!("{schema}.custom.yaml");
            let custom = safe_path(root, &custom_name)
                .ok()
                .and_then(|path| fs::read_to_string(path).ok())
                .unwrap_or_default();
            if let Ok(path) = safe_path(root, &format!("{schema}.schema.yaml"))
                && let Ok(bytes) = fs::read(path)
                && let Ok((_, dictionary, user)) =
                    crate::dictionary_editor::schema_dictionary(&bytes, &custom, |relative| {
                        Ok(fs::read(
                            safe_path(root, relative).map_err(CoreError::Other)?,
                        )?)
                    })
            {
                dictionaries.insert(dictionary);
                dictionaries.extend(user);
                if !custom.is_empty() {
                    claim(custom_name);
                }
            }
        }
        if Some(key) == active.as_deref() {
            for name in ["custom_phrase.txt", "user_dict.txt"] {
                claim(name.into());
            }
            if matches!(key, "xmjd" | "xmjd-feiding" | "keytao" | "builtin/keytao") {
                for name in isolated_deploy::LUA_RUNTIME_STATE {
                    claim((*name).into());
                }
            }
            let lua_dir = root.join("lua");
            if fs::symlink_metadata(&lua_dir)
                .is_ok_and(|m| m.is_dir() && !crate::package_fs::is_link(&m))
            {
                for rel in
                    isolated_deploy::collect_learned_lua_entries(&lua_dir).unwrap_or_default()
                {
                    let s = format!("lua/{}", rel.to_string_lossy().replace('\\', "/"));
                    if crate::packages::validate_relative(&s).is_ok() {
                        claim(s);
                    }
                }
            }
        }
        for schema in schemas {
            claim(format!("{}/{schema}", crate::dictionary_editor::DIRECTORY));
        }
        for schema in dictionaries {
            if crate::packages::validate_relative(&schema).is_err() {
                continue;
            }
            for name in [
                format!("{schema}.user.dict.yaml"),
                format!("{schema}_user.txt"),
                format!("{schema}.userdb"),
                format!("{schema}.userdb.txt"),
                format!("{schema}.userdb.kct"),
                format!("{schema}.leveldb"),
            ] {
                claim(name);
            }
        }
        for file in activation.into_iter().flat_map(|active| &active.owned) {
            if isolated_deploy::LUA_RUNTIME_STATE.contains(&file.path.as_str()) {
                claim(file.path.clone());
            } else if file.path.ends_with(".dict.yaml") {
                stock_dictionaries
                    .entry(&file.path)
                    .or_default()
                    .push((key, &file.sha256));
            }
        }
    }
    for (name, records) in stock_dictionaries {
        if let [(key, checksum)] = records.as_slice()
            && let Ok(source) = safe_path(root, name)
            && source.is_file()
            && crate::packages::sha256_reader(fs::File::open(source)?)? != *checksum
        {
            owners.entry(name.to_owned()).or_default().insert(key);
        }
    }
    for (name, keys) in owners {
        let source = root.join(&name);
        if !retained
            .iter()
            .any(|path| source.starts_with(path) || path.starts_with(&source))
            && keys.len() == 1
            && let Some(target) = RuntimeDirs::isolated_user_data_dir(root, keys.first().unwrap())
            && let Some(path) = adopt_flat_entry(root, &target, &name)?
        {
            retained.push(path);
            adopted_flat.push(name);
        }
    }
    Ok(())
}

fn adopt_flat_entry(root: &Path, target: &Path, name: &str) -> Result<Option<PathBuf>, CoreError> {
    let (Ok(source), Ok(destination)) = (safe_path(root, name), safe_path(target, name)) else {
        return Ok(None);
    };
    let metadata = match fs::symlink_metadata(&source) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    if destination.try_exists()? {
        return Ok(Some(destination));
    }
    let parent = destination.parent().unwrap();
    fs::create_dir_all(parent)?;
    if metadata.is_file() {
        let mut copy = tempfile::NamedTempFile::new_in(parent)?;
        std::io::copy(&mut fs::File::open(source)?, &mut copy)?;
        copy.as_file().sync_all()?;
        match crate::package_fs::persist_new_file(copy, &destination) {
            Ok(()) => {}
            Err(error) if error.kind() == ErrorKind::AlreadyExists => {}
            Err(error) => {
                return Err(crate::package_fs::context("迁移方案文件", &destination, error).into());
            }
        }
    } else if metadata.is_dir() {
        // Keep a live LevelDB directory together, including any open file handles.
        crate::package_fs::rename(&source, &destination)?;
    }
    Ok(Some(destination))
}

fn move_store_entries(store_root: &Path, destination: &Path) -> Result<(), CoreError> {
    let entries: Vec<_> = fs::read_dir(store_root)?.collect::<Result<_, _>>()?;
    if entries.is_empty() {
        return Ok(());
    }
    fs::create_dir_all(destination)?;
    for entry in entries {
        let to = non_colliding_destination(&destination.join(entry.file_name()))?;
        move_path(&entry.path(), &to)?;
    }
    Ok(())
}

fn backup_subdirectory(preferred: &Path) -> Result<PathBuf, CoreError> {
    if fs::symlink_metadata(preferred).is_ok_and(|meta| meta.is_dir() && !crate::package_fs::is_link(&meta)) {
        return Ok(preferred.to_owned());
    }
    non_colliding_destination(preferred)
}

fn non_colliding_destination(preferred: &Path) -> Result<PathBuf, CoreError> {
    let parent = preferred
        .parent()
        .ok_or_else(|| CoreError::Other("Invalid backup destination".into()))?;
    let name = preferred
        .file_name()
        .ok_or_else(|| CoreError::Other("Invalid backup filename".into()))?
        .to_string_lossy();
    let mut candidate = preferred.to_owned();
    let mut index = 1usize;
    loop {
        match fs::symlink_metadata(&candidate) {
            Ok(_) => {
                candidate = parent.join(format!("{name}.{index}"));
                index += 1;
            }
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(candidate),
            Err(error) => return Err(error.into()),
        }
    }
}

pub(crate) fn move_path(from: &Path, to: &Path) -> Result<(), CoreError> {
    match crate::package_fs::rename(from, to) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == ErrorKind::CrossesDevices => move_across_devices(from, to),
        Err(error) => Err(error.into()),
    }
}

fn move_across_devices(from: &Path, to: &Path) -> Result<(), CoreError> {
    let stage = tempfile::tempdir_in(to.parent().unwrap())?;
    let copy = stage.path().join("backup");
    copy_repair_backup(from, &copy)?;
    crate::package_fs::rename(&copy, to)?;
    if fs::symlink_metadata(from)?.is_dir() {
        crate::package_fs::remove_dir_all(from)?;
    } else {
        fs::remove_file(from)?;
    }
    Ok(())
}

pub(crate) fn copy_repair_backup(from: &Path, to: &Path) -> Result<(), CoreError> {
    let meta = fs::symlink_metadata(from)?;
    if crate::package_fs::is_link(&meta) || !(meta.is_file() || meta.is_dir()) {
        return Err(CoreError::Other(format!(
            "无法跨文件系统备份符号链接或特殊文件：{}",
            from.display()
        )));
    }
    if meta.is_dir() {
        fs::create_dir_all(to)?;
        for entry in fs::read_dir(from)? {
            let entry = entry?;
            copy_repair_backup(&entry.path(), &to.join(entry.file_name()))?;
        }
        keytao_core::sync_dir(to)?;
    } else {
        if let Some(parent) = to.parent() {
            fs::create_dir_all(parent)?;
        }
        let mut out = fs::File::create(to)?;
        std::io::copy(&mut fs::File::open(from)?, &mut out)?;
        out.sync_all()?;
    }
    Ok(())
}

fn initialize_fresh_isolated_marker(core: &Core, root: &Path) -> Result<(), CoreError> {
    for store in [root.join("scheme-packages"), PackageStore::new(core).root()] {
        let manifest_path = store.join("active-manifest.json");
        if let Ok(bytes) = fs::read(&manifest_path) {
            if let Ok(mut manifest) =
                serde_json::from_slice::<serde_json::Map<String, serde_json::Value>>(&bytes)
            {
                if manifest.get("runtime_migration_version").is_none() {
                    manifest.insert(
                        "runtime_migration_version".into(),
                        RuntimeDirs::MIGRATION_VERSION.into(),
                    );
                    let _ = crate::scheme_files::write_file_atomic(
                        &manifest_path,
                        &serde_json::to_vec(&manifest)?,
                    );
                }
            }
        }
    }
    let marker = MigrationMarker {
        version: RuntimeDirs::MIGRATION_VERSION,
        backup_dir: None,
        notified: true,
    };
    let marker_file = marker_path(root)?;
    if let Some(parent) = marker_file.parent() {
        fs::create_dir_all(parent)?;
    }
    crate::scheme_files::write_file_atomic(&marker_file, &serde_json::to_vec(&marker)?)?;
    Ok(())
}

fn preserved_during_migration(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        MIGRATIONS_DIR
            | "log"
            | "logs"
            | "sync"
            | "rime-data"
            | "resources"
            | "app-state"
            | "shared"
            | "trash"
            | "cache"
            | "installation.yaml"
            | "theme.yaml"
            | "themes"
            | "theme-backgrounds"
            | crate::grammar_models::MODELS_DIR
            | keytao_core::speech_models::SPEECH_MODELS_DIR
            | "keyboard.yaml"
            | "keyboard.yaml.bak"
            | ".keyboard.seed"
            | ".keyboard.last-good.json"
            | "keyboards"
            | "keyboard-layout.yaml"
            | "clipboard"
            | "libjd"
            | "runtime-log.json"
            | "android_ime.json"
            | "ios_ime.json"
            | "keytao-librime-upgrade.lock"
            | "keytao-librime.version"
            | "keytao-ime-engine.json"
            | ".rime-data.lock"
            | ".rime-data.staging"
            | ".rime-data.previous"
            | ".rime-data-staging"
            | ".rime-data-previous"
            | "auth-tokens.json"
            | crate::account::CLOUD_PREDICTION_AUTH
            | keytao_core::RELOAD_STAMP_FILE_NAME
            | keytao_core::english_mode::SETTINGS_FILE
            | keytao_core::english_mode::SETTINGS_LOCK_FILE
            | keytao_core::input_habits::HABITS_FILE
            | keytao_core::input_habits::HABITS_LOCK_FILE
            | crate::account::USER_DICTIONARY
            | "keytao.user.remove.txt"
            | crate::user_words::USER_WORDS_LOCK_FILE
            | crate::packages::REPAIR_RESTORE_STATE_FILE
            | crate::packages::REPAIR_RESTORE_STATE_LOCK
            | crate::packages::REPAIR_RESTORE_STATE_DAMAGED
            | ".keytao-migration.lock"
            | ".keytao-package-deploy.lock"
            | ".theme-store.lock"
            | ".keyboard-store.lock"
            | crate::rime_sync::INSTALLATION_LOCK
    ) || lower.starts_with("app-state.json")
        || lower.ends_with(".gram")
        || crate::grammar_models::CATALOG
            .iter()
            .any(|model| lower == model.manifest_file)
        || [
            crate::ime_settings::mobile_key_sounds_dir(Path::new("")),
            keytao_theme::font_resolution::user_fonts_dir(Path::new("theme.yaml")),
        ]
        .iter()
        .any(|dir| {
            dir.file_name()
                .and_then(|entry| entry.to_str())
                .is_some_and(|entry| entry.eq_ignore_ascii_case(&lower))
        })
}

pub(crate) fn control_entry(name: &str) -> bool {
    matches!(
        name,
        "runtime" | "scheme-packages" | BACKUP_DIR | MIGRATIONS_DIR | "keytao-runtime-settings.json"
    ) || preserved_during_migration(name)
        || (name.starts_with(".keytao-")
            && name != ".keytao-package-lua"
            && !name.starts_with(".keytao-rime-user-"))
}

fn lexical_sync_path(root: &Path) -> Result<PathBuf, CoreError> {
    let configured = crate::rime_sync::read_settings(root).map_err(CoreError::Other)?;
    let configured_path = if configured.sync_dir.is_empty() {
        root.join("sync")
    } else {
        root.join(configured.sync_dir)
    };
    Ok(std::path::absolute(configured_path)?
        .components()
        .fold(PathBuf::new(), |mut path, part| {
            if part == std::path::Component::ParentDir {
                path.pop();
            } else {
                path.push(part);
            }
            path
        }))
}

fn is_backup_timestamp(timestamp: &str) -> bool {
    timestamp.len() == 26
        && timestamp
            .bytes()
            .enumerate()
            .all(|(index, byte)| match index {
                8 => byte == b'T',
                15 => byte == b'.',
                25 => byte == b'Z',
                _ => byte.is_ascii_digit(),
            })
}

pub(crate) fn completed_backups(root: &Path) -> Result<Vec<PathBuf>, CoreError> {
    let complete = safe_path(root, BACKUP_COMPLETE).map_err(CoreError::Other)?;
    let mut backups = Vec::new();
    if complete.is_file() {
        let parent = safe_path(root, BACKUP_DIR).map_err(CoreError::Other)?;
        collect_backup_dirs(&parent, is_backup_timestamp, &mut backups)?;
    }
    collect_migration_backups(root, &mut backups)?;
    backups.sort();
    Ok(backups)
}

fn collect_migration_backups(root: &Path, backups: &mut Vec<PathBuf>) -> Result<(), CoreError> {
    let Ok(parent) = safe_path(root, MIGRATIONS_DIR) else { return Ok(()) };
    if !parent.is_dir() { return Ok(()) }
    let Ok(marker_path) = marker_path(root) else { return Ok(()) };
    let marker = match fs::symlink_metadata(&marker_path) {
        Err(error) if error.kind() == ErrorKind::NotFound => None,
        Ok(meta) if meta.is_file() && !crate::package_fs::is_link(&meta) => {
            let Ok(bytes) = fs::read(marker_path) else { return Ok(()) };
            let Ok(marker) = serde_json::from_slice::<MigrationMarker>(&bytes) else { return Ok(()) };
            if marker.version != RuntimeDirs::MIGRATION_VERSION { return Ok(()) }
            Some(marker)
        }
        _ => return Ok(()),
    };
    collect_backup_dirs(&parent, |name| {
        is_package_backup(name) || marker.as_ref().is_some_and(|marker| {
            !name.eq_ignore_ascii_case("uninstalled")
                && (semver::Version::parse(name.strip_prefix('v').unwrap_or(name)).is_ok()
                    || marker.backup_dir.as_deref().is_some_and(|path| Path::new(path) == parent.join(name)))
        })
    }, backups)
}

pub(crate) fn parse_repair_backup_name(name: &str) -> Option<(&str, u128, u32)> {
    let (key, suffix) = name.strip_prefix("repair-")?.rsplit_once('-')?;
    let (key, ts, att) = match suffix
        .len()
        .lt(&3)
        .then(|| suffix.parse::<u8>().ok())
        .flatten()
    {
        Some(a) => {
            let (k, t) = key.rsplit_once('-')?;
            (k, t, u32::from(a))
        }
        None => (key, suffix, 0),
    };
    (!key.is_empty() && ts.len() == 13 && ts.bytes().all(|c| c.is_ascii_digit()))
        .then(|| Some((key, ts.parse().ok()?, att)))?
}

fn is_package_backup(name: &str) -> bool {
    if parse_repair_backup_name(name).is_some() {
        return true;
    }
    let Some(tail) = name.strip_prefix("removed-") else {
        return false;
    };
    let Some((key, suffix)) = tail.rsplit_once('-') else { return false };
    // unique_migration_dir appends a sequence number on a timestamp collision.
    let (key, timestamp) = if suffix.len() < 3 && suffix.parse::<u8>().is_ok() {
        let Some(pair) = key.rsplit_once('-') else { return false };
        pair
    } else {
        (key, suffix)
    };
    !key.is_empty() && timestamp.len() == 13 && timestamp.bytes().all(|c| c.is_ascii_digit())
}

fn collect_backup_dirs(
    parent: &Path,
    accepts: impl Fn(&str) -> bool,
    backups: &mut Vec<PathBuf>,
) -> Result<(), CoreError> {
    let entries = match fs::read_dir(parent) {
        Ok(entries) => entries,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error.into()),
    };
    for entry in entries {
        let entry = entry?;
        if entry.file_name().to_str().is_some_and(|name| {
            crate::packages::validate_relative(name).is_ok() && accepts(name)
        }) && fs::symlink_metadata(entry.path()).is_ok_and(|meta| meta.is_dir() && !crate::package_fs::is_link(&meta))
        {
            backups.push(entry.path());
        }
    }
    Ok(())
}

fn checked_root(root: &Path) -> Result<PathBuf, CoreError> {
    if !fs::symlink_metadata(root)?.is_dir() {
        return Err(CoreError::Other("迁移目录必须是普通目录".into()));
    }
    Ok(std::path::absolute(root)?)
}

fn marker_path(root: &Path) -> Result<PathBuf, CoreError> {
    safe_path(root, RuntimeDirs::MIGRATION_MARKER).map_err(CoreError::Other)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{AppEnv, AppState, CoreEvent, EventSink, Platform, state::InstalledPackage};
    use std::sync::{Arc, Mutex};

    struct Sink;
    impl EventSink for Sink {
        fn emit(&self, _: CoreEvent) {}
    }

    fn fixture(data_dir: &Path, version: &str) -> Core {
        Core {
            self_ref: Default::default(),
            env: AppEnv {
                data_dir: data_dir.to_owned(),
                cache_dir: data_dir.join("cache"),
                resource_dir: data_dir.join("resources"),
                app_version: version.into(),
                platform: Platform::MacOs,
            },
            runtime: crate::AppRuntime::Flutter,
            sink: Arc::new(Sink),
            state: Mutex::new(AppState::default()),
            prediction_auth_root: Mutex::default(),
            download_cancel: tokio::sync::watch::channel(0).0,
            speech_download_cancel: tokio::sync::watch::channel(0).0,
            speech_download_progress: Mutex::new(None),
            speech_model_lock: tokio::sync::Mutex::new(()),
            app_update_package: tokio::sync::Mutex::new(None),
            pending_package: Mutex::new(()),
            user_words: Mutex::new(crate::user_words::UserWordsState::default()),
            package_word_support: Mutex::default(),
            input_memory: crate::input_memory::InputMemoryRuntime::default(),
        }
    }

    fn put(root: &Path, relative: &str, bytes: &[u8]) {
        let path = root.join(relative);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, bytes).unwrap();
    }

    #[test]
    fn backs_up_legacy_schemes_to_migrations_version_and_clears_packages() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let temp = tempfile::tempdir().unwrap();
        let data_dir = temp.path().join("app-data");
        let root = temp.path().join("rime");
        fs::create_dir_all(&data_dir).unwrap();
        fs::create_dir_all(&root).unwrap();

        let core = fixture(&data_dir, "1.2.15-alpha.7");
        core.lock_state().installed_packages.insert(
            "xmjd".into(),
            InstalledPackage {
                version: Some("v1".into()),
            },
        );
        core.lock_state().active_scheme = Some("xmjd".into());

        put(&data_dir, "scheme-packages/cloud/xmjd/files/xmjd6.schema.yaml", b"schema: {}");
        put(&root, "default.custom.yaml", b"patch: {}");
        put(&root, "xmjd6.schema.yaml", b"schema: {}");
        put(&root, "user.yaml", b"var: {previously_selected_schema: xmjd6}");
        put(&root, "rime.lua", b"-- user lua");
        put(&root, "build/xmjd6.table.bin", b"compiled");
        put(&root, "theme.yaml", b"ui: {}");
        let assets = [
            "models/wanxiang-lts-zh-hans.gram",
            "theme-backgrounds/ink-mist.png",
            "zh-hant-t-essay-bgw.gram",
            "my-custom-language.gram",
            ".keytao-grammar-zh-hant-t-essay-bgw.json",
        ];
        for asset in assets {
            put(&root, asset, b"original");
        }
        let installation =
            b"# Keep settings\ninstallation_id: legacy-device\nsync_dir: /rime-sync\n";
        put(&root, "installation.yaml", installation);
        put(&root, "sync/installation/xmjd6.userdb.txt", b"synced");
        put(&root, crate::account::USER_DICTIONARY, b"words");

        assert!(RuntimeDirs::needs_migration(&root));
        start_app(&core, &root).unwrap();
        assert!(!RuntimeDirs::needs_migration(&root));
        assert!(RuntimeDirs::migration_complete(&root));
        assert_eq!(RuntimeDirs::active_package_key(&root), None);
        assert!(core.state().installed_packages.is_empty());
        assert_eq!(core.state().active_scheme, None);

        // Global files remain untouched in root.
        assert_eq!(fs::read(root.join("theme.yaml")).unwrap(), b"ui: {}");
        for asset in assets {
            assert_eq!(fs::read(root.join(asset)).unwrap(), b"original");
        }
        assert_eq!(
            fs::read(root.join("installation.yaml")).unwrap(),
            installation
        );
        assert_eq!(
            fs::read(root.join("sync/installation/xmjd6.userdb.txt")).unwrap(),
            b"synced"
        );
        assert_eq!(
            fs::read(root.join(crate::account::USER_DICTIONARY)).unwrap(),
            b"words"
        );

        // Scheme files and store packages moved to migrations/<version>/.
        assert!(!root.join("xmjd6.schema.yaml").exists());
        assert!(!root.join("default.custom.yaml").exists());
        assert!(!root.join("build").exists());
        let backup = root.join("migrations").join("1.2.15-alpha.7");
        assert!(backup.join("xmjd6.schema.yaml").is_file());
        assert!(backup.join("default.custom.yaml").is_file());
        assert!(backup.join("rime.lua").is_file());
        assert!(!backup.join("build").exists());
        assert!(backup.join("scheme-packages/cloud/xmjd/files/xmjd6.schema.yaml").is_file());

        // Notice is returned until dismissed, and never prompts again after dismissal.
        let notice = pending_backup_notice(&root).unwrap();
        assert_eq!(notice.as_deref(), Some(backup.to_string_lossy().as_ref()));
        dismiss_backup_notice(&root).unwrap();
        assert_eq!(pending_backup_notice(&root).unwrap(), None);
    }

    #[test]
    fn fresh_directory_does_not_create_migration_backup_or_notice() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let temp = tempfile::tempdir().unwrap();
        let core = fixture(&temp.path().join("data"), "1.2.15");
        let root = temp.path().join("rime");

        assert!(!RuntimeDirs::needs_migration(&root));
        start_app(&core, &root).unwrap();
        assert!(!root.join("migrations").exists());
        assert_eq!(pending_backup_notice(&root).unwrap(), None);
        let path = root.join("installation.yaml");
        let bytes = fs::read(&path).unwrap();
        let yaml: serde_yaml::Value = serde_yaml::from_slice(&bytes).unwrap();
        assert_eq!(yaml["distribution_name"].as_str(), Some("KeyTao"));
        assert_eq!(yaml["distribution_code_name"].as_str(), Some("keytao"));
        assert_eq!(yaml["distribution_version"].as_str(), Some("1.2.15"));
        assert!(yaml["install_time"].as_str().is_some());
        assert_eq!(
            yaml["rime_version"].as_str(),
            keytao_core::librime_runtime_version().as_deref()
        );
        let settings = crate::rime_sync::read_settings(&root).unwrap();
        let id = settings.installation_id.as_bytes();
        assert_eq!(id.len(), 36);
        assert_eq!(id[14], b'4');
        assert!(b"89ab".contains(&id[19]));
        assert_eq!(Path::new(&settings.effective_sync_dir), root.join("sync"));
        start_app(&core, &root).unwrap();
        assert_eq!(fs::read(path).unwrap(), bytes);
    }

    #[cfg(unix)]
    #[test]
    fn installation_metadata_leaves_symlinked_root_untouched() {
        let temp = tempfile::tempdir().unwrap();
        let core = fixture(&temp.path().join("data"), "1.2.15");
        let target = temp.path().join("target");
        let root = temp.path().join("rime");
        fs::create_dir(&target).unwrap();
        std::os::unix::fs::symlink(&target, &root).unwrap();

        assert!(crate::rime_sync::ensure_installation(&core, &root).is_err());
        assert!(!target.join("installation.yaml").exists());
    }

    #[test]
    fn older_migration_marker_triggers_backup_to_current_version_directory() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let temp = tempfile::tempdir().unwrap();
        let core = fixture(&temp.path().join("data"), "2.0.0");
        let root = temp.path().join("rime");
        put(&root, "runtime/.keytao-migration.json", br#"{"version":0}"#);
        put(&root, "runtime/keytao/keytao.custom.yaml", b"patch: {}");
        put(&root, "scheme-packages/local/demo/files/demo.schema.yaml", b"schema: {}");

        assert!(RuntimeDirs::needs_migration(&root));
        start_app(&core, &root).unwrap();
        assert!(!RuntimeDirs::needs_migration(&root));
        assert!(RuntimeDirs::migration_complete(&root));

        let backup = root.join("migrations/2.0.0");
        assert!(backup.join("runtime/keytao/keytao.custom.yaml").is_file());
        assert!(backup.join("scheme-packages/local/demo/files/demo.schema.yaml").is_file());
        assert!(pending_backup_notice(&root).unwrap().is_some());
    }

    #[test]
    fn legacy_migration_keeps_dictionary_edits_and_learning_in_their_package() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let temp = tempfile::tempdir().unwrap();
        let core = fixture(&temp.path().join("data"), "2.0.0");
        let root = temp.path().join("rime");
        put(&root, RuntimeDirs::MIGRATION_MARKER, br#"{"version":0}"#);
        let schema = b"schema: {schema_id: xmjd6, name: Example}\ntranslator: {dictionary: base}\n";
        let user_words = b"name: xmjd6.user\n...\npersonal\tcc\n";
        let manual = b"name: dicts/base\n...\nmanual\tbb\n";
        let package_base = b"name: dicts/base\n...\nstock\tbb\n";
        let marker = serde_json::json!({
            "root": root.canonicalize().unwrap(), "scheme_key": "xmjd",
            "manifest": { "xmjd6.schema.yaml": crate::packages::sha256_reader(schema.as_slice()).unwrap(),
                "dicts/base.dict.yaml": crate::packages::sha256_reader(package_base.as_slice()).unwrap() }
        });
        put(
            &root,
            keytao_core::ACTIVE_SCHEME_MANIFEST,
            &serde_json::to_vec(&marker).unwrap(),
        );
        put(&root, "xmjd6.user.dict.yaml", user_words);
        put(&root, "dicts/base.dict.yaml", manual);
        put(&root, "custom_phrase.txt", b"flat phrases");
        put(&root, "JD6_userdata/JD6_overrides.tsv", b"flat reorder");
        put(&root, "white_replace/whitkey_pinned.txt", b"flat pin");
        put(&root, "xmjd6.schema.yaml", schema);
        put(
            &root,
            "xmjd6.custom.yaml",
            b"patch: {translator/user_dict: older}",
        );
        put(&root, "older.userdb/CURRENT", b"learned in the flat layout");
        put(&root, "runtime/xmjd/custom_phrase.txt", b"newer phrases");
        let edits = [
            (
                "runtime/xmjd/.keytao-dictionary/xmjd6/override.dict.yaml",
                "name: override\nsort: original\n...\nsecond\taa\t10\nfirst\taa\t9\n",
            ),
            (
                "runtime/xmjd/.keytao-dictionary/xmjd6/remove.txt",
                "hidden\taa\n",
            ),
            ("runtime/xmjd/keytao.user.remove.txt", "hidden\tzz\n"),
            (
                "runtime/xmjd/dicts/custom.dict.yaml",
                "name: dicts/custom\n...\nextra\tdd\n",
            ),
            ("runtime/xmjd/xmjd6.userdb/CURRENT", "isolated learning"),
            (
                "runtime/builtin/keytao/.keytao-dictionary/keytao/remove.txt",
                "other package",
            ),
        ];
        for (name, bytes) in edits {
            put(&root, name, bytes.as_bytes());
        }
        start_app(&core, &root).unwrap();
        for (name, bytes) in edits {
            assert_eq!(
                fs::read(root.join(name)).unwrap(),
                bytes.as_bytes(),
                "{name}"
            );
        }
        assert_eq!(
            fs::read(root.join("xmjd6.user.dict.yaml")).unwrap(),
            user_words
        );
        assert_eq!(
            fs::read(root.join("runtime/xmjd/xmjd6.user.dict.yaml")).unwrap(),
            user_words
        );
        assert_eq!(
            fs::read(root.join("runtime/xmjd/dicts/base.dict.yaml")).unwrap(),
            manual
        );
        assert_eq!(
            fs::read(root.join("runtime/xmjd/JD6_userdata/JD6_overrides.tsv")).unwrap(),
            b"flat reorder"
        );
        assert_eq!(
            fs::read(root.join("runtime/xmjd/white_replace/whitkey_pinned.txt")).unwrap(),
            b"flat pin"
        );
        assert_eq!(
            fs::read(root.join("runtime/xmjd/older.userdb/CURRENT")).unwrap(),
            b"learned in the flat layout"
        );
        assert_eq!(
            fs::read(root.join("runtime/xmjd/custom_phrase.txt")).unwrap(),
            b"newer phrases"
        );
        assert_eq!(
            fs::read(root.join("migrations/2.0.0/custom_phrase.txt")).unwrap(),
            b"flat phrases"
        );
        assert!(!root.join("runtime/builtin/keytao/older.userdb").exists());
        assert!(!migrate_if_needed(&core, &root, temp.path()).unwrap());

        let archive = crate::packages::archive_from_files(&[
            ("xmjd6.schema.yaml".into(), schema.to_vec()),
            ("base.dict.yaml".into(), b"name: base\nsort: original\nimport_tables: [dicts/base, dicts/custom, xmjd6.user]\n...\nhidden\taa\n".to_vec()),
            ("dicts/base.dict.yaml".into(), package_base.to_vec()),
            ("xmjd6.user.dict.yaml".into(), b"name: xmjd6.user\n...\n".to_vec()),
        ]).unwrap();
        crate::packages::store_cloud_archive(
            &core,
            "xmjd",
            Some("v2"),
            "official",
            None,
            &archive,
            &root,
        )
        .unwrap();
        let bundled = temp.path().join("shared");
        fs::create_dir(&bundled).unwrap();
        crate::runtime_materialize::materialize_installed_package(&core, &root, &bundled, "xmjd")
            .unwrap();
        let run = root.join("runtime/xmjd");
        let (_, _, user_dictionary) = crate::dictionary_editor::schema_dictionary(
            &fs::read(run.join("xmjd6.schema.yaml")).unwrap(),
            &fs::read_to_string(run.join("xmjd6.custom.yaml")).unwrap(),
            |name| Ok(fs::read(run.join(name))?),
        )
        .unwrap();
        assert_eq!(user_dictionary.as_deref(), Some("older"));
        for (code, expected) in [
            ("aa", vec!["second", "first"]),
            ("bb", vec!["manual"]),
            ("cc", vec!["personal"]),
            ("dd", vec!["extra"]),
        ] {
            let page = crate::dictionary_editor::browse(&root, "xmjd", "xmjd6", code, true, 0, 10)
                .unwrap();
            assert_eq!(
                page.rows
                    .iter()
                    .map(|row| row.word.as_str())
                    .collect::<Vec<_>>(),
                expected
            );
        }
    }

    #[test]
    fn migration_retries_after_archiving_the_last_flat_file() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let temp = tempfile::tempdir().unwrap();
        let data = temp.path().join("data");
        let core = fixture(&data, "2.0.0");
        let root = temp.path().join("rime");
        core.lock_state().active_scheme = Some("xmjd".into());
        put(&root, "default.yaml", b"original");
        put(&root, "xmjd6.schema.yaml", b"translator: {dictionary: base}");
        put(&root, "xmjd6.custom.yaml", b"patch: {translator/user_dict: mine}");
        put(&root, "mine.userdb/CURRENT", b"userdb");
        put(&root, "runtime/xmjd/custom/learned.txt", b"owned data");
        put(&root, "runtime/xmjd/.keytao-runtime.json", br#"{"package":"xmjd","owned":{},"generated":{},"user_owned":{"custom/learned.txt":"prior hash"}}"#);
        let blocked = data.join("app-state.json");
        fs::create_dir_all(&blocked).unwrap();
        assert!(start_app(&core, &root).is_err());
        assert!(RuntimeDirs::needs_migration(&root));
        assert!(!root.join("default.yaml").exists());
        fs::remove_dir(blocked).unwrap();
        start_app(&core, &root).unwrap();
        assert!(core.state().active_scheme.is_none());
        assert!(RuntimeDirs::migration_complete(&root));
        let backup = PathBuf::from(pending_backup_notice(&root).unwrap().unwrap());
        assert_eq!(fs::read(backup.join("default.yaml")).unwrap(), b"original");
        assert_eq!(fs::read(root.join("runtime/xmjd/xmjd6.custom.yaml")).unwrap(), b"patch: {translator/user_dict: mine}");
        assert_eq!(fs::read(root.join("runtime/xmjd/mine.userdb/CURRENT")).unwrap(), b"userdb");
        assert_eq!(fs::read(root.join("runtime/xmjd/custom/learned.txt")).unwrap(), b"owned data");
    }

    #[test]
    fn flat_files_with_multiple_package_owners_are_only_archived() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let temp = tempfile::tempdir().unwrap();
        let core = fixture(&temp.path().join("data"), "2.0.0");
        let root = temp.path().join("rime");
        put(&root, "default.yaml", b"old config");
        put(&root, "shared.dict.yaml", b"belongs to the other package");
        put(&root, "private.dict.yaml", b"edited single owner");
        let record = |key: &str, files: &[&str]| package_activation::Activation {
            key: key.into(),
            scheme_key: key.into(),
            root: root.canonicalize().unwrap().to_string_lossy().into_owned(),
            owned: files
                .iter()
                .map(|name| package_activation::OwnedFile {
                    path: (*name).into(),
                    sha256: "old hash".into(),
                    move_file: false,
                })
                .collect(),
            ..Default::default()
        };
        package_activation::write(&core, &record("txjx", &["shared.dict.yaml", "private.dict.yaml"])).unwrap();
        package_activation::write(&core, &record("xmjd", &["shared.dict.yaml"])).unwrap();
        start_app(&core, &root).unwrap();
        assert_eq!(
            fs::read(root.join("runtime/txjx/private.dict.yaml")).unwrap(),
            b"edited single owner"
        );
        for key in ["xmjd", "txjx"] {
            assert!(
                !root
                    .join("runtime")
                    .join(key)
                    .join("shared.dict.yaml")
                    .exists()
            );
        }
        assert_eq!(
            fs::read(root.join("migrations/2.0.0/shared.dict.yaml")).unwrap(),
            b"belongs to the other package"
        );
    }

    #[cfg(unix)]
    #[test]
    fn cross_device_move_keeps_source_when_a_link_cannot_be_copied() {
        let temp = tempfile::tempdir().unwrap();
        let source = temp.path().join("old");
        let destination = temp.path().join("backup");
        put(&source, "original.txt", b"source");
        std::os::unix::fs::symlink("original.txt", source.join("link")).unwrap();
        assert!(move_across_devices(&source, &destination).is_err());
        assert_eq!(fs::read(source.join("original.txt")).unwrap(), b"source");
        assert!(source.join("link").is_symlink());
        assert!(!destination.exists());
        fs::remove_file(source.join("link")).unwrap();
        move_across_devices(&source, &destination).unwrap();
        assert!(!source.exists());
        assert_eq!(
            fs::read(destination.join("original.txt")).unwrap(),
            b"source"
        );
    }

    #[cfg(unix)]
    #[test]
    fn previous_backup_links_are_not_overwritten_or_followed() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let temp = tempfile::tempdir().unwrap();
        let core = fixture(&temp.path().join("data"), "2.0.0");
        let root = temp.path().join("rime");
        let backup = root.join("migrations/2.0.0");
        let external = temp.path().join("outside");
        fs::create_dir_all(&external).unwrap();
        fs::create_dir_all(&backup).unwrap();
        std::os::unix::fs::symlink(&external, backup.join("runtime")).unwrap();
        std::os::unix::fs::symlink(external.join("missing"), backup.join("default.yaml")).unwrap();
        put(&root, "default.yaml", b"original");
        put(&root, "runtime/xmjd/example.schema.yaml", b"old schema");
        put(&root, "runtime/xmjd/example.userdb/CURRENT", b"userdb");
        start_app(&core, &root).unwrap();
        assert!(backup.join("runtime").is_symlink() && backup.join("default.yaml").is_symlink());
        assert!(fs::read_dir(&external).unwrap().next().is_none());
        assert_eq!(fs::read(backup.join("runtime.1/xmjd/example.schema.yaml")).unwrap(), b"old schema");
        assert_eq!(fs::read(backup.join("default.yaml.1")).unwrap(), b"original");
    }

    #[test]
    fn migration_preserves_ime_settings_lock_in_root() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        assert!(preserved_during_migration(
            keytao_core::english_mode::SETTINGS_LOCK_FILE
        ));
        let temp = tempfile::tempdir().unwrap();
        let core = fixture(&temp.path().join("data"), "2.0.0");
        let root = temp.path().join("rime");
        put(&root, "default.yaml", b"original");
        let lock_path = root.join(keytao_core::english_mode::SETTINGS_LOCK_FILE);
        put(&root, keytao_core::english_mode::SETTINGS_LOCK_FILE, b"");
        start_app(&core, &root).unwrap();
        assert!(
            lock_path.is_file(),
            "IME settings lock file must stay in control root after migration"
        );
        assert!(
            !root
                .join(MIGRATIONS_DIR)
                .join(keytao_core::english_mode::SETTINGS_LOCK_FILE)
                .exists()
        );
    }

    #[test]
    fn migration_preserves_user_words_lock_in_root() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        assert!(preserved_during_migration(
            crate::user_words::USER_WORDS_LOCK_FILE
        ));
        let temp = tempfile::tempdir().unwrap();
        let core = fixture(&temp.path().join("data"), "2.0.0");
        let root = temp.path().join("rime");
        put(&root, "default.yaml", b"original");
        put(&root, crate::account::USER_DICTIONARY, b"---\nname: keytao.user\n...\n");
        let lock_path = root.join(crate::user_words::USER_WORDS_LOCK_FILE);
        let held = crate::package_fs::file_lease(&lock_path, false).unwrap();
        #[cfg(unix)]
        let before_id = {
            use std::os::unix::fs::MetadataExt;
            let meta = held.metadata().unwrap();
            (meta.dev(), meta.ino())
        };
        start_app(&core, &root).unwrap();
        assert!(
            lock_path.is_file(),
            ".keytao-user-words.lock must remain in root during migration"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            let after = fs::symlink_metadata(&lock_path).unwrap();
            assert_eq!((after.dev(), after.ino()), before_id);
        }
        assert!(
            !root
                .join("migrations/2.0.0")
                .join(crate::user_words::USER_WORDS_LOCK_FILE)
                .exists()
        );
        drop(held);
    }

    #[test]
    fn migration_preserves_sounds_fonts_auth_themes_keyboards_and_mobile_files() {
        let _serial = crate::wanxiang::TEST_SERIAL
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let temp = tempfile::tempdir().unwrap();
        let core = fixture(&temp.path().join("data"), "4.0.0");
        let root = temp.path().join("rime");
        fs::create_dir_all(&root).unwrap();

        // Legacy flat scheme files trigger migration.
        put(&root, "default.yaml", b"schema_list: [{schema: xmjd6}]\n");
        put(&root, "xmjd6.schema.yaml", b"schema: {schema_id: xmjd6}\n");

        crate::ime_settings::ensure_builtin_key_sounds_materialized(&root, "system").unwrap();
        let sounds_dir = crate::ime_settings::mobile_key_sounds_dir(&root);
        fs::write(sounds_dir.join("custom-click.wav"), b"RIFFcustom-sound").unwrap();
        fs::write(
            sounds_dir.join("library.json"),
            br#"{"items":[{"filename":"custom-click.wav","name":"Click"}]}"#,
        )
        .unwrap();

        let fonts_dir = keytao_theme::font_resolution::user_fonts_dir(&root.join("theme.yaml"));
        fs::create_dir_all(&fonts_dir).unwrap();
        fs::write(fonts_dir.join("0123456789abcdef.ttf"), b"font-bytes").unwrap();

        crate::account::sync_prediction_auth(&root, Some("test-token"));

        for (relative, bytes) in [
            ("theme.yaml", b"ui: {}\n".as_slice()),
            ("themes/my.custom.yaml", b"id: my.custom\n"),
            ("theme-backgrounds/dune-light.png", b"png-bytes"),
            ("keyboard.yaml", b"layers: {}\n"),
            ("keyboards/my.custom.yaml", b"id: my.custom\n"),
            (".keyboard.seed", b"0123456789abcdef"),
            ("keyboard.yaml.bak", b"old-keyboard\n"),
            ("clipboard/history.json", b"[]"),
            ("clipboard/item-1.png", b"clip-img"),
            (".rime-data-staging/default.yaml", b"staged"),
            (".rime-data-previous/default.yaml", b"previous"),
        ] {
            put(&root, relative, bytes);
        }

        let mut expected = BTreeMap::new();
        for entry in fs::read_dir(&sounds_dir).unwrap() {
            let entry = entry.unwrap();
            let relative = format!("key-sounds/{}", entry.file_name().to_string_lossy());
            expected.insert(relative, fs::read(entry.path()).unwrap());
        }
        for relative in [
            "fonts/0123456789abcdef.ttf",
            "cloud-prediction-auth.json",
            "theme.yaml",
            "themes/my.custom.yaml",
            "theme-backgrounds/dune-light.png",
            "keyboard.yaml",
            "keyboards/my.custom.yaml",
            ".keyboard.seed",
            "keyboard.yaml.bak",
            "clipboard/history.json",
            "clipboard/item-1.png",
            ".rime-data-staging/default.yaml",
            ".rime-data-previous/default.yaml",
        ] {
            expected.insert(relative.into(), fs::read(root.join(relative)).unwrap());
        }

        assert!(RuntimeDirs::needs_migration(&root));
        start_app(&core, &root).unwrap();
        assert!(!RuntimeDirs::needs_migration(&root));
        assert!(RuntimeDirs::migration_complete(&root));

        let backup = root.join("migrations/4.0.0");
        assert!(backup.join("default.yaml").is_file());
        assert!(backup.join("xmjd6.schema.yaml").is_file());

        for (relative, bytes) in expected {
            assert_eq!(
                fs::read(root.join(&relative)).unwrap_or_else(|error| {
                    panic!("{relative} was not preserved in root: {error}")
                }),
                bytes,
                "{relative} bytes changed during migration"
            );
            assert!(
                !backup.join(&relative).exists(),
                "{relative} must not be moved into migrations backup"
            );
        }
    }
}
