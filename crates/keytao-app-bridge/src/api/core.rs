use crate::{api::types::*, frb_generated::StreamSink, host::InstallHost, runtime};
use flutter_rust_bridge::DartFnFuture;
use keytao_app_core::ime_host::ImeHost;
#[cfg(target_os = "windows")]
use keytao_app_core::CoreEvent;

#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
}

/// Creates the process-wide Core, or returns its existing info when the resolved
/// directories, platform and user root match. Restart the process to change them.
pub fn init_core(config: BridgeConfig) -> Result<BridgeInfo, String> {
    let info = runtime::initialize(config)?;
    if let Ok(state) = runtime::state() {
        keytao_app_core::user_fonts::cleanup_trashed_fonts_for_host(&state.host);
        #[cfg(target_os = "android")]
        {
            let cache_path = state
                .core
                .env()
                .cache_dir
                .join("keytao-system-fonts-v2.json");
            keytao_theme::font_resolution::configure_system_font_cache(cache_path, None, false);
            let _ = std::thread::Builder::new()
                .name("keytao-font-cache".into())
                .spawn(|| {
                    let _ = keytao_theme::font_resolution::warm_system_font_cache();
                });
        }
    }
    Ok(info)
}

/// One active subscriber; registering again replaces/closes the previous stream.
/// Wait for Ready before triggering an action whose events must be observed.
pub fn core_events(sink: StreamSink<BridgeEvent>) -> Result<(), String> {
    runtime::state()?.events.register(sink)
}

pub fn check_local_schema() -> Result<LocalSchemaDto, String> {
    let state = runtime::state()?;
    let root = state.host.user_root()?;
    let local =
        keytao_app_core::scheme::check_local_schema(&state.core, Some(root.clone()))
            .map_err(|error| error.to_string())?;
    let app_state = state.core.state();
    let pending = keytao_core::RuntimeDirs::needs_migration(&root);
    let active_package = if pending {
        None
    } else {
        keytao_core::RuntimeDirs::active_package_key(&root)
    };
    let installed_scheme = if pending { app_state.active_scheme } else { active_package };
    let installed_scheme_version = installed_scheme
        .as_ref()
        .and_then(|scheme| app_state.installed_packages.get(scheme))
        .and_then(|package| package.version.clone());
    Ok(LocalSchemaDto {
        installed: local.installed,
        deployed: local.deployed,
        build_available: local.build_available,
        version: local.version,
        schemas: local.schemas,
        installed_scheme,
        installed_scheme_version,
        deploy_warning: local.deploy_warning,
    })
}

pub fn active_schema_logo_path() -> Result<Option<String>, String> {
    let state = runtime::state()?;
    Ok(
        keytao_app_core::deploy::active_schema_logo_path(&state.host.user_root()?)
            .map(|path| path.to_string_lossy().into_owned()),
    )
}

pub async fn remote_scheme_logo(
    scheme_key: String,
    repo_url: String,
    branch: Option<String>,
) -> Result<Option<String>, String> {
    let state = runtime::state()?;
    keytao_app_core::packages::package_logos::remote_scheme_logo(
        &state.core,
        &scheme_key,
        &repo_url,
        branch.as_deref(),
    )
    .await
    .map_err(|error| error.to_string())
}

pub fn onboarding() -> Result<OnboardingDto, String> {
    Ok(OnboardingDto {
        completed: runtime::state()?.core.onboarding().completed,
    })
}

pub fn complete_onboarding() -> Result<(), String> {
    runtime::state()?
        .core
        .complete_onboarding()
        .map_err(|error| error.to_string())
}

pub fn package_schemas(
    scheme_key: String,
    include_model_translators: Option<bool>,
) -> Result<Vec<PackageSchemaDto>, String> {
    let state = runtime::state()?;
    let root = state.host.user_root()?;
    let mut schemas: Vec<PackageSchemaDto> = runtime::dto(
        keytao_app_core::dictionary_editor::package_schemas(&state.core, &root, &scheme_key)
            .map_err(|error| error.to_string())?,
    )?;
    if include_model_translators == Some(true) {
        let imported = keytao_app_core::grammar_models::imported_model_defaults(&state.core, &scheme_key)
            .map_err(|error| error.to_string())?;
        for schema in schemas.iter_mut().filter(|schema| schema.selected) {
            if let Some(defaults) = &imported {
                schema.bundled_model_files = Some(defaults.files.clone().into_iter().collect());
                schema.default_grammar_language = defaults.schema_languages.get(&schema.id).cloned();
            }
            schema.translators = keytao_app_core::package_schemas::compiled_model_translators(
                &root, &scheme_key, &schema.id,
            );
        }
    }
    Ok(schemas)
}

pub async fn set_package_schemas(scheme_key: String, ids: Vec<String>) -> Result<bool, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let root = state.host.user_root()?;
    keytao_app_core::package_schemas::set_package_schemas(&state.core, &scheme_key, &ids)
        .map_err(|error| error.to_string())?;
    let is_addon = keytao_app_core::package_schemas::is_addon_package_key(&scheme_key);
    Ok(is_addon || keytao_core::RuntimeDirs::active_package_key(&root).as_deref() == Some(&scheme_key))
}

pub fn list_installed_packages() -> Result<Vec<InstalledPackageDto>, String> {
    let state = runtime::state()?;
    let root = state.host.user_root()?;
    let mut packages = keytao_app_core::packages::list_installed_packages(&state.core)
        .map_err(|error| error.to_string())?;
    if !keytao_core::RuntimeDirs::needs_migration(&root) {
        let key = keytao_core::RuntimeDirs::active_package_key(&root);
        for package in &mut packages {
            package.active = key.as_deref() == Some(package.scheme_key.as_str());
            package.in_use = package.active;
            let engine = package_engine(&state.core, &package.scheme_key);
            if engine == keytao_core::engine_choice::PackageEngine::LibjdEngine {
                package.engine = engine.as_str().into();
            }
        }
    }
    let mut packages: Vec<InstalledPackageDto> = runtime::dto(packages)?;
    for package in &mut packages {
        if let Ok(sizes) = keytao_app_core::package_cache::cache_sizes(
            &state.core,
            &root,
            &package.scheme_key,
        ) {
            package.build_cache_bytes = (sizes.build_bytes > 0).then_some(sizes.build_bytes);
            package.ime_jd_cache_bytes = (sizes.ime_jd_bytes > 0).then_some(sizes.ime_jd_bytes);
        }
    }
    Ok(packages)
}

fn package_engine(
    core: &keytao_app_core::Core,
    key: &str,
) -> keytao_core::engine_choice::PackageEngine {
    use keytao_core::engine_choice::PackageEngine;
    if keytao_app_core::libjd::imported_package_ready(core, key) {
        PackageEngine::LibjdEngine
    } else {
        PackageEngine::Rime
    }
}

pub async fn isolated_packages() -> Result<Vec<IsolatedPackageDto>, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let root = state.host.user_root()?;
    let core = state.core.clone();
    tokio::task::spawn_blocking(move || {
        let mut packages: Vec<IsolatedPackageDto> = runtime::dto(
            keytao_app_core::runtime_materialize::isolated_packages(&core, &root)
                .map_err(|error| error.to_string())?,
        )?;
        for package in &mut packages {
            package.engine = package_engine(&core, &package.package_key).as_str().into();
        }
        Ok(packages)
    })
    .await
    .map_err(|error| error.to_string())?
}

pub async fn package_orphan_report() -> Result<PackageOrphanReportDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    runtime::dto(
        keytao_app_core::package_orphans::report(&state.core, &state.host.user_root()?)
            .map_err(|error| error.to_string())?,
    )
}

pub fn package_migration_pending() -> Result<bool, String> {
    let root = runtime::state()?.host.user_root()?;
    Ok(keytao_core::RuntimeDirs::needs_migration(&root))
}

pub fn pending_migration_backup_dir() -> Result<Option<String>, String> {
    let root = runtime::state()?.host.user_root()?;
    keytao_app_core::package_migration::pending_backup_notice(&root)
        .map_err(|error| error.to_string())
}

pub fn dismiss_migration_backup_notice() -> Result<(), String> {
    let root = runtime::state()?.host.user_root()?;
    keytao_app_core::package_migration::dismiss_backup_notice(&root)
        .map_err(|error| error.to_string())
}

pub async fn migrate_to_isolated(
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<Option<String>, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let root = state.host.user_root()?;
    let core = state.core.clone();
    tokio::task::spawn_blocking(move || keytao_app_core::package_migration::start_app(&core, &root))
        .await
        .map_err(|error| error.to_string())?
        .map_err(|error| error.to_string())?;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    // A failed optional dictionary repair must not disable the user's other packages.
    Ok(keytao_app_core::addon::ensure_easy_english_deployed(&state.core, &host)
        .await
        .err()
        .map(|error| format!("Easy English 自动部署失败：{error}")))
}

pub async fn trash_package_orphans(
    files: Vec<PackageOrphanFileDto>,
    kept_backups: Option<Vec<PackageKeptBackupDto>>,
) -> Result<Vec<String>, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let files: Vec<_> = files
        .into_iter()
        .map(|file| keytao_app_core::package_orphans::OrphanFile {
            path: file.path,
            sha256: file.sha256,
            size: file.size,
        })
        .collect();
    let kept_backups: Vec<_> = kept_backups
        .unwrap_or_default()
        .into_iter()
        .map(|backup| keytao_app_core::package_orphans::KeptBackup {
            path: backup.path,
            backup: backup.backup,
        })
        .collect();
    keytao_app_core::package_orphans::trash_selected_with_backups(
        &state.core,
        &state.host.user_root()?,
        &files,
        &kept_backups,
    )
    .map_err(|error| error.to_string())
}

pub async fn inspect_local_scheme(
    directory_path: String,
) -> Result<LocalImportInspectionDto, String> {
    let state = runtime::state()?;
    let core = state.core.clone();
    let inspection = tokio::task::spawn_blocking(move || {
        keytao_app_core::packages::inspect_local_scheme(&core, std::path::Path::new(&directory_path))
            .map_err(|error| error.to_string())
    })
    .await
    .map_err(|error| format!("扫描方案失败：{error}"))??;
    runtime::dto(inspection)
}

pub async fn export_scheme_package_zip(
    package_key: String,
    destination: String,
) -> Result<(), String> {
    let core = runtime::state()?.core.clone();
    tokio::task::spawn_blocking(move || {
        keytao_app_core::packages::export_scheme_package_zip(
            &core,
            &package_key,
            std::path::Path::new(&destination),
        )
        .map_err(|error| error.to_string())
    })
    .await
    .map_err(|error| format!("导出方案失败：{error}"))?
}

pub async fn import_local_scheme(
    directory_path: String,
    display_name: String,
    scheme_key: Option<String>,
    selected_schemas: Option<Vec<String>>,
) -> Result<String, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let root = state.host.user_root()?;
    keytao_app_core::package_migration::ensure_before_write(&state.core, &root)
        .await
        .map_err(|error| error.to_string())?;
    let core = state.core.clone();
    tokio::task::spawn_blocking(move || {
        keytao_app_core::packages::import_local_scheme_selected(
            &core,
            std::path::Path::new(&directory_path),
            &display_name,
            scheme_key.as_deref(),
            selected_schemas.as_deref(),
        )
        .map_err(|error| error.to_string())
    })
    .await
    .map_err(|error| format!("导入任务失败：{error}"))?
}

pub async fn import_git_scheme(
    repo_url: String,
    mode: String,
    branch: Option<String>,
    asset_name: Option<String>,
    display_name: String,
    scheme_key: Option<String>,
) -> Result<String, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let root = state.host.user_root()?;
    let parsed_mode = keytao_app_core::packages::GitSchemeMode::parse(&mode)
        .map_err(|error| error.to_string())?;
    keytao_app_core::packages::import_git_scheme(
        &state.core,
        &root,
        keytao_app_core::packages::GitSchemeConfig {
            repo_url,
            mode: parsed_mode,
            branch,
            asset_name,
            schema_id: None,
        },
        &display_name,
        scheme_key.as_deref(),
    )
    .await
    .map_err(|error| error.to_string())
}

pub fn get_scheme_sync_state() -> Result<String, String> {
    Ok(keytao_app_core::scheme_sync::sync_state(&runtime::state()?.core).to_string())
}

pub fn set_scheme_sync_preferences(
    follow_account_sync: Option<bool>,
    scheme_key: Option<String>,
    sync: Option<bool>,
    settings_json: Option<String>,
) -> Result<String, String> {
    let settings = settings_json
        .map(|value| serde_json::from_str(&value))
        .transpose()
        .map_err(|error| error.to_string())?;
    keytao_app_core::scheme_sync::set_preferences(
        &runtime::state()?.core,
        follow_account_sync,
        scheme_key.as_deref(),
        sync,
        settings,
    )
    .map(|value| value.to_string())
    .map_err(|error| error.to_string())
}

pub fn export_scheme_profile() -> Result<String, String> {
    keytao_app_core::scheme_sync::export_profile(&runtime::state()?.core)
        .map(|value| value.to_string())
        .map_err(|error| error.to_string())
}

pub async fn upload_scheme_profile() -> Result<String, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    keytao_app_core::scheme_sync::upload_profile(&state.core)
        .await
        .map(|value| value.to_string())
        .map_err(|error| error.to_string())
}

pub async fn fetch_scheme_profile() -> Result<String, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    keytao_app_core::scheme_sync::fetch_profile(&state.core)
        .await
        .map(|value| value.to_string())
        .map_err(|error| error.to_string())
}

/// Applies preferences and adds missing packages. Activation requires a separate confirmed call.
pub async fn apply_scheme_profile(profile_json: String) -> Result<String, String> {
    let profile = serde_json::from_str(&profile_json).map_err(|error| error.to_string())?;
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    keytao_app_core::scheme_sync::apply_profile(&state.core, profile, &state.host.user_root()?)
        .await
        .map(|value| value.to_string())
        .map_err(|error| error.to_string())
}

pub async fn list_cloud_packages() -> Result<String, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let packages = keytao_app_core::cloud_packages::list(&state.core)
        .await
        .map_err(|error| error.to_string())?;
    serde_json::to_string(&packages).map_err(|error| error.to_string())
}

pub async fn preview_cloud_package(scheme_key: String) -> Result<String, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let preview = keytao_app_core::cloud_packages::preview(
        &state.core,
        &scheme_key,
        &state.host.user_root()?,
    )
    .map_err(|error| error.to_string())?;
    serde_json::to_string(&preview).map_err(|error| error.to_string())
}

pub async fn upload_cloud_package(
    scheme_key: String,
    expected_sha256: Option<String>,
) -> Result<String, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let package = keytao_app_core::cloud_packages::upload(
        &state.core,
        &scheme_key,
        &state.host.user_root()?,
        expected_sha256.as_deref(),
    )
    .await
    .map_err(|error| error.to_string())?;
    serde_json::to_string(&package).map_err(|error| error.to_string())
}

/// Runs Android's deployImeData callback under the same lock as install and rollback.
pub async fn deploy_android(
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<(), String> {
    #[cfg(target_os = "android")]
    {
        let state = runtime::state()?;
        let _guard = state.install_lock.lock().await;
        keytao_app_core::deploy::deploy_with_android_host(
            &state.core,
            &state.host.user_root()?,
            android_deploy,
        )
        .await
    }
    #[cfg(not(target_os = "android"))]
    {
        let _ = android_deploy;
        Err("Android deployment is only available on Android".into())
    }
}

pub async fn download_cloud_package(id: String) -> Result<(), String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    keytao_app_core::cloud_packages::download(&state.core, &id, &state.host.user_root()?)
        .await
        .map_err(|error| error.to_string())
}

pub async fn delete_cloud_package(id: String) -> Result<(), String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    keytao_app_core::cloud_packages::delete(&state.core, &id)
        .await
        .map_err(|error| error.to_string())
}

pub async fn get_cloud_usage() -> Result<CloudUsageDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::cloud_items::get_cloud_usage(&state.core)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub async fn list_cloud_items(kind: String) -> Result<Vec<CloudItemDto>, String> {
    let state = runtime::state()?;
    let host = theme_library_host()?;
    runtime::dto(
        keytao_app_core::cloud_items::list_cloud_items(&state.core, &host, &kind)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub async fn set_cloud_item_synced(
    kind: String,
    key: String,
    synced: bool,
) -> Result<CloudItemDto, String> {
    let state = runtime::state()?;
    let host = theme_library_host()?;
    runtime::dto(
        keytao_app_core::cloud_items::set_cloud_item_synced(&state.core, &host, &kind, &key, synced)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub async fn download_cloud_item(kind: String, key: String) -> Result<CloudItemDto, String> {
    let state = runtime::state()?;
    let host = theme_library_host()?;
    runtime::dto(
        keytao_app_core::cloud_items::download_cloud_item(&state.core, &host, &kind, &key)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub async fn delete_cloud_item(kind: String, key: String) -> Result<(), String> {
    let state = runtime::state()?;
    let host = theme_library_host()?;
    keytao_app_core::cloud_items::delete_cloud_item(&state.core, &host, &kind, &key)
        .await
        .map_err(|error| error.to_string())
}

pub async fn sync_cloud_items(force: bool) -> Result<CloudItemsSyncResultDto, String> {
    let state = runtime::state()?;
    let host = theme_library_host()?;
    runtime::dto(
        keytao_app_core::cloud_items::sync_cloud_items(&state.core, &host, force)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub async fn list_user_words(scheme_key: String) -> Result<Vec<UserWordDto>, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    runtime::dto(
        keytao_app_core::user_words::list_user_words(
            &state.core,
            &scheme_key,
            &state.host.user_root()?,
        )
        .map_err(|error| error.to_string())?,
    )
}

pub async fn add_user_word(
    scheme_key: String,
    word: String,
    code: String,
    weight: Option<String>,
) -> Result<UserWordMutationDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    runtime::dto(
        keytao_app_core::user_words::add_user_word(
            &state.core,
            &scheme_key,
            &state.host.user_root()?,
            &word,
            &code,
            weight,
        )
        .map_err(|error| error.to_string())?,
    )
}

#[allow(clippy::too_many_arguments)]
pub async fn update_user_word(
    scheme_key: String,
    id: u32,
    expected_word: String,
    expected_code: String,
    expected_weight: Option<String>,
    expected_remove: bool,
    word: String,
    code: String,
    weight: Option<String>,
) -> Result<UserWordMutationDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    runtime::dto(
        keytao_app_core::user_words::update_user_word(
            &state.core,
            &scheme_key,
            &state.host.user_root()?,
            id,
            &expected_word,
            &expected_code,
            expected_weight.as_deref(),
            expected_remove,
            &word,
            &code,
            weight,
        )
        .map_err(|error| error.to_string())?,
    )
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RimeDictPreviewDto {
    pub valid_count: u32,
    pub invalid_count: u32,
}

#[flutter_rust_bridge::frb(sync)]
pub fn preview_rime_dict_text(text: String) -> Result<RimeDictPreviewDto, String> {
    let parsed = keytao_app_core::user_words::parse_rime_dict_text(&text)
        .map_err(|error| error.to_string())?;
    Ok(RimeDictPreviewDto {
        valid_count: parsed.entries.len().try_into().unwrap_or(u32::MAX),
        invalid_count: parsed.invalid_count.try_into().unwrap_or(u32::MAX),
    })
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BatchAddUserWordsDto {
    pub added_count: u64,
    pub duplicate_count: u64,
    pub invalid_lines: Vec<String>,
    pub added_entries: Vec<UserWordDto>,
}

pub async fn add_user_words_batch(
    scheme_key: String,
    text: String,
) -> Result<BatchAddUserWordsDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    runtime::dto(
        keytao_app_core::user_words::add_user_words_batch(
            &state.core,
            &scheme_key,
            &state.host.user_root()?,
            &text,
        )
        .map_err(|error| error.to_string())?,
    )
}

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LuaActionDto {
    pub action: String,
    pub package_key: Option<String>,
    pub schema: Option<String>,
    pub word: Option<String>,
    pub code: Option<String>,
}

pub fn claim_pending_lua_action() -> Result<Option<LuaActionDto>, String> {
    let state = runtime::state()?;
    let root = state.host.user_root()?;
    let request = keytao_core::lua_action::claim_pending_app_action(&root);
    #[cfg(any(target_os = "android", target_os = "ios"))]
    let request = request.or_else(|| keytao_core::lua_action::claim_lua_action(&root));
    Ok(request.map(lua_action_dto))
}

pub fn claim_quick_add_action() -> Result<Option<LuaActionDto>, String> {
    let root = runtime::state()?.host.user_root()?;
    Ok(keytao_core::lua_action::claim_quick_add_action(&root).map(lua_action_dto))
}

fn lua_action_dto(request: keytao_core::lua_action::LuaActionRequest) -> LuaActionDto {
    LuaActionDto {
        action: request.action,
        package_key: request.package_key,
        schema: request.schema,
        word: request.word,
        code: request.code,
    }
}

pub async fn delete_user_word(
    scheme_key: String,
    id: u32,
    expected_word: String,
    expected_code: String,
    expected_weight: Option<String>,
    expected_remove: bool,
) -> Result<(), String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    keytao_app_core::user_words::delete_user_word(
        &state.core,
        &scheme_key,
        &state.host.user_root()?,
        id,
        &expected_word,
        &expected_code,
        expected_weight.as_deref(),
        expected_remove,
    )
    .map_err(|error| error.to_string())
}

pub async fn compare_user_words(scheme_key: String) -> Result<Vec<UserWordComparisonDto>, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    runtime::dto(
        keytao_app_core::user_words::compare_user_words(
            &state.core,
            &scheme_key,
            &state.host.user_root()?,
        )
        .map_err(|error| error.to_string())?,
    )
}

pub async fn lookup_user_word(
    scheme_key: String,
    word: String,
    code: String,
) -> Result<UserWordComparisonDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    runtime::dto(
        keytao_app_core::user_words::lookup_user_word(&state.core, &scheme_key, &word, &code)
            .map_err(|error| error.to_string())?,
    )
}

pub async fn suggest_keytao_codes(word: String) -> Option<CodeSuggestionDto> {
    let result = keytao_app_core::code_suggest::fetch_code_suggestions(&word).await?;
    Some(CodeSuggestionDto {
        suggestion: result.suggestion,
        codes: result
            .codes
            .into_iter()
            .map(|item| CodeSuggestionItemDto {
                code: item.code,
                taken_by: item.taken_by,
            })
            .collect(),
    })
}

pub async fn search_stock_words(
    scheme_key: String,
    query: String,
) -> Result<Vec<UserWordDto>, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    runtime::dto(
        keytao_app_core::user_words::search_stock_words(&state.core, &scheme_key, &query)
            .map_err(|error| error.to_string())?,
    )
}

pub async fn release_user_words_stock_cache() {
    if let Ok(state) = runtime::state() {
        state.core.release_user_words_stock_cache();
    }
}

pub async fn set_user_word_removed(
    scheme_key: String,
    word: String,
    code: String,
    remove: bool,
) -> Result<(), String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    keytao_app_core::user_words::set_user_word_removed(
        &state.core,
        &scheme_key,
        &state.host.user_root()?,
        &word,
        &code,
        remove,
    )
    .map_err(|error| error.to_string())
}

pub async fn take_user_words_report(scheme_key: String) -> Result<UserWordsReportDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    runtime::dto(
        keytao_app_core::user_words::take_user_words_report(&state.core, &scheme_key)
            .map_err(|error| error.to_string())?,
    )
}

pub async fn download_scheme_package(scheme_key: String) -> Result<(), String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    keytao_app_core::packages::download_scheme_package(
        &state.core,
        &scheme_key,
        &state.host.user_root()?,
    )
    .await
    .map_err(|error| error.to_string())
}

pub async fn check_scheme_updates(scheme_key: Option<String>) -> Result<Vec<SchemeUpdateDto>, String> {
    runtime::dto(keytao_app_core::packages::check_scheme_updates(&runtime::state()?.core, scheme_key.as_deref())
        .await.map_err(|error| error.to_string())?)
}

pub async fn scheme_download_sizes() -> Result<std::collections::HashMap<String, u64>, String> {
    keytao_app_core::cdn::scheme_download_sizes()
        .await
        .map(|sizes| sizes.into_iter().collect())
}

pub fn get_dismissed_scheme_updates() -> Result<std::collections::HashMap<String, String>, String> {
    Ok(runtime::state()?
        .core
        .state()
        .dismissed_scheme_updates
        .into_iter()
        .collect())
}

pub fn dismiss_scheme_update(scheme_key: String, version: String) -> Result<(), String> {
    let scheme_key = keytao_app_core::scheme::validate_scheme_key(&scheme_key)?;
    runtime::state()?
        .core
        .update_state(|state| {
            state
                .dismissed_scheme_updates
                .insert(scheme_key.into(), version);
        })
        .map_err(|error| error.to_string())
}

pub async fn switch_package(
    package_key: String,
    schema_id: Option<String>,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<(), String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    #[cfg(target_os = "windows")]
    state.host.require_default_windows_root()?;
    #[cfg(not(target_os = "android"))]
    let _ = android_deploy;
    keytao_app_core::deploy::switch_package_with_schema(
        &state.core,
        &state.host.user_root()?,
        &package_key,
        schema_id.as_deref(),
        #[cfg(target_os = "android")]
        android_deploy,
    )
    .await
}

pub fn libjd_status() -> Result<LibjdStatusDto, String> {
    let status = keytao_app_core::libjd::libjd_status();
    Ok(LibjdStatusDto {
        available: status.available,
        installed_version: status.installed_version,
    })
}

pub fn input_engine() -> Result<String, String> {
    let root = runtime::state()?.host.user_root()?;
    Ok(keytao_app_core::libjd::input_engine(&root).as_str().into())
}

pub fn input_engine_enabled() -> Result<bool, String> {
    let root = runtime::state()?.host.user_root()?;
    Ok(keytao_core::engine_choice::is_enabled(&root))
}

pub async fn set_input_engine_enabled(enabled: bool) -> Result<(), String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let root = state.host.user_root()?;
    #[cfg(target_os = "macos")]
    {
        keytao_app_core::ime_status::macos::set_input_engine_enabled(&root, enabled).await
    }
    #[cfg(target_os = "windows")]
    {
        tokio::task::spawn_blocking(move || {
            keytao_app_core::ime_status::windows::set_input_engine_enabled(&root, enabled)
        })
        .await
        .map_err(|error| error.to_string())?
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        keytao_core::engine_choice::set_enabled(&root, enabled)
    }
}

pub async fn set_input_engine(
    engine: String,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<(), String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    #[cfg(target_os = "windows")]
    if engine == "libjd_engine" {
        state.host.require_default_windows_root()?;
    }
    let root = state.host.user_root()?;
    keytao_app_core::package_migration::ensure_before_write(&state.core, &root)
        .await
        .map_err(format_libjd_error)?;
    let previous = keytao_app_core::libjd::input_engine(&root);
    keytao_app_core::libjd::set_input_engine(&state.core, &root, &engine)
        .map_err(format_libjd_error)?;
    if engine == "rime" {
        let host = InstallHost::new(state.host.clone(), android_deploy);
        if let Err(error) = keytao_app_core::addon::ensure_easy_english_deployed(&state.core, &host).await {
            if previous.as_str() != engine {
                keytao_app_core::libjd::set_input_engine(&state.core, &root, previous.as_str())
                    .map_err(|restore| format!("{error}；恢复输入引擎失败：{restore}"))?;
            }
            return Err(error.to_string());
        }
    }
    Ok(())
}

pub async fn import_libjd_package(key: String, schema_id: Option<String>) -> Result<u32, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    #[cfg(target_os = "windows")]
    state.host.require_default_windows_root()?;
    let root = state.host.user_root()?;
    let skipped = keytao_app_core::libjd::import_package(&state.core, &root, &key, schema_id.as_deref())
        .await
        .map_err(format_libjd_error)?;
    Ok(u32::try_from(skipped).unwrap_or(u32::MAX))
}

fn format_libjd_error(error: keytao_app_core::CoreError) -> String {
    use keytao_app_core::CoreError;
    eprintln!("ime-jd operation failed: {error}");
    match error {
        CoreError::Network(reason) => format!("网络连接失败：{reason}"),
        CoreError::Io(_) | CoreError::Parse(_) => "无法保存 ime-jd 设置或文件".into(),
        CoreError::Other(message) | CoreError::Unsupported(message) => message,
        _ => "ime-jd 操作失败".into(),
    }
}

pub async fn remove_scheme_package(
    scheme_key: String,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<Vec<String>, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    keytao_app_core::packages::remove_scheme_package(&state.core, &scheme_key, &host)
        .await
        .map_err(|error| error.to_string())
}

pub async fn release_package_cache(scheme_key: String, ime_jd: bool) -> Result<(), String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let root = state.host.user_root()?;
    let core = state.core.clone();
    tokio::task::spawn_blocking(move || {
        keytao_app_core::package_cache::release(&core, &root, &scheme_key, ime_jd)
            .map_err(|error| error.to_string())
    })
    .await
    .map_err(|error| error.to_string())?
}

pub async fn repair_scheme_package(
    package_key: String,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<Option<String>, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    #[cfg(target_os = "windows")]
    state.host.require_default_windows_root()?;
    let root = state.host.user_root()?;
    let was_active = keytao_core::RuntimeDirs::active_package_key(&root).is_some_and(|active| {
        active == package_key
            || active.strip_prefix("builtin/") == Some(package_key.as_str())
    });
    let backup = keytao_app_core::packages::repair_package_for_redeploy(
        &state.core,
        &root,
        &package_key,
    )
    .await
    .map_err(|error| error.to_string())?;
    let normalized = package_key
        .strip_prefix("builtin/")
        .unwrap_or(&package_key);
    #[cfg(not(target_os = "android"))]
    let _ = &android_deploy;
    let redeploy = if was_active {
        keytao_app_core::deploy::switch_package_with_schema(
            &state.core,
            &root,
            normalized,
            None,
            #[cfg(target_os = "android")]
            android_deploy,
        )
        .await
    } else {
        keytao_app_core::deploy::deploy_package(
            &state.core,
            &root,
            normalized,
            #[cfg(target_os = "android")]
            android_deploy,
        )
        .await
    };
    redeploy.map_err(|error| match &backup {
        Some(path) => format!("{error}；修复备份目录：{path}"),
        None => error,
    })?;
    Ok(backup)
}

/// The persisted account, if a token is stored. The token never leaves Rust.
pub fn account_session() -> Result<Option<AccountUserDto>, String> {
    let state = runtime::state()?.core.state();
    match (state.auth_token, state.user) {
        (Some(_), Some(user)) => Ok(Some(runtime::dto(user)?)),
        _ => Ok(None),
    }
}

pub async fn fetch_ai_entitlement() -> Result<String, String> {
    let value = keytao_app_core::billing::fetch_ai_entitlement(&runtime::state()?.core)
        .await
        .map_err(|error| error.to_string())?;
    serde_json::to_string(&value).map_err(|error| error.to_string())
}

pub async fn claim_ai_trial() -> Result<String, String> {
    let value = keytao_app_core::billing::claim_ai_trial(&runtime::state()?.core)
        .await
        .map_err(|error| error.to_string())?;
    serde_json::to_string(&value).map_err(|error| error.to_string())
}

pub async fn create_billing_checkout(plan_slug: String, channel: String) -> Result<String, String> {
    let value = keytao_app_core::billing::create_billing_checkout(
        &runtime::state()?.core,
        &plan_slug,
        &channel,
    )
    .await
    .map_err(|error| error.to_string())?;
    serde_json::to_string(&value).map_err(|error| error.to_string())
}

pub async fn query_billing_order(order_no: String) -> Result<String, String> {
    let value = keytao_app_core::billing::query_billing_order(&runtime::state()?.core, &order_no)
        .await
        .map_err(|error| error.to_string())?;
    serde_json::to_string(&value).map_err(|error| error.to_string())
}

pub async fn redeem_billing_code(code: String) -> Result<(), String> {
    keytao_app_core::billing::redeem_billing_code(&runtime::state()?.core, &code)
        .await
        .map_err(|error| error.to_string())
}

pub async fn submit_billing_payer_note(order_no: String, note: String) -> Result<(), String> {
    keytao_app_core::billing::submit_billing_payer_note(&runtime::state()?.core, &order_no, &note)
        .await
        .map_err(|error| error.to_string())
}

pub async fn verify_apple_iap(signed_transaction: String, plan_slug: String) -> Result<(), String> {
    keytao_app_core::billing::verify_apple_iap(
        &runtime::state()?.core,
        &signed_transaction,
        &plan_slug,
    )
    .await
    .map_err(|error| error.to_string())
}

pub async fn verify_google_play_purchase(
    purchase_token: String,
    product_id: String,
    plan_slug: String,
) -> Result<(), String> {
    keytao_app_core::billing::verify_google_play_purchase(
        &runtime::state()?.core,
        &purchase_token,
        &product_id,
        &plan_slug,
    )
    .await
    .map_err(|error| error.to_string())
}

pub async fn get_account_stats() -> Result<AccountStatsDto, String> {
    runtime::dto(
        keytao_app_core::account::get_account_stats(&runtime::state()?.core)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub async fn issue_website_session(origin: String, account_id: i64) -> Result<String, String> {
    keytao_app_core::account::issue_website_session(&runtime::state()?.core, &origin, account_id)
        .await
        .map_err(|error| error.to_string())
}

pub async fn account_login(name: String, password: String) -> Result<AccountUserDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let session = keytao_app_core::account::keytao_login(&state.core, name, password)
        .await
        .map_err(|error| error.to_string())?;
    runtime::dto(session.user)
}

pub async fn account_exchange_pkce(
    code: String,
    code_verifier: String,
) -> Result<AccountUserDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let session =
        keytao_app_core::account::keytao_exchange_pkce(&state.core, code, code_verifier)
            .await
            .map_err(|error| error.to_string())?;
    runtime::dto(session.user)
}

/// Refreshes an aging token at startup without prompting for credentials.
pub async fn account_refresh() -> Result<Option<AccountUserDto>, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    keytao_app_core::account::startup_refresh(&state.core)
        .await
        .map_err(|error| error.to_string())?;
    account_session()
}

/// Fetches the latest account profile (nickname, level, badges) from `/api/auth/me`.
pub async fn account_refresh_profile() -> Result<Option<AccountUserDto>, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    match keytao_app_core::account::refresh_profile(&state.core)
        .await
        .map_err(|error| error.to_string())?
    {
        Some(user) => Ok(Some(runtime::dto(user)?)),
        None => Ok(None),
    }
}

pub async fn account_logout() -> Result<(), String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    state.core.clear_auth().map_err(|error| error.to_string())
}

/// Merges the user dictionary in place without deploying.
pub async fn account_sync_user_dictionary(
    confirmed_deletions: Option<UserDictionaryDeletionConfirmationDto>,
) -> Result<UserDictionarySyncDto, String> {
    let state = runtime::state()?;
    let _guard = state.sync_lock.lock().await;
    let token = state.core.state().auth_token.ok_or("未登录")?;
    let result = keytao_app_core::account::sync_user_dictionary(
        &state.core,
        &state.host,
        token,
        confirmed_deletions.map(|confirmed| {
            keytao_app_core::account::UserDictionaryDeletionConfirmation {
                local_deletions: confirmed
                    .local_deletions
                    .into_iter()
                    .map(|entry| keytao_app_core::account::UserDictionaryDeletion {
                        word: entry.word,
                        code: entry.code,
                        remove: entry.remove,
                    })
                    .collect(),
                server_deletions: confirmed
                    .server_deletions
                    .into_iter()
                    .map(|entry| keytao_app_core::account::UserDictionaryDeletion {
                        word: entry.word,
                        code: entry.code,
                        remove: entry.remove,
                    })
                    .collect(),
            }
        }),
    )
    .await
    .map_err(|error| error.to_string())?;
    Ok(UserDictionarySyncDto {
        overlay_changed: result.overlay_changed,
        file_name: result.file_name,
        count: result.count as u64,
        message: result.message,
        pending: result.pending,
        local_deletions: result
            .local_deletions
            .into_iter()
            .map(|entry| UserDictionaryDeletionDto {
                word: entry.word,
                code: entry.code,
                remove: entry.remove,
            })
            .collect(),
        server_deletions: result
            .server_deletions
            .into_iter()
            .map(|entry| UserDictionaryDeletionDto {
                word: entry.word,
                code: entry.code,
                remove: entry.remove,
            })
            .collect(),
    })
}

pub async fn account_pending_words() -> Result<String, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let words = keytao_app_core::submission::pending_user_words(&state.core)
        .await
        .map_err(|error| error.to_string())?;
    serde_json::to_string(&words).map_err(|error| error.to_string())
}

#[derive(serde::Deserialize)]
pub struct DictionaryRowDto {
    pub word: String,
    pub code: String,
    pub weight: String,
    pub table: String,
    pub overridden: bool,
}

#[derive(serde::Deserialize)]
pub struct DictionaryPageDto {
    pub rows: Vec<DictionaryRowDto>,
    pub total: u32,
    pub tables: Vec<String>,
}

pub fn dictionary_candidate_codes(package: String, schema: String, word: String) -> Result<Vec<String>, String> {
    let state = runtime::state()?;
    let root = state.host.user_root()?;
    keytao_app_core::dictionary_editor::ensure_runtime(&state.core, &root, &package)
        .map_err(|error| error.to_string())?;
    keytao_app_core::dictionary_editor::candidate_codes(&root, &package, &schema, &word)
        .map_err(|error| error.to_string())
}

pub fn browse_dictionary(
    package: String, schema: String, query: String, exact_code: bool, offset: u32, limit: u32,
    table: Option<String>, modified_only: bool, homographs_only: bool,
) -> Result<DictionaryPageDto, String> {
    let state = runtime::state()?;
    let root = state.host.user_root()?;
    keytao_app_core::dictionary_editor::ensure_runtime(&state.core, &root, &package)
        .map_err(|error| error.to_string())?;
    runtime::dto(keytao_app_core::dictionary_editor::browse_filtered(
        &root, &package, &schema, &query, exact_code, offset as usize, limit as usize,
        table.as_deref(), modified_only, homographs_only,
    ).map_err(|error| error.to_string())?)
}

pub async fn edit_dictionary(
    package: String, schema: String, code: String, expected: Vec<String>, ordered: Vec<String>,
    recode_word: Option<String>, new_code: Option<String>, replacement_word: Option<String>,
    restore: bool, expected_account_id: Option<i64>,
) -> Result<(), String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let root = state.host.user_root()?;
    let recode = match (recode_word.as_deref(), new_code.as_deref(), replacement_word.as_deref()) {
        (Some(word), Some(code), replacement) => Some((word, code, replacement.unwrap_or(word))),
        (None, None, None) => None,
        _ => return Err("请选择词条并填写新编码".into()),
    };
    keytao_app_core::dictionary_editor::ensure_runtime(&state.core, &root, &package)
        .map_err(|error| error.to_string())?;
    keytao_app_core::dictionary_editor::edit(
        &state.core, expected_account_id, &root, &package, &schema, &code, &expected, &ordered, recode, restore,
    ).map_err(|error| error.to_string())
}

pub fn contribution_enabled() -> Result<bool, String> {
    keytao_app_core::submission::contribution_enabled(&runtime::state()?.core)
        .map_err(|error| error.to_string())
}

pub async fn set_contribution_enabled(expected_account_id: i64, enabled: bool) -> Result<(), String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    keytao_app_core::submission::set_contribution_enabled(&state.core, expected_account_id, enabled)
        .map_err(|error| error.to_string())
}

pub async fn draft_dictionary_contribution(
    expected_account_id: i64, schema: String, entries_json: String, order_json: Option<String>,
) -> Result<String, String> {
    let entries: keytao_app_core::submission::ContributionEntries =
        serde_json::from_str(&entries_json).map_err(|error| error.to_string())?;
    let order = order_json.as_deref().map(serde_json::from_str).transpose().map_err(|error| error.to_string())?;
    let state = runtime::state()?;
    let result = keytao_app_core::submission::draft_dictionary_contribution(
        &state.core, expected_account_id, &schema, entries, order,
    ).await.map_err(|error| error.to_string())?;
    serde_json::to_string(&result).map_err(|error| error.to_string())
}

pub fn dictionary_contribution_drafts() -> Result<String, String> {
    let drafts = keytao_app_core::submission::dictionary_contribution_drafts(&runtime::state()?.core)
        .map_err(|error| error.to_string())?;
    serde_json::to_string(&drafts).map_err(|error| error.to_string())
}

pub async fn account_prepare_submission(entries_json: String) -> Result<String, String> {
    #[derive(serde::Deserialize)]
    struct Selection {
        package: String,
        schema: String,
        entries: Vec<keytao_app_core::submission::SubmissionWord>,
    }
    let selected: Selection = serde_json::from_str(&entries_json).map_err(|error| error.to_string())?;
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let preview = keytao_app_core::submission::prepare_submission(
        &state.core, &selected.package, &selected.schema, selected.entries,
    )
        .await
        .map_err(|error| error.to_string())?;
    serde_json::to_string(&preview).map_err(|error| error.to_string())
}

pub async fn account_submit_words(preview_json: String) -> Result<String, String> {
    let preview = serde_json::from_str(&preview_json).map_err(|error| error.to_string())?;
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let result = keytao_app_core::submission::submit(&state.core, preview)
        .await
        .map_err(|error| error.to_string())?;
    serde_json::to_string(&result).map_err(|error| error.to_string())
}

pub async fn fetch_scheme_release(scheme: String) -> Result<SchemeReleaseDto, String> {
    let release = keytao_app_core::scheme::fetch_scheme_release(&scheme)
        .await
        .map_err(|error| error.to_string())?;
    Ok(SchemeReleaseDto {
        scheme: release.scheme,
        label: release.label,
        version: release.version,
        name: release.name,
        published_at: release.published_at,
        download_url: release.download_url,
        asset_name: release.asset_name,
    })
}

pub async fn fetch_latest_release() -> Result<ReleaseInfoDto, String> {
    runtime::dto(
        keytao_app_core::scheme::fetch_latest_release(&runtime::state()?.core)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub async fn check_app_update() -> Result<AppUpdateDto, String> {
    runtime::dto(
        keytao_app_core::update::check_app_update(&runtime::state()?.core)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub async fn set_app_update_prereleases(enabled: bool) -> Result<(), String> {
    keytao_app_core::update::set_app_update_prereleases(&runtime::state()?.core, enabled)
        .await
        .map_err(|error| error.to_string())
}

pub fn set_website_settings(origin: String, hidden: bool) -> Result<(), String> {
    if !matches!(
        origin.as_str(),
        "https://keytao.rea.ink" | "https://keytao.vercel.app"
    ) {
        return Err("Unsupported KeyTao website origin".into());
    }
    runtime::state()?
        .core
        .update_state(|state| {
            state.website_origin = Some(origin);
            state.website_hidden = hidden;
        })
        .map_err(|error| error.to_string())
}

pub fn set_reduce_motion(enabled: bool) -> Result<(), String> {
    runtime::state()?
        .core
        .update_state(|state| state.reduce_motion = enabled)
        .map_err(|error| error.to_string())
}

pub async fn download_app_update(version: String) -> Result<bool, String> {
    keytao_app_core::update::download_app_update(&runtime::state()?.core, &version).await
}

pub async fn open_app_update_package(version: String, restart: bool) -> Result<String, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    keytao_app_core::update::open_app_update_package(&state.core, &version, restart).await
}

pub fn cancel_scheme_download() -> Result<(), String> {
    runtime::state()?.core.cancel_download();
    Ok(())
}

/// Cleans up the download after extraction and package recording. Resolves
/// parent directories and rejects symlink files before deleting inside cache.
pub async fn remove_downloaded_archive(path: String) -> Result<(), String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let archive = downloaded_archive_path(state, &path)?;
    match std::fs::symlink_metadata(&archive) {
        Ok(metadata) if metadata.is_file() => match std::fs::remove_file(archive) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(error.to_string()),
        },
        Ok(_) => Err("Downloaded archive must be a regular file".into()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error.to_string()),
    }
}

fn downloaded_archive_path(state: &runtime::BridgeState, path: &str) -> Result<std::path::PathBuf, String> {
    let path = runtime::absolute_dir(path)?;
    let cache = state
        .core
        .env()
        .cache_dir
        .canonicalize()
        .map_err(|error| error.to_string())?;
    let parent = path
        .parent()
        .ok_or("Downloaded archive must have a parent directory")?
        .canonicalize()
        .map_err(|error| error.to_string())?;
    let archive = parent.join(
        path.file_name()
            .ok_or("Downloaded archive must have a filename")?,
    );
    if !parent.starts_with(&cache) {
        return Err("Downloaded archive must be a file inside the bridge cache directory".into());
    }
    Ok(archive)
}

/// Installs the published archive of a built-in scheme without deploying.
pub async fn install_scheme_from_url(
    url: String,
    scheme_key: String,
    version: Option<String>,
) -> Result<InstallResultDto, String> {
    keytao_app_core::scheme::validate_scheme_key(&scheme_key)?;
    #[cfg(target_os = "android")]
    {
        let _ = (url, scheme_key, version);
        Err("Use the platform installation flow on Android".into())
    }
    #[cfg(not(target_os = "android"))]
    {
        let state = runtime::state()?;
        // Core's downloader uses a fixed cache filename; serialize installations.
        let _guard = state.install_lock.lock().await;
        let root = state.host.user_root()?;
        std::fs::create_dir_all(&root).map_err(|error| error.to_string())?;
        let archive = keytao_app_core::download::download_to_temp(&state.core, url)
            .await
            .map_err(|error| error.to_string())?;
        let result = keytao_app_core::install::install_live_scheme(
            &state.core,
            archive.clone(),
            &root,
            &scheme_key,
            version.as_deref(),
        )
        .await;
        let _ = std::fs::remove_file(archive);
        result.map(install_result_dto).map_err(|error| error.to_string())
    }
}

#[flutter_rust_bridge::frb(ignore)]
fn install_result_dto(result: keytao_app_core::scheme_types::InstallResult) -> InstallResultDto {
    InstallResultDto {
        merged_schemas: result.merged_schemas,
        logs: result.logs,
        verify: result
            .verify
            .into_iter()
            .map(|entry| VerifyEntryDto {
                path: entry.path,
                ok: entry.ok,
                note: entry.note,
            })
            .collect(),
    }
}

/// Call after storage permission. The Android channel resolves the destination;
/// finish_android_install performs the transactional installation in Core.
pub async fn prepare_android_install(url: String) -> Result<String, String> {
    #[cfg(target_os = "android")]
    {
        let state = runtime::state()?;
        let _guard = state.install_lock.lock().await;
        keytao_app_core::install::prepare_android_install(
            &state.core,
            &state.host.user_root()?,
            url,
        )
        .await
        .map_err(|error| error.to_string())
    }
    #[cfg(not(target_os = "android"))]
    {
        let _ = url;
        Err("Android installation is only available on Android".into())
    }
}

/// Pass jsonEncode of the Android channel's smart-extract result unchanged.
pub async fn finish_android_install(
    result_json: String,
    scheme_key: String,
    version: Option<String>,
) -> Result<InstallResultDto, String> {
    keytao_app_core::scheme::validate_scheme_key(&scheme_key)?;
    #[cfg(target_os = "android")]
    {
        let result: serde_json::Value =
            serde_json::from_str(&result_json).map_err(|error| error.to_string())?;
        if result["coreInstall"].as_bool() != Some(true) {
            return Err("Android private installation is required".into());
        }
        let state = runtime::state()?;
        let _guard = state.install_lock.lock().await;
        let user_root = state.host.user_root()?;
        let active = result["packageRoot"]
            .as_str()
            .filter(|root| std::path::Path::new(root).is_absolute())
            .and_then(|root| std::path::Path::new(root).canonicalize().ok())
            .zip(user_root.canonicalize().ok())
            .is_some_and(|(root, default_root)| root == default_root);
        if !active {
            return Err("Android private installation must target the IME root".into());
        }
        let archive = result["packageZipPath"]
            .as_str()
            .ok_or("Android installation is missing its archive")?;
        let archive = downloaded_archive_path(state, archive)?;
        if !std::fs::symlink_metadata(&archive).is_ok_and(|metadata| metadata.is_file()) {
            return Err("Downloaded archive must be a regular file".into());
        }
        keytao_app_core::install::install_live_scheme(
            &state.core,
            archive.to_string_lossy().into_owned(),
            &user_root,
            &scheme_key,
            version.as_deref(),
        )
        .await
        .map(install_result_dto)
        .map_err(|error| error.to_string())
    }
    #[cfg(not(target_os = "android"))]
    {
        let _ = (result_json, scheme_key, version);
        Err("Android installation is only available on Android".into())
    }
}

/// Android Rime deployment belongs to the deployImeData platform channel.
pub async fn deploy_default() -> Result<DeployResultDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let root = state.host.user_root()?;
    use keytao_core::engine_choice::{self, PackageEngine};
    if keytao_app_core::libjd::input_engine(&root) == PackageEngine::LibjdEngine {
        let key = engine_choice::active_package(&root).ok_or("当前没有可重新部署的 ime-jd 方案")?;
        let (_, schema) = keytao_core::libjd::imported_dictionary(&state.core.env().data_dir, &key)
            .ok_or("请先转换此方案的词库")?;
        let skipped = keytao_app_core::libjd::import_package(
            &state.core,
            &root,
            &key,
            Some(&schema.id),
        )
        .await
        .map_err(format_libjd_error)?;
        return Ok(DeployResultDto {
            success: true,
            message: "已重新部署 ime-jd 词库".into(),
            warning: (skipped > 0).then(|| format!("跳过 {skipped} 条不兼容词条")),
        });
    }
    #[cfg(any(
        target_os = "macos",
        target_os = "windows",
        target_os = "linux",
        target_os = "ios"
    ))]
    {
        runtime::dto(state.host.deploy_default().await?)
    }
    #[cfg(not(any(
        target_os = "macos",
        target_os = "windows",
        target_os = "linux",
        target_os = "ios"
    )))]
    Err("Use deployImeData on Android; deployment is unavailable on this platform".into())
}

/// Apply only this form's additions to an independently edited runtime word list.
pub async fn prepare_quick_add_deploy(
    package_key: String,
    words: Vec<UserWordDto>,
) -> Result<(), String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let root = state.host.user_root()?;
    let entries = words.into_iter().map(|word| (word.word, word.code)).collect::<Vec<_>>();
    keytao_app_core::user_words::apply_quick_add_to_runtime(
        &state.core,
        package_key.strip_prefix("builtin/").unwrap_or(&package_key),
        &root,
        &package_key,
        &entries,
    )
    .map_err(|err| err.to_string())
}

/// Rebuild the edited package, or the active package when no target was supplied.
pub async fn deploy_active_package(
    android_deploy: impl Fn() -> DartFnFuture<String>,
    package_key: Option<String>,
    schema_id: Option<String>,
) -> Result<DeployResultDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let root = state.host.user_root()?;
    use keytao_core::engine_choice::{self, PackageEngine};
    let active_jd = engine_choice::active_package(&root);
    let uses_jd = keytao_app_core::libjd::input_engine(&root) == PackageEngine::LibjdEngine;
    let requested = package_key.as_deref();
    let mut warning = None;
    if uses_jd
        || requested.is_some_and(|key| keytao_app_core::libjd::imported_package_ready(&state.core, key))
    {
        let key = requested.or(active_jd.as_deref()).ok_or("当前没有可重新部署的 ime-jd 方案")?;
        if let Some(skipped) =
            keytao_app_core::libjd::refresh_package(&state.core, &root, key, schema_id.as_deref())
                .await
                .map_err(format_libjd_error)?
        {
            warning = (skipped > 0).then(|| format!("ime-jd 跳过 {skipped} 条不兼容词条"));
            if uses_jd {
                return Ok(DeployResultDto {
                    success: true,
                    message: "已更新 ime-jd 词库".into(),
                    warning,
                });
            }
        } else if uses_jd && active_jd.as_deref() == Some(key) && schema_id.is_none() {
            return Err("请先转换此方案的词库".into());
        }
    }
    if let Some(key) = package_key.or_else(|| keytao_core::RuntimeDirs::active_package_key(&root)) {
        keytao_app_core::deploy::deploy_package(
            &state.core,
            &root,
            &key,
            #[cfg(target_os = "android")]
            android_deploy,
        )
        .await?;
        #[cfg(not(target_os = "android"))]
        let _ = android_deploy;
        return Ok(DeployResultDto {
            success: true,
            message: if schema_id.is_some() && uses_jd {
                "已部署 Rime 词库，切换到此子方案的 ime-jd 模式时可转换使用"
            } else {
                "已部署词库所属方案"
            }.into(),
            warning,
        });
    }
    #[cfg(not(target_os = "android"))]
    let _ = android_deploy;
    #[cfg(any(
        target_os = "macos",
        target_os = "windows",
        target_os = "linux",
        target_os = "ios"
    ))]
    {
        runtime::dto(state.host.deploy_default().await?)
    }
    #[cfg(not(any(
        target_os = "macos",
        target_os = "windows",
        target_os = "linux",
        target_os = "ios"
    )))]
    {
        let error = android_deploy().await;
        if !error.is_empty() {
            return Err(error);
        }
        Ok(DeployResultDto {
            success: true,
            message: "已重新部署".into(),
            warning: None,
        })
    }
}

pub async fn get_android_ime_input_settings() -> Result<AndroidImeInputSettingsDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::get_android_ime_input_settings(
            runtime::state()?.host.clone(),
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

pub async fn plan_learning_sentence(scheme_key: String, text: String) -> Result<String, String> {
    let state = runtime::state()?;
    let plan = keytao_app_core::learning::plan_learning_sentence(
        &state.core,
        &state.host,
        &scheme_key,
        &text,
    )
    .map_err(|error| error.to_string())?;
    serde_json::to_string(&plan).map_err(|error| error.to_string())
}

pub async fn learning_runtime_info() -> Result<String, String> {
    let state = runtime::state()?;
    let info = keytao_app_core::learning::inspect_learning_runtime(&state.host)
        .map_err(|error| error.to_string())?;
    serde_json::to_string(&info).map_err(|error| error.to_string())
}

pub async fn learning_process_key(
    schema_id: Option<String>,
    keycode: u32,
    mask: u32,
) -> Result<String, String> {
    let state = runtime::state()?;
    let step = keytao_app_core::learning::learning_process_key(
        &state.host,
        schema_id.as_deref(),
        keycode,
        mask,
    )
    .map_err(|error| error.to_string())?;
    serde_json::to_string(&step).map_err(|error| error.to_string())
}

pub async fn learning_reset_session(schema_id: Option<String>) -> Result<String, String> {
    let state = runtime::state()?;
    let step = keytao_app_core::learning::learning_reset_session(
        &state.host,
        schema_id.as_deref(),
    )
    .map_err(|error| error.to_string())?;
    serde_json::to_string(&step).map_err(|error| error.to_string())
}

pub async fn learning_close_session() -> Result<(), String> {
    keytao_app_core::learning::learning_close_session();
    Ok(())
}

pub async fn fetch_learning_sentences(refresh: bool) -> Result<String, String> {
    let catalog = keytao_app_core::learning::fetch_learning_sentences(refresh).await;
    serde_json::to_string(&catalog).map_err(|error| error.to_string())
}

pub async fn get_mobile_toolbar_buttons() -> Result<String, String> {
    keytao_app_core::ime_settings::get_mobile_toolbar_buttons(runtime::state()?.host.clone())
        .await
        .map_err(|error| error.to_string())
}

pub async fn set_mobile_toolbar_buttons(buttons_json: String) -> Result<String, String> {
    keytao_app_core::ime_settings::set_mobile_toolbar_buttons(
        runtime::state()?.host.clone(),
        buttons_json,
    )
    .await
    .map_err(|error| error.to_string())
}

pub async fn get_mobile_key_sound_settings() -> Result<MobileKeySoundSettingsDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::get_mobile_key_sound_settings(
            runtime::state()?.host.clone(),
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

pub async fn set_mobile_key_sound_settings(
    enabled: bool,
    volume: u8,
    profile: String,
) -> Result<MobileKeySoundSettingsDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::set_mobile_key_sound_settings(
            runtime::state()?.host.clone(),
            enabled,
            volume,
            profile,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

pub async fn import_custom_key_sound(
    slot: String,
    source_path: String,
) -> Result<MobileKeySoundSettingsDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::import_custom_key_sound(
            runtime::state()?.host.clone(),
            slot,
            source_path,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

pub async fn clear_custom_key_sound(slot: String) -> Result<MobileKeySoundSettingsDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::clear_custom_key_sound(
            runtime::state()?.host.clone(),
            slot,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

pub async fn add_custom_key_sound_to_library(
    source_path: String,
    display_name: Option<String>,
) -> Result<MobileKeySoundSettingsDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::add_custom_key_sound_to_library(
            runtime::state()?.host.clone(),
            source_path,
            display_name,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

pub async fn delete_custom_key_sound_from_library(
    filename: String,
) -> Result<MobileKeySoundSettingsDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::delete_custom_key_sound_from_library(
            runtime::state()?.host.clone(),
            filename,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

pub async fn set_mobile_key_sound_slot(
    slot: String,
    selection: String,
) -> Result<MobileKeySoundSettingsDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::set_mobile_key_sound_slot(
            runtime::state()?.host.clone(),
            slot,
            selection,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

pub async fn resolve_mobile_key_sound_preview_path(
    source: String,
    slot: String,
) -> Result<Option<String>, String> {
    keytao_app_core::ime_settings::resolve_mobile_key_sound_preview_path(
        runtime::state()?.host.clone(),
        source,
        slot,
    )
    .await
    .map_err(|error| error.to_string())
}

/// Saves all writable fields; returned path/message fields are read-only.
pub async fn set_android_ime_input_settings(
    settings: AndroidImeInputSettingsDto,
) -> Result<AndroidImeInputSettingsDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::set_android_ime_input_settings(
            runtime::state()?.host.clone(),
            settings.haptics_enabled,
            settings.haptic_intensity,
            settings.enter_key_behavior,
            settings.key_preview_enabled,
            settings.long_press_delay_ms,
            settings.keyboard_height_scale,
            settings.delete_speed,
            settings.english_mode,
            settings.backspace_gesture_mode,
            settings.keyboard_height_dp,
            settings.candidate_bar_height_dp,
            settings.swipe_threshold_dp,
            settings.key_sound_enabled,
            settings.key_sound_volume,
            settings.key_hint_visible,
            settings.mnemonic_hints_enabled,
            settings.flick_keys_enabled,
            settings.number_row_enabled,
            settings.candidate_font_scale,
            settings.double_space_period_enabled,
            settings.embedded_composition,
            settings.symbol_auto_return,
            settings.phrases,
            settings.clipboard_history_enabled,
            settings.clipboard_history_limit,
            settings.clipboard_suggestion_enabled,
            settings.clipboard_suggestion_timeout_sec,
            settings.clipboard_return_after_paste,
            settings.clipboard_hide_sensitive,
            settings.floating_portrait_enabled,
            settings.floating_portrait_scale,
            settings.floating_landscape_enabled,
            settings.floating_landscape_scale,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

pub fn get_schemas() -> Result<SchemaListDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::get_schemas(runtime::state()?.host.clone())
            .map_err(|error| error.to_string())?,
    )
}

pub fn get_rime_sync_settings() -> Result<RimeSyncSettingsDto, String> {
    #[cfg(any(target_os = "macos", target_os = "windows", target_os = "linux"))]
    {
        let state = runtime::state()?;
        let root = state.host.user_root()?;
        return runtime::dto(keytao_app_core::rime_sync::ensure_and_read_ui_settings(
            &state.core,
            &root,
        )?);
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
    Err("Rime user data sync is only available on desktop".into())
}

pub async fn save_rime_sync_settings(
    installation_id: String,
    sync_dir: String,
) -> Result<RimeSyncSettingsDto, String> {
    #[cfg(any(target_os = "macos", target_os = "windows", target_os = "linux"))]
    {
        use keytao_app_core::rime_sync;

        let state = runtime::state()?;
        let _guard = state.install_lock.lock().await;
        let root = state.host.user_root()?;
        // An ID-only update must work even when the saved directory is unavailable.
        if !sync_dir.is_empty()
            && !rime_sync::read_settings(&root).is_ok_and(|saved| saved.sync_dir == sync_dir)
        {
            rime_sync::validate_user_sync_dir(std::path::Path::new(&sync_dir))?;
        }
        let saved = rime_sync::save_settings(&root, &installation_id, &sync_dir)?;
        if let Err(error) =
            rime_sync::sync_active_runtime_installation_id(&root, &saved.installation_id)
        {
            eprintln!("KeyTao: could not propagate installation_id to active isolated runtime: {error}");
        }
        runtime::dto(rime_sync::read_ui_settings(&root)?)
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
    {
        let _ = (installation_id, sync_dir);
        Err("Rime user data sync is only available on desktop".into())
    }
}

pub fn new_rime_installation_id() -> Result<String, String> {
    keytao_app_core::rime_sync::new_installation_id()
}

pub async fn sync_rime_user_data() -> Result<(), String> {
    #[cfg(any(target_os = "macos", target_os = "windows", target_os = "linux"))]
    {
        let state = runtime::state()?;
        let _guard = state.install_lock.lock().await;
        let root = state.host.user_root()?;
        keytao_app_core::rime_sync::ensure_installation(&state.core, &root)
            .map_err(|error| error.to_string())?;
        keytao_app_core::rime_sync::sync_user_data(state.host.clone()).await
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
    Err("Rime user data sync is only available on desktop".into())
}

pub fn select_schema(schema_id: String) -> Result<(), String> {
    keytao_app_core::ime_settings::select_schema(runtime::state()?.host.clone(), &schema_id)
        .map_err(|error| error.to_string())
}

pub fn get_schema_switches() -> Result<Vec<SchemaSwitchDto>, String> {
    keytao_app_core::ime_settings::get_schema_switches(runtime::state()?.host.clone())
        .map(|switches| switches.into_iter().map(Into::into).collect())
        .map_err(|error| error.to_string())
}

pub fn set_schema_switch(
    schema_id: String,
    name: String,
    value: u32,
) -> Result<Vec<SchemaSwitchDto>, String> {
    keytao_app_core::ime_settings::set_schema_switch(
        runtime::state()?.host.clone(),
        &schema_id,
        &name,
        value as usize,
    )
    .map(|switches| switches.into_iter().map(Into::into).collect())
    .map_err(|error| error.to_string())
}

pub(crate) fn theme_library_host() -> Result<crate::host::BridgeHost, String> {
    let state = runtime::state()?;
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    state.host.require_default_theme_root()?;
    Ok(state.host.clone())
}

pub fn get_theme_library() -> Result<Vec<ThemeSummaryDto>, String> {
    runtime::dto(keytao_app_core::theme_library::get_theme_library(
        theme_library_host()?,
    )?)
}

pub fn get_theme_editor() -> Result<String, String> {
    keytao_app_core::theme_library::get_theme_editor(theme_library_host()?)
}

fn user_fonts_dir() -> Option<std::path::PathBuf> {
    runtime::state()
        .ok()
        .and_then(|state| keytao_app_core::user_fonts::fonts_dir_for_host(&state.host).ok())
}

pub async fn list_system_font_families() -> Result<Vec<SystemFontFamilyDto>, String> {
    let fonts_dir = user_fonts_dir();
    tokio::task::spawn_blocking(move || {
        keytao_app_core::system_fonts::list_system_font_families_in(fonts_dir.as_deref()).map(
            |families| {
                families
                    .into_iter()
                    .map(|font| SystemFontFamilyDto {
                        family: font.family,
                        display_name: font.display_name,
                        weights: font.weights,
                        imported: font.imported,
                    })
                    .collect()
            },
        )
    })
    .await
    .map_err(|error| error.to_string())?
}

pub async fn system_font_path(family: String) -> Result<Option<String>, String> {
    let fonts_dir = user_fonts_dir();
    tokio::task::spawn_blocking(move || {
        keytao_app_core::system_fonts::system_font_path_in(fonts_dir.as_deref(), &family)
    })
    .await
    .map_err(|error| error.to_string())
}

pub async fn load_system_font_bytes(
    family: String,
    receive: impl Fn(Vec<u8>) -> DartFnFuture<()> + Send + Sync,
) -> Result<(), String> {
    let fonts_dir = user_fonts_dir();
    let bytes = tokio::task::spawn_blocking(move || {
        keytao_app_core::system_fonts::load_system_font_bytes_in(fonts_dir.as_deref(), family)
    })
    .await
    .map_err(|error| error.to_string())??;
    receive(bytes).await;
    Ok(())
}

pub async fn import_fonts(paths: Vec<String>) -> Result<FontImportResultDto, String> {
    let host = runtime::state()?.host.clone();
    let paths: Vec<std::path::PathBuf> = paths.into_iter().map(std::path::PathBuf::from).collect();
    tokio::task::spawn_blocking(move || {
        keytao_app_core::user_fonts::import_fonts(&host, &paths).map(|result| {
            FontImportResultDto {
                imported: result.imported,
                failed: result
                    .failed
                    .into_iter()
                    .map(|failure| FontImportFailureDto {
                        file_name: failure.file_name,
                        reason: failure.reason,
                    })
                    .collect(),
            }
        })
    })
    .await
    .map_err(|error| error.to_string())?
}

pub async fn delete_imported_font(family: String) -> Result<(), String> {
    let host = runtime::state()?.host.clone();
    tokio::task::spawn_blocking(move || {
        keytao_app_core::user_fonts::delete_imported_font(&host, &family)
    })
    .await
    .map_err(|error| error.to_string())?
}

pub fn update_theme_editor(
    target: String,
    path: String,
    value_json: Option<String>,
) -> Result<String, String> {
    keytao_app_core::theme_library::update_theme_editor(
        theme_library_host()?,
        &target,
        &path,
        value_json.as_deref(),
    )
}

pub fn set_theme_editor_color_scheme(color_scheme: Option<UiColorSchemeDto>) -> Result<String, String> {
    keytao_app_core::theme_library::set_theme_editor_color_scheme(
        theme_library_host()?,
        color_scheme.map(|color_scheme| match color_scheme {
            UiColorSchemeDto::Auto => keytao_theme::UiColorScheme::Auto,
            UiColorSchemeDto::Light => keytao_theme::UiColorScheme::Light,
            UiColorSchemeDto::Dark => keytao_theme::UiColorScheme::Dark,
        }),
    )
}

#[flutter_rust_bridge::frb(sync)]
pub fn resolve_theme_editor_preview(source_json: String, dark: bool) -> Result<String, String> {
    keytao_theme::editor::resolve_theme_editor_preview(&source_json, dark)
}

pub fn apply_theme(id: String) -> Result<(), String> {
    keytao_app_core::theme_library::apply_theme(theme_library_host()?, &id)
}

pub fn get_theme_adjustments() -> Result<ThemeAdjustmentsDto, String> {
    runtime::dto(keytao_app_core::theme_library::get_theme_adjustments(
        theme_library_host()?,
    )?)
}

pub fn clear_theme_adjustments(id: String) -> Result<(), String> {
    keytao_app_core::theme_library::clear_theme_adjustments(theme_library_host()?, &id)
}

pub fn set_theme_adjustment(
    key: String,
    value_json: Option<String>,
) -> Result<ThemeAdjustmentsDto, String> {
    runtime::dto(keytao_app_core::theme_library::set_theme_adjustment(
        theme_library_host()?,
        &key,
        value_json.as_deref(),
    )?)
}

pub fn apply_synced_theme(
    theme_id: Option<String>,
    adjustments_json: Option<String>,
) -> Result<bool, String> {
    keytao_app_core::theme_library::apply_synced_theme(
        theme_library_host()?,
        theme_id.as_deref(),
        adjustments_json.as_deref(),
    )
}

pub fn duplicate_theme(id: String) -> Result<String, String> {
    keytao_app_core::theme_library::duplicate_theme(theme_library_host()?, &id)
}

pub fn rename_theme(id: String, name: String) -> Result<(), String> {
    keytao_app_core::theme_library::rename_theme(theme_library_host()?, &id, &name)
}

pub fn delete_theme(id: String) -> Result<(), String> {
    keytao_app_core::theme_library::delete_theme(theme_library_host()?, &id)
}

pub fn export_theme(id: String) -> Result<ThemeExportDto, String> {
    runtime::dto(keytao_app_core::theme_library::export_theme(
        theme_library_host()?,
        &id,
    )?)
}

pub fn preview_theme_import(text: String) -> Result<ThemeImportPreviewDto, String> {
    runtime::dto(keytao_app_core::theme_library::preview_theme_import(
        theme_library_host()?,
        &text,
    )?)
}

pub fn import_theme(text: String, overwrite: bool) -> Result<ThemeImportResultDto, String> {
    runtime::dto(keytao_app_core::theme_library::import_theme(
        theme_library_host()?,
        &text,
        overwrite,
    )?)
}

pub fn get_keyboard_library() -> Result<Vec<KeyboardSummaryDto>, String> {
    runtime::dto(keytao_app_core::keyboard_library::get_keyboard_library(
        theme_library_host()?,
    )?)
}

pub fn get_active_keyboard_status() -> Result<ActiveKeyboardStatusDto, String> {
    runtime::dto(
        keytao_app_core::keyboard_library::get_active_keyboard_status(theme_library_host()?)?,
    )
}

pub fn apply_keyboard(id: String) -> Result<KeyboardSummaryDto, String> {
    runtime::dto(keytao_app_core::keyboard_library::apply_keyboard(
        theme_library_host()?,
        &id,
    )?)
}

pub fn apply_synced_keyboard(id: String) -> Result<bool, String> {
    keytao_app_core::keyboard_library::apply_synced_keyboard(theme_library_host()?, &id)
}

pub fn delete_keyboard(id: String) -> Result<(), String> {
    keytao_app_core::keyboard_library::delete_keyboard(theme_library_host()?, &id)
}

pub fn export_keyboard(id: String) -> Result<KeyboardExportDto, String> {
    runtime::dto(keytao_app_core::keyboard_library::export_keyboard(
        theme_library_host()?,
        &id,
    )?)
}

pub fn preview_keyboard_import(text: String) -> Result<KeyboardImportPreviewDto, String> {
    runtime::dto(keytao_app_core::keyboard_library::preview_keyboard_import(
        theme_library_host()?,
        &text,
    )?)
}

pub fn import_keyboard(text: String, overwrite: bool) -> Result<KeyboardImportResultDto, String> {
    runtime::dto(keytao_app_core::keyboard_library::import_keyboard(
        theme_library_host()?,
        &text,
        overwrite,
    )?)
}

pub fn get_recommended_keyboard_for_schema(
    schema_id: String,
) -> Result<Option<KeyboardSummaryDto>, String> {
    runtime::dto(
        keytao_app_core::keyboard_library::recommended_keyboard_for_schema(
            theme_library_host()?,
            &schema_id,
        )?,
    )
}

pub fn get_keyboard_document(id: String) -> Result<KeyboardDocumentDto, String> {
    runtime::dto(keytao_app_core::keyboard_library::get_keyboard_document(
        theme_library_host()?,
        &id,
    )?)
}

pub fn save_keyboard_document(
    id: String,
    layout_json: String,
    apply: bool,
) -> Result<KeyboardSummaryDto, String> {
    runtime::dto(keytao_app_core::keyboard_library::save_keyboard_document(
        theme_library_host()?,
        &id,
        &layout_json,
        apply,
    )?)
}

pub fn duplicate_keyboard(
    id: String,
    new_name: Option<String>,
) -> Result<KeyboardSummaryDto, String> {
    runtime::dto(keytao_app_core::keyboard_library::duplicate_keyboard(
        theme_library_host()?,
        &id,
        new_name.as_deref(),
    )?)
}

pub fn rename_keyboard(id: String, new_name: String) -> Result<KeyboardSummaryDto, String> {
    runtime::dto(keytao_app_core::keyboard_library::rename_keyboard(
        theme_library_host()?,
        &id,
        &new_name,
    )?)
}

pub fn add_keyboard_variant(
    source_id: String,
    name: String,
    main_variant_name: Option<String>,
    apply: bool,
) -> Result<KeyboardVariantEditResultDto, String> {
    runtime::dto(keytao_app_core::keyboard_library::add_keyboard_variant(
        theme_library_host()?,
        &source_id,
        &name,
        main_variant_name.as_deref(),
        apply,
    )?)
}

pub fn rename_keyboard_variant(
    id: String,
    new_name: String,
) -> Result<KeyboardVariantEditResultDto, String> {
    runtime::dto(
        keytao_app_core::keyboard_library::rename_keyboard_variant(
            theme_library_host()?,
            &id,
            &new_name,
        )?,
    )
}

pub fn delete_keyboard_variant(id: String) -> Result<KeyboardVariantEditResultDto, String> {
    runtime::dto(
        keytao_app_core::keyboard_library::delete_keyboard_variant(theme_library_host()?, &id)?,
    )
}

pub fn get_ime_ui_settings() -> Result<ImeUiSettingsDto, String> {
    let state = runtime::state()?;
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    state.host.require_default_theme_root()?;
    runtime::dto(
        keytao_app_core::ime_settings::get_ime_ui_settings(
            #[cfg(any(target_os = "android", target_os = "ios"))]
            state.host.clone(),
        )
        .map_err(|error| error.to_string())?,
    )
}

/// Resolve the candidate preview using pending controls, without initializing Core.
#[flutter_rust_bridge::frb(sync)]
pub fn resolve_candidate_panel_preview(
    color_scheme: UiColorSchemeDto,
    accent_color: String,
    font_size: f32,
    system_dark: bool,
    corner_radius: Option<f32>,
    background_color: String,
) -> Result<String, String> {
    let user_theme_path = runtime::state()
        .and_then(|state| state.host.user_root())
        .ok()
        .map(|root| root.join("theme.yaml"))
        .or_else(keytao_theme::default_user_theme_path);
    resolve_candidate_panel_preview_in(
        user_theme_path.as_deref(),
        color_scheme,
        &accent_color,
        font_size,
        system_dark,
        corner_radius,
        &background_color,
    )
}

fn resolve_candidate_panel_preview_in(
    user_theme_path: Option<&std::path::Path>,
    color_scheme: UiColorSchemeDto,
    accent_color: &str,
    font_size: f32,
    system_dark: bool,
    corner_radius: Option<f32>,
    background_color: &str,
) -> Result<String, String> {
    let theme = keytao_theme::resolve_candidate_panel_preview_from_paths(
        keytao_theme::default_bundled_theme_path().as_deref(),
        user_theme_path,
        if system_dark {
            keytao_theme::EffectiveColorScheme::Dark
        } else {
            keytao_theme::EffectiveColorScheme::Light
        },
        match color_scheme {
            UiColorSchemeDto::Auto => keytao_theme::UiColorScheme::Auto,
            UiColorSchemeDto::Light => keytao_theme::UiColorScheme::Light,
            UiColorSchemeDto::Dark => keytao_theme::UiColorScheme::Dark,
        },
        accent_color,
        font_size,
        corner_radius,
        background_color,
    )?;
    keytao_theme::resolved_renderer_theme_json(&theme).map_err(|error| error.to_string())
}

pub fn set_ime_ui_settings(
    color_scheme: UiColorSchemeDto,
    orientation: PanelOrientationDto,
    accent_color: Option<String>,
    font_size: f32,
    corner_radius: Option<f32>,
    background_color: String,
    changed_fields: Option<u8>,
) -> Result<ImeUiSettingsDto, String> {
    let state = runtime::state()?;
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    state.host.require_default_theme_root()?;
    runtime::dto(
        keytao_app_core::ime_settings::set_ime_ui_settings(
            #[cfg(any(target_os = "android", target_os = "ios"))]
            state.host.clone(),
            runtime::dto(color_scheme)?,
            runtime::dto(orientation)?,
            accent_color,
            font_size,
            corner_radius,
            background_color,
            changed_fields,
        )
        .map_err(|error| error.to_string())?,
    )
}

pub fn set_ime_embedded_composition(embedded: bool) -> Result<ImeUiSettingsDto, String> {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        runtime::state()?.host.require_default_theme_root()?;
        runtime::dto(
            keytao_app_core::ime_settings::set_ime_embedded_composition(embedded)
                .map_err(|error| error.to_string())?,
        )
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        let _ = embedded;
        Err("Embedded composition settings are desktop only".into())
    }
}

pub fn set_ime_hide_candidate_panel(hide: bool) -> Result<ImeUiSettingsDto, String> {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        runtime::state()?.host.require_default_theme_root()?;
        runtime::dto(
            keytao_app_core::ime_settings::set_ime_hide_candidate_panel(hide)
                .map_err(|error| error.to_string())?,
        )
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        let _ = hide;
        Err("Candidate panel visibility settings are desktop only".into())
    }
}

pub fn set_ime_show_tray_mode_indicator(show: bool) -> Result<ImeUiSettingsDto, String> {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        runtime::state()?.host.require_default_theme_root()?;
        runtime::dto(
            keytao_app_core::ime_settings::set_ime_show_tray_mode_indicator(show)
                .map_err(|error| error.to_string())?,
        )
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        let _ = show;
        Err("Tray mode indicator settings are desktop only".into())
    }
}

pub fn set_ime_candidate_panel_max_width(max_width: Option<f32>) -> Result<ImeUiSettingsDto, String> {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        runtime::state()?.host.require_default_theme_root()?;
        runtime::dto(
            keytao_app_core::ime_settings::set_ime_candidate_panel_max_width(max_width)
                .map_err(|error| error.to_string())?,
        )
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        let _ = max_width;
        Err("Candidate panel max width settings are desktop only".into())
    }
}

pub fn get_desktop_english_mode() -> Result<EnglishModeDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::get_desktop_english_mode(runtime::state()?.host.clone())
            .map_err(|error| error.to_string())?,
    )
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DesktopEnglishSwitchKeyDto {
    pub key: String,
    pub schema_keys: Vec<String>,
}

pub fn get_desktop_english_switch_key() -> Result<DesktopEnglishSwitchKeyDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::get_desktop_english_switch_key(
            runtime::state()?.host.clone(),
        )
        .map_err(|error| error.to_string())?,
    )
}

pub async fn set_desktop_english_switch_key(
    key: String,
) -> Result<DesktopEnglishSwitchKeyDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::set_desktop_english_switch_key(
            runtime::state()?.host.clone(),
            key,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DesktopSwitcherHotkeyDto {
    pub key: String,
    pub schema_keys: Vec<String>,
}

pub fn get_desktop_switcher_hotkey() -> Result<DesktopSwitcherHotkeyDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::get_desktop_switcher_hotkey(
            runtime::state()?.host.clone(),
        )
        .map_err(|error| error.to_string())?,
    )
}

pub async fn set_desktop_switcher_hotkey(
    key: String,
) -> Result<DesktopSwitcherHotkeyDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::set_desktop_switcher_hotkey(
            runtime::state()?.host.clone(),
            key,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DesktopAiShortcutsDto {
    pub assistant: String,
    pub live_translate: String,
    pub live_polish: String,
}

pub fn get_desktop_ai_shortcuts() -> Result<DesktopAiShortcutsDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::get_desktop_ai_shortcuts(
            runtime::state()?.host.clone(),
        )
        .map_err(|error| error.to_string())?,
    )
}

pub async fn set_desktop_ai_shortcut(
    action: String,
    key: String,
) -> Result<DesktopAiShortcutsDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::set_desktop_ai_shortcut(
            runtime::state()?.host.clone(),
            action,
            key,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DesktopVoiceSettingsDto {
    pub hotkey: String,
    pub engine: String,
}

pub fn get_desktop_voice_settings() -> Result<DesktopVoiceSettingsDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::get_desktop_voice_settings(
            runtime::state()?.host.clone(),
        )
        .map_err(|error| error.to_string())?,
    )
}

pub async fn set_desktop_voice_hotkey(key: String) -> Result<DesktopVoiceSettingsDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::set_desktop_voice_hotkey(
            runtime::state()?.host.clone(),
            key,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

pub async fn set_desktop_voice_engine(engine: String) -> Result<DesktopVoiceSettingsDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::set_desktop_voice_engine(
            runtime::state()?.host.clone(),
            engine,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

pub fn get_voice_engine() -> Result<String, String> {
    keytao_app_core::ime_settings::get_voice_engine(runtime::state()?.host.clone())
        .map_err(|error| error.to_string())
}

pub async fn set_voice_engine(engine: String) -> Result<String, String> {
    keytao_app_core::ime_settings::set_voice_engine(runtime::state()?.host.clone(), engine)
        .await
        .map_err(|error| error.to_string())
}

pub fn get_candidate_page_size() -> Result<Option<u8>, String> {
    Ok(keytao_app_core::ime_settings::read_candidate_page_size(
        &runtime::state()?.host.user_root()?,
    ))
}

pub fn get_cloud_prediction_settings() -> Result<CloudPredictionSettingsDto, String> {
    runtime::dto(keytao_app_core::ime_settings::get_cloud_prediction_settings(
        runtime::state()?.host.clone(),
    )?)
}

pub async fn set_cloud_prediction_settings(
    settings: CloudPredictionSettingsDto,
) -> Result<CloudPredictionSettingsDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    runtime::dto(keytao_app_core::ime_settings::set_cloud_prediction_settings(
        state.host.clone(),
        runtime::dto(settings)?,
    )?)
}

pub fn get_input_memory_state() -> Result<InputMemoryStateDto, String> {
    let state = runtime::state()?;
    runtime::dto(keytao_app_core::input_memory::get_input_memory_state(
        &state.core,
        state.host.clone(),
    )?)
}

pub async fn set_input_memory_enabled(enabled: bool) -> Result<InputMemoryStateDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    runtime::dto(
        keytao_app_core::input_memory::set_input_memory_enabled(
            &state.core,
            state.host.clone(),
            enabled,
        )
        .await?,
    )
}

pub async fn answer_cloud_consent(allow: bool) -> Result<InputMemoryStateDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::input_memory::answer_cloud_consent(
            &state.core,
            state.host.clone(),
            allow,
        )
        .await?,
    )
}

pub async fn sync_input_memory(force: bool) -> Result<InputMemoryStateDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::input_memory::sync_input_memory(
            &state.core,
            state.host.clone(),
            force,
        )
        .await?,
    )
}

pub async fn clear_input_memory() -> Result<InputMemoryStateDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::input_memory::clear_input_memory(&state.core, state.host.clone()).await?,
    )
}

pub fn dismiss_input_memory_reminder(step: u32) -> Result<InputMemoryStateDto, String> {
    let state = runtime::state()?;
    runtime::dto(keytao_app_core::input_memory::dismiss_input_memory_reminder(
        &state.core,
        state.host.clone(),
        step,
    )?)
}

pub async fn preview_candidates(size: Option<u8>) -> Result<String, String> {
    let state = runtime::state()?;
    #[cfg(not(target_os = "macos"))]
    let _guard = state.install_lock.lock().await;
    let preview = keytao_app_core::deploy::preview_candidates(
        &state.core,
        state.host.clone(),
        size,
        #[cfg(target_os = "macos")]
        &state.install_lock,
    )
    .await?;
    serde_json::to_string(&preview).map_err(|error| error.to_string())
}

pub async fn set_candidate_page_size(size: Option<u8>) -> Result<Option<u8>, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let root = state.host.user_root()?;
    let updated = keytao_app_core::ime_settings::set_candidate_page_size(&root, size)?;
    if keytao_core::engine_choice::read(
        &root,
        keytao_core::engine_choice::active_package(&root).as_deref(),
    ) == keytao_core::engine_choice::PackageEngine::Libjd
    {
        state.host.write_reload_stamp(&root)?;
    }
    Ok(updated)
}

pub async fn set_desktop_english_mode(mode: EnglishModeDto) -> Result<EnglishModeDto, String> {
    runtime::dto(
        keytao_app_core::ime_settings::set_desktop_english_mode(
            runtime::state()?.host.clone(),
            runtime::dto(mode)?,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

#[derive(serde::Deserialize)]
pub struct AddonStatusDto {
    pub installed: bool,
    pub deployed: bool,
    pub version: String,
    pub variant: Option<String>,
    #[serde(default)]
    pub english_available: bool,
    pub latest_version: Option<String>,
}

pub fn addon_schema_status(id: String) -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::addon::addon_schema_status(&state.core, || state.host.user_root(), id)
            .map_err(|error| error.to_string())?,
    )
}

/// android_deploy invokes deployImeData and returns "" on success or error text on failure,
/// catching Dart exceptions. Do not re-enter bridge install/deploy calls from
/// the callback: the install lock is held. macOS ignores the callback and uses
/// the existing bridge deploy. InstallProgress continues through core_events.
pub async fn addon_schema_install(
    id: String,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::addon::addon_schema_install(&state.core, id, &host)
            .await
            .map_err(|error| error.to_string())?,
    )
}

/// Uses the same per-call deploy contract as addon_schema_install.
/// Core owns schema removal, English-mode reset and progress events.
pub async fn addon_schema_uninstall(
    id: String,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::addon::addon_schema_uninstall(&state.core, id, &host)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub fn wanxiang_status() -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::wanxiang::wanxiang_status(&state.core, &state.host.user_root()?)
            .map_err(|error| error.to_string())?,
    )
}

#[derive(serde::Deserialize)]
#[flutter_rust_bridge::frb]
pub struct WanxiangGrammarStatusDto {
    pub available: bool,
    pub installed: bool,
    pub damaged: Option<bool>,
    pub version: String,
    pub size: u64,
    #[serde(default)]
    pub enabled_packages: Vec<String>,
}

pub fn wanxiang_grammar_status() -> Result<WanxiangGrammarStatusDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::wanxiang::grammar_status_for(&state.core, &state.host.user_root()?)
            .map_err(|error| error.to_string())?,
    )
}

pub fn cancel_wanxiang_grammar_download() -> Result<(), String> {
    cancel_scheme_download()
}

/// Uses the add-on deploy contract and holds the install lock through rollback.
pub async fn manage_wanxiang_grammar(
    installed: bool,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<WanxiangGrammarStatusDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::wanxiang::manage_grammar(&state.core, installed, &host)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub async fn set_package_wanxiang_grammar(
    package_key: String,
    enabled: bool,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<WanxiangGrammarStatusDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::wanxiang::set_package_wanxiang_grammar(
            &state.core,
            &package_key,
            enabled,
            &host,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

#[derive(serde::Deserialize)]
#[flutter_rust_bridge::frb]
pub struct GrammarModelParameterDto {
    pub key: String,
    pub label: String,
    pub description: String,
    pub min: i32,
    pub max: i32,
    pub default_value: i32,
}

#[derive(serde::Deserialize)]
#[flutter_rust_bridge::frb]
pub struct GrammarModelItemDto {
    pub id: String,
    pub name: String,
    pub short_name: String,
    pub description: String,
    pub repo_url: String,
    pub installed: bool,
    pub damaged: Option<bool>,
    pub version: String,
    pub size: u64,
    pub parameters: Option<Vec<GrammarModelParameterDto>>,
}

#[derive(serde::Deserialize)]
#[flutter_rust_bridge::frb]
pub struct GrammarModelsOverviewDto {
    pub available: bool,
    pub models: Vec<GrammarModelItemDto>,
    pub package_models: std::collections::HashMap<String, String>,
    pub reranker_packages: Option<Vec<String>>,
    pub schema_models: Option<std::collections::HashMap<String, std::collections::HashMap<String, String>>>,
    pub schema_model_parameters: Option<std::collections::HashMap<String, std::collections::HashMap<String, std::collections::HashMap<String, std::collections::HashMap<String, i32>>>>>,
    pub reranker_schemas: Option<std::collections::HashMap<String, Vec<String>>>,
    pub reranker_models: Option<std::collections::HashMap<String, std::collections::HashMap<String, String>>>,
    pub migration_errors: Option<Vec<String>>,
}

pub async fn grammar_models_status(
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<GrammarModelsOverviewDto, String> {
    let state = runtime::state()?;
    let root = state.host.user_root()?;
    let core = state.core.clone();
    let read_root = root.clone();
    let (overview, has_pending) = tokio::task::spawn_blocking(move || {
        let overview = keytao_app_core::grammar_models::status(&core, &read_root)?;
        let pending =
            keytao_app_core::grammar_models::has_pending_model_deployments(&read_root)?;
        Ok::<_, keytao_app_core::CoreError>((overview, pending))
    })
    .await
    .map_err(|error| error.to_string())?
    .map_err(|error| error.to_string())?;
    if !has_pending {
        return runtime::dto(overview);
    }
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::grammar_models::refresh_schema_model_status(&state.core, &root, &host)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub async fn manage_grammar_model(
    model_id: String,
    installed: bool,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<GrammarModelsOverviewDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::grammar_models::manage_model(&state.core, &model_id, installed, &host)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub async fn set_package_reranker(
    package_key: String,
    schema_id: Option<String>,
    model_id: Option<String>,
    enabled: bool,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<GrammarModelsOverviewDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    use keytao_app_core::grammar_models;
    let result = grammar_models::set_reranker_model(
        &state.core, &package_key, schema_id.as_deref(),
        model_id.as_deref().unwrap_or(grammar_models::RERANKER_ID), enabled, &host,
    ).await;
    runtime::dto(result.map_err(|error| error.to_string())?)
}

pub async fn set_package_grammar_model(
    package_key: String,
    schema_id: Option<String>,
    model_id: Option<String>,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<GrammarModelsOverviewDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    use keytao_app_core::grammar_models;
    let result = match schema_id {
        Some(id) => grammar_models::set_schema_model(&state.core, &package_key, &id, model_id.as_deref(), &host).await,
        None => grammar_models::set_package_model(&state.core, &package_key, model_id.as_deref(), &host).await,
    };
    runtime::dto(result.map_err(|error| error.to_string())?)
}

pub async fn set_schema_model_parameters(
    package_key: String,
    schema_id: String,
    model_id: String,
    parameters: std::collections::HashMap<String, i32>,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<GrammarModelsOverviewDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::grammar_models::set_schema_model_parameters(
            &state.core, &package_key, &schema_id, &model_id, parameters.into_iter().collect(), &host,
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

#[flutter_rust_bridge::frb]
pub struct SpeechModelStatusDto {
    pub id: String,
    pub kind: String,
    pub installed: bool,
    pub done: u64,
    pub total: u64,
    pub version: Option<String>,
    pub size: Option<u64>,
    pub installed_version: Option<String>,
    pub installed_size: Option<u64>,
    pub available_version: Option<String>,
    pub available_size: Option<u64>,
    pub model_path: Option<String>,
}

fn speech_model_status_dto(
    status: keytao_app_core::speech_models::SpeechModelStatus,
) -> SpeechModelStatusDto {
    use keytao_app_core::speech_models::SpeechModelState;
    let (kind, done, total, version, size) = match status.state {
        SpeechModelState::None => ("none".into(), 0, 0, None, None),
        SpeechModelState::Downloading { done, total } => {
            ("downloading".into(), done, total, None, None)
        }
        SpeechModelState::Ready { version, size } => {
            ("ready".into(), 0, 0, Some(version), Some(size))
        }
        SpeechModelState::Update { version, size } => {
            ("update".into(), 0, 0, Some(version), Some(size))
        }
    };
    SpeechModelStatusDto {
        id: status.id,
        kind,
        installed: status.installed,
        done,
        total,
        version,
        size,
        installed_version: status.installed_version,
        installed_size: status.installed_size,
        available_version: status.available_version,
        available_size: status.available_size,
        model_path: status.model_path,
    }
}

pub async fn speech_model_status(check_remote: bool) -> Result<SpeechModelStatusDto, String> {
    let state = runtime::state()?;
    let user_root = state.host.user_root().ok();
    keytao_app_core::speech_models::status(&state.core, user_root.as_deref(), check_remote)
        .await
        .map(speech_model_status_dto)
        .map_err(|error| error.to_string())
}

pub async fn download_speech_model() -> Result<SpeechModelStatusDto, String> {
    let state = runtime::state()?;
    let user_root = state.host.user_root().ok();
    keytao_app_core::speech_models::download(&state.core, user_root.as_deref())
        .await
        .map(speech_model_status_dto)
        .map_err(|error| error.to_string())
}

pub fn cancel_speech_model_download() -> Result<(), String> {
    let state = runtime::state()?;
    keytao_app_core::speech_models::cancel(&state.core);
    Ok(())
}

pub async fn delete_speech_model() -> Result<SpeechModelStatusDto, String> {
    let state = runtime::state()?;
    let user_root = state.host.user_root().ok();
    keytao_app_core::speech_models::delete(&state.core, user_root.as_deref())
        .await
        .map(speech_model_status_dto)
        .map_err(|error| error.to_string())
}

#[flutter_rust_bridge::frb]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HandwritingModelStatusDto {
    pub state: String,
    pub id: String,
    pub file_name: String,
    pub size: u64,
    pub done: u64,
    pub total: u64,
    pub path: Option<String>,
    pub error: Option<String>,
}

fn handwriting_model_status_dto(
    status: keytao_app_core::handwriting_model::HandwritingModelStatus,
) -> HandwritingModelStatusDto {
    HandwritingModelStatusDto {
        state: status.state,
        id: status.id,
        file_name: status.file_name,
        size: status.size,
        done: status.done,
        total: status.total,
        path: status.path,
        error: status.error,
    }
}

pub fn handwriting_model_status() -> Result<HandwritingModelStatusDto, String> {
    let state = runtime::state()?;
    let user_root = state.host.user_root().ok();
    Ok(handwriting_model_status_dto(
        keytao_app_core::handwriting_model::status(&state.core, user_root.as_deref()),
    ))
}

pub async fn download_handwriting_model() -> Result<HandwritingModelStatusDto, String> {
    let state = runtime::state()?;
    let user_root = state.host.user_root().ok();
    Ok(handwriting_model_status_dto(
        keytao_app_core::handwriting_model::download(&state.core, user_root.as_deref()).await,
    ))
}

pub fn cancel_handwriting_model_download() -> Result<(), String> {
    let state = runtime::state()?;
    let user_root = state.host.user_root().ok();
    keytao_app_core::handwriting_model::cancel(&state.core, user_root.as_deref());
    Ok(())
}

#[flutter_rust_bridge::frb]
pub struct TinyAsrLanguageDto {
    pub id: String,
    pub name: String,
    pub pack: String,
    pub enabled: bool,
    pub installed: bool,
    pub size: Option<u64>,
}

#[flutter_rust_bridge::frb]
pub struct TinyAsrDownloadDto {
    pub language: String,
    pub done: u64,
    pub total: u64,
}

#[flutter_rust_bridge::frb]
pub struct TinyAsrStatusDto {
    pub languages: Vec<TinyAsrLanguageDto>,
    pub traditional: bool,
    pub installed_size: u64,
    pub downloading: Option<TinyAsrDownloadDto>,
    pub model_path: Option<String>,
    pub version: Option<String>,
}

fn tiny_asr_status_dto(status: keytao_app_core::tinyasr::TinyAsrStatus) -> TinyAsrStatusDto {
    TinyAsrStatusDto {
        languages: status
            .languages
            .into_iter()
            .map(|lang| TinyAsrLanguageDto {
                id: lang.id,
                name: lang.name,
                pack: lang.pack,
                enabled: lang.enabled,
                installed: lang.installed,
                size: lang.size,
            })
            .collect(),
        traditional: status.traditional,
        installed_size: status.installed_size,
        downloading: status.downloading.map(|d| TinyAsrDownloadDto {
            language: d.language,
            done: d.done,
            total: d.total,
        }),
        model_path: status.model_path,
        version: status.version,
    }
}

pub async fn tiny_asr_status(check_remote: bool) -> Result<TinyAsrStatusDto, String> {
    let state = runtime::state()?;
    let user_root = state.host.user_root().ok();
    keytao_app_core::tinyasr::status(&state.core, user_root.as_deref(), check_remote)
        .await
        .map(tiny_asr_status_dto)
        .map_err(|error| error.to_string())
}

pub async fn set_tiny_asr_language(id: String, enabled: bool) -> Result<TinyAsrStatusDto, String> {
    let state = runtime::state()?;
    let user_root = state.host.user_root().ok();
    keytao_app_core::tinyasr::set_language(&state.core, user_root.as_deref(), id, enabled)
        .await
        .map(tiny_asr_status_dto)
        .map_err(|error| error.to_string())
}

pub async fn set_tiny_asr_traditional(traditional: bool) -> Result<TinyAsrStatusDto, String> {
    let state = runtime::state()?;
    let user_root = state.host.user_root().ok();
    keytao_app_core::tinyasr::set_traditional(&state.core, user_root.as_deref(), traditional)
        .await
        .map(tiny_asr_status_dto)
        .map_err(|error| error.to_string())
}

pub async fn delete_tiny_asr_pack(pack: String) -> Result<TinyAsrStatusDto, String> {
    let state = runtime::state()?;
    let user_root = state.host.user_root().ok();
    keytao_app_core::tinyasr::delete_pack(&state.core, user_root.as_deref(), pack)
        .await
        .map(tiny_asr_status_dto)
        .map_err(|error| error.to_string())
}

pub fn rime_ice_status() -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::rime_ice::rime_ice_status(&state.core, &state.host.user_root()?)
            .map_err(|error| error.to_string())?,
    )
}

pub fn rime_mint_status() -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::rime_mint::rime_mint_status(&state.core, &state.host.user_root()?)
            .map_err(|error| error.to_string())?,
    )
}

pub fn rime_frost_status() -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::rime_frost::rime_frost_status(&state.core, &state.host.user_root()?)
            .map_err(|error| error.to_string())?,
    )
}

pub fn rime_lssp_status() -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::rime_lssp::rime_lssp_status(&state.core, &state.host.user_root()?)
            .map_err(|error| error.to_string())?,
    )
}

pub fn kagiroi_status() -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::language_addons::kagiroi_status(&state.core, &state.host.user_root()?)
            .map_err(|error| error.to_string())?,
    )
}

pub fn jaroomaji_status() -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::language_addons::jaroomaji_status(&state.core, &state.host.user_root()?)
            .map_err(|error| error.to_string())?,
    )
}

pub fn bopomofo_status() -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::language_addons::bopomofo_status(&state.core, &state.host.user_root()?)
            .map_err(|error| error.to_string())?,
    )
}

fn addon_status_by_id(id: &str) -> Result<AddonStatusDto, String> {
    match id {
        "easy_en" => addon_schema_status(id.to_owned()),
        "wanxiang" => wanxiang_status(),
        "rime_ice" => rime_ice_status(),
        "rime_mint" => rime_mint_status(),
        "rime_frost" => rime_frost_status(),
        "triple_pinyin_lssp" => rime_lssp_status(),
        "kagiroi" => kagiroi_status(),
        "jaroomaji" => jaroomaji_status(),
        "bopomofo" => bopomofo_status(),
        _ => Err(format!("Unsupported add-on: {id}")),
    }
}

pub async fn check_addon_update(id: String) -> Result<AddonStatusDto, String> {
    let mut status = addon_status_by_id(&id)?;
    let latest = keytao_app_core::packages::latest_addon_version(&id, &status.version).await?;
    status.latest_version = Some(latest);
    Ok(status)
}

/// Uses addon_schema_install's deploy contract. Core keeps its receipt/rollback
/// flow unchanged and may call android_deploy again after restoring files.
/// The install lock covers the whole operation, including rollback/deployment.
pub async fn manage_wanxiang(
    installed: bool,
    variant: String,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::wanxiang::manage_wanxiang(&state.core, installed, variant, &host)
            .await
            .map_err(|error| error.to_string())?,
    )
}

/// Uses addon_schema_install's deploy contract and holds the install lock through rollback.
pub async fn manage_rime_ice(
    installed: bool,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::rime_ice::manage_rime_ice(&state.core, installed, &host)
            .await
            .map_err(|error| error.to_string())?,
    )
}

/// Uses addon_schema_install's deploy contract and holds the install lock through rollback.
pub async fn manage_rime_mint(
    installed: bool,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::rime_mint::manage_rime_mint(&state.core, installed, &host)
            .await
            .map_err(|error| error.to_string())?,
    )
}

/// Uses addon_schema_install's deploy contract and holds the install lock through rollback.
pub async fn manage_rime_frost(
    installed: bool,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::rime_frost::manage_rime_frost(&state.core, installed, &host)
            .await
            .map_err(|error| error.to_string())?,
    )
}

/// Holds the install lock through deployment and rollback.
pub async fn manage_rime_lssp(
    installed: bool,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::rime_lssp::manage_rime_lssp(&state.core, installed, &host)
            .await
            .map_err(|error| error.to_string())?,
    )
}

/// Holds the install lock through deployment and rollback.
pub async fn manage_kagiroi(
    installed: bool,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::language_addons::manage_kagiroi(&state.core, installed, &host)
            .await
            .map_err(|error| error.to_string())?,
    )
}

/// Holds the install lock through deployment and rollback.
pub async fn manage_jaroomaji(
    installed: bool,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::language_addons::manage_jaroomaji(&state.core, installed, &host)
            .await
            .map_err(|error| error.to_string())?,
    )
}

/// Holds the install lock through deployment and rollback.
pub async fn manage_bopomofo(
    installed: bool,
    android_deploy: impl Fn() -> DartFnFuture<String> + Send + Sync,
) -> Result<AddonStatusDto, String> {
    let state = runtime::state()?;
    let _guard = state.install_lock.lock().await;
    let host = InstallHost::new(state.host.clone(), android_deploy);
    runtime::dto(
        keytao_app_core::language_addons::manage_bopomofo(&state.core, installed, &host)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub fn macos_ime_status() -> Result<MacosImeStatusDto, String> {
    runtime::dto(keytao_app_core::ime_status::macos::macos_ime_status(
        &runtime::state()?.core,
    ))
}

pub async fn windows_ime_status() -> Result<WindowsImeStatusDto, String> {
    #[cfg(target_os = "windows")]
    {
        runtime::dto(
            keytao_app_core::ime_status::windows::windows_ime_status(
                runtime::state()?.core.clone(),
            )
            .await
            .map_err(|error| error.to_string())?,
        )
    }
    #[cfg(not(target_os = "windows"))]
    Err("Windows IME is only available on Windows".into())
}

pub async fn windows_ime_ensure_registered() -> Result<WindowsImeStatusDto, String> {
    #[cfg(target_os = "windows")]
    {
        runtime::dto(
            keytao_app_core::ime_status::windows::windows_ime_ensure_registered(
                runtime::state()?.core.clone(),
            )
            .await
            .map_err(|error| error.to_string())?,
        )
    }
    #[cfg(not(target_os = "windows"))]
    Err("Windows IME is only available on Windows".into())
}

pub async fn windows_prepare_search_schemas() -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let state = runtime::state()?;
        let _guard = state.install_lock.lock().await;
        keytao_app_core::windows_public_schemas::prepare_search_schemas(&state.core).await
    }
    #[cfg(not(target_os = "windows"))]
    Err("Windows IME is only available on Windows".into())
}

#[cfg(any(target_os = "windows", test))]
fn is_unrecognized_keytao_uri(arg: &str) -> bool {
    let is_keytao_uri = arg
        .trim_start()
        .get(..9)
        .is_some_and(|scheme| scheme.eq_ignore_ascii_case("keytao://"));
    is_keytao_uri && !matches!(arg, "keytao://ime/open" | "keytao://ime/redeploy")
}

#[cfg(any(target_os = "windows", test))]
fn filter_windows_app_args(args: Vec<String>) -> Vec<String> {
    args.into_iter()
        .filter(|arg| !is_unrecognized_keytao_uri(arg))
        .collect()
}

/// Forward initial and single-instance arguments after init_core. Core retains
/// redeploy requests until acknowledged; the event wakes the Dart UI for open
/// and redeploy URLs. The native shell remains responsible for window focus.
pub fn handle_app_args(args: Vec<String>) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let filtered = filter_windows_app_args(args);
        if filtered.is_empty() {
            return Ok(());
        }
        let state = runtime::state()?;
        state.host.actions.receive_args(filtered);
        state.core.emit(CoreEvent::WindowsImeAction(()));
        Ok(())
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = args;
        Err("App URL actions are only available on Windows".into())
    }
}

pub fn windows_pending_ime_action() -> Result<Option<u32>, String> {
    #[cfg(target_os = "windows")]
    {
        Ok(runtime::state()?.host.actions.pending())
    }
    #[cfg(not(target_os = "windows"))]
    Err("Windows IME is only available on Windows".into())
}

pub fn windows_dismiss_ime_action(id: u32) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        runtime::state()?.host.actions.dismiss(id);
        Ok(())
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = id;
        Err("Windows IME is only available on Windows".into())
    }
}

pub async fn windows_redeploy_ime_action(id: u32) -> Result<DeployResultDto, String> {
    #[cfg(target_os = "windows")]
    {
        let state = runtime::state()?;
        let _guard = state.install_lock.lock().await;
        state.host.require_default_windows_root()?;
        runtime::dto(
            keytao_app_core::app_actions::windows_redeploy_ime_action(
                &state.core,
                state.host.clone(),
                &state.host.actions,
                id,
            )
            .await
            .map_err(|error| error.to_string())?,
        )
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = id;
        Err("Windows IME is only available on Windows".into())
    }
}

pub fn linux_ime_status() -> Result<LinuxImeStatusDto, String> {
    #[cfg(target_os = "linux")]
    {
        let state = runtime::state()?;
        runtime::dto(keytao_app_core::ime_status::linux::linux_ime_status(
            &state.core,
            &state.host,
        ))
    }
    #[cfg(not(target_os = "linux"))]
    Err("Linux IME is only available on Linux".into())
}

/// The daemon outlives the app; there is intentionally no stop-on-exit hook.
pub fn linux_start_ime() -> Result<LinuxImeStatusDto, String> {
    #[cfg(target_os = "linux")]
    {
        let state = runtime::state()?;
        runtime::dto(keytao_app_core::ime_status::linux::launch_keytao_ime(
            &state.core,
            &state.host,
            false,
        )?)
    }
    #[cfg(not(target_os = "linux"))]
    Err("Linux IME is only available on Linux".into())
}

pub fn get_component_versions() -> Result<ComponentVersionsDto, String> {
    let state = runtime::state()?;
    let mut versions: ComponentVersionsDto =
        runtime::dto(keytao_app_core::component_versions::get_component_versions(
            &state.core,
            &state.host,
            option_env!("RIME_VERSION"),
            option_env!("OPENCC_VERSION"),
        ))?;
    versions.data_dir = Some(state.host.user_root()?.to_string_lossy().into_owned());
    Ok(versions)
}

pub async fn get_runtime_log_settings() -> Result<RuntimeLogSettingsDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::logs::get_runtime_log_settings(&state.core, &state.host)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub async fn set_runtime_log_settings(
    enabled: bool,
    level: RuntimeLogLevelDto,
) -> Result<(), String> {
    let state = runtime::state()?;
    keytao_app_core::logs::set_runtime_log_settings(
        &state.core,
        &state.host,
        enabled,
        runtime::dto(level)?,
    )
    .await
    .map_err(|error| error.to_string())
}

pub async fn read_runtime_log(max_lines: Option<u32>) -> Result<DebugLogFileDto, String> {
    let state = runtime::state()?;
    runtime::dto(
        keytao_app_core::logs::read_runtime_log(
            &state.core,
            &state.host,
            max_lines.map(|value| value as usize),
        )
        .await
        .map_err(|error| error.to_string())?,
    )
}

pub async fn read_debug_logs() -> Result<DebugLogsDto, String> {
    runtime::dto(
        keytao_app_core::logs::read_debug_logs(&runtime::state()?.core)
            .await
            .map_err(|error| error.to_string())?,
    )
}

pub async fn clear_runtime_log() -> Result<(), String> {
    let state = runtime::state()?;
    keytao_app_core::logs::clear_runtime_log(&state.core, &state.host)
        .await
        .map_err(|error| error.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn candidate_preview_resolves_pending_settings_and_rejects_invalid_inputs() {
        let temp = tempfile::tempdir().unwrap();
        let theme_path = temp.path().join("theme.yaml");
        let json = resolve_candidate_panel_preview_in(
            Some(&theme_path),
            UiColorSchemeDto::Auto,
            "#123456",
            15.0,
            true,
            Some(24.0),
            "#654321",
        )
        .unwrap();
        let theme: serde_json::Value = serde_json::from_str(&json).unwrap();
        assert_eq!(theme["ui"]["colorScheme"], "auto");
        assert_eq!(theme["ui"]["effectiveColorScheme"], "dark");
        assert_eq!(theme["font"]["size"], 15.0);
        assert_eq!(theme["ui"]["accentColor"]["red"], 0x12);
        assert_eq!(theme["panel"]["cornerRadius"], 24.0);
        assert_eq!(theme["panel"]["background"]["red"], 0x65);
        assert!(resolve_candidate_panel_preview_in(
            Some(&theme_path),
            UiColorSchemeDto::Light,
            "invalid",
            20.0,
            false,
            None,
            "",
        )
        .is_err());
        for invalid in [f32::NAN, f32::INFINITY, f32::NEG_INFINITY] {
            assert!(resolve_candidate_panel_preview_in(
                Some(&theme_path),
                UiColorSchemeDto::Light,
                "#123456",
                invalid,
                false,
                None,
                "",
            )
            .is_err());
        }
    }

    fn config() -> BridgeConfig {
        // All tests share the process-wide Core and keep its directories alive.
        static TEMP: std::sync::OnceLock<tempfile::TempDir> = std::sync::OnceLock::new();
        let temp = TEMP.get_or_init(|| tempfile::tempdir().unwrap());
        let root = temp.path().join("user");
        BridgeConfig {
            data_dir: temp.path().join("state").to_string_lossy().into_owned(),
            cache_dir: temp.path().join("cache").to_string_lossy().into_owned(),
            resource_dir: temp.path().join("resources").to_string_lossy().into_owned(),
            app_version: "test".into(),
            platform: if cfg!(target_os = "android") {
                BridgePlatform::Android
            } else if cfg!(target_os = "ios") {
                BridgePlatform::Ios
            } else if cfg!(target_os = "windows") {
                BridgePlatform::Windows
            } else if cfg!(target_os = "macos") {
                BridgePlatform::MacOs
            } else {
                BridgePlatform::Linux
            },
            user_root_override: Some(root.to_string_lossy().into_owned()),
            input_habits_dir_override: None,
        }
    }

    #[test]
    fn init_core_reuses_same_config() {
        let first = init_core(config()).unwrap();
        complete_onboarding().unwrap();
        let second = init_core(config()).unwrap();
        assert_eq!(second.user_root, first.user_root);
        assert_eq!(second.platform, first.platform);
        assert_eq!(second.app_version, first.app_version);
        assert!(onboarding().unwrap().completed);

        let mut updated_version = config();
        updated_version.app_version = "new-engine".into();
        let existing = init_core(updated_version).unwrap();
        assert_eq!(existing.app_version, first.app_version);

        let mut equivalent_root = config();
        equivalent_root
            .user_root_override
            .as_mut()
            .unwrap()
            .push('/');
        let existing = init_core(equivalent_root).unwrap();
        assert_eq!(existing.user_root, first.user_root);
    }

    #[test]
    fn init_core_rejects_changed_config() {
        init_core(config()).unwrap();
        for field in [
            "data_dir",
            "cache_dir",
            "resource_dir",
            "platform",
            "user_root",
        ] {
            let mut changed = config();
            match field {
                "data_dir" => changed.data_dir.push_str("-other"),
                "cache_dir" => changed.cache_dir.push_str("-other"),
                "resource_dir" => changed.resource_dir.push_str("-other"),
                "platform" => {
                    changed.platform = if changed.platform == BridgePlatform::Android {
                        BridgePlatform::Ios
                    } else {
                        BridgePlatform::Android
                    };
                }
                "user_root" => changed
                    .user_root_override
                    .as_mut()
                    .unwrap()
                    .push_str("-other"),
                _ => unreachable!(),
            }
            assert!(
                matches!(init_core(changed), Err(error) if error.contains("already initialized")),
                "changing {field} must require a process restart"
            );
        }
    }

    #[test]
    fn filter_windows_app_args_drops_empty_and_unknown_keytao_uris_only() {
        assert!(filter_windows_app_args(vec![]).is_empty());
        assert!(filter_windows_app_args(vec![
            "keytao://ime/voice/../x".into(),
            "keytao://ime/voice/".into(),
            "KEYTAO://ime/unknown".into(),
            "keytao://other/open".into(),
            " keytao://ime/open".into(),
            "keytao://ime/redeploy?x=1".into(),
        ])
        .is_empty());
        assert_eq!(
            filter_windows_app_args(vec![
                "keytao://ime/voice/../x".into(),
                "keytao://ime/open".into(),
            ]),
            vec!["keytao://ime/open".to_string()]
        );
        assert_eq!(
            filter_windows_app_args(vec![
                "keytao-app.exe".into(),
                "keytao://ime/bad".into(),
                "keytao://ime/redeploy".into(),
            ]),
            vec![
                "keytao-app.exe".to_string(),
                "keytao://ime/redeploy".to_string(),
            ]
        );
        // Byte 9 lies inside a character here.
        let paths = ["D:\\a中文.zip", "--path=中文", "keyta中文测试", "中"].map(String::from);
        assert_eq!(filter_windows_app_args(paths.to_vec()), paths);
    }

    #[cfg(any(target_os = "android", target_os = "ios"))]
    #[tokio::test]
    async fn android_settings_change_one_field_preserves_other_fields() {
        init_core(config()).unwrap();
        let before = get_android_ime_input_settings().await.unwrap();
        let mut edited = before.clone();
        edited.haptics_enabled = !edited.haptics_enabled;
        set_android_ime_input_settings(edited.clone())
            .await
            .unwrap();
        let after = get_android_ime_input_settings().await.unwrap();
        assert_eq!(after, edited);
    }

    #[tokio::test]
    async fn language_addon_bridge_status_and_update_dispatch() {
        init_core(config()).unwrap();
        for status in [kagiroi_status(), jaroomaji_status(), bopomofo_status()] {
            let status = status.unwrap();
            assert!(!status.installed);
            assert!(!status.deployed);
        }
        for id in ["kagiroi", "jaroomaji", "bopomofo"] {
            let status = addon_status_by_id(id).unwrap();
            assert!(!status.installed);
            assert!(!status.deployed);
        }
        match addon_status_by_id("unknown_addon") {
            Err(err) => assert!(err.contains("Unsupported add-on"), "unexpected: {err}"),
            Ok(_) => panic!("expected Unsupported add-on error"),
        }
    }

    #[test]
    fn preview_rime_dict_text_reports_counts_and_missing_column_error() {
        let preview = preview_rime_dict_text(
            "name: reversed\ncolumns: [code, text]\n...\nyjlu\t语句流\njdsr 键道输入\nbad_line\n"
                .into(),
        )
        .unwrap();
        assert_eq!(
            preview,
            RimeDictPreviewDto {
                valid_count: 2,
                invalid_count: 1,
            }
        );

        let err = preview_rime_dict_text("---\ncolumns: [text, weight]\n...\n词\t10\n".into())
            .unwrap_err();
        assert!(err.contains("code"), "{err}");
    }
}
