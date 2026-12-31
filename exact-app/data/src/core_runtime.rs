//! Real KeyTao Core runtime for the Exact DataSource (enabled via `feature = "runtime"`).
//!
//! Directly links `keytao-app-core`, `keytao-core`, `keytao-theme`, `keytao-schema-logo`,
//! and `librime` in-process with zero Flutter / FRB / JS overhead.

use crate::images::{active_schema_logo_uri, app_logo_uri};
use crate::palette::palette_from_skin;
use crate::shapes::{
    AccountStatsModel, ActionResult, AddonItem, AppPaletteModel, AppSummary, AppUpdateModel,
    CandidatePreviewModel, CatalogSchemeItem, CloudPackageItem, ContractValue, DeployStepItem,
    DictChainModel, DictPage, EventSnapshot, GrammarOverviewModel, ImeUiConfig,
    KeySoundLibraryItem, KeyboardDocModel, KeyboardLibraryItem, LivePreviewResult,
    LocalImportInspectionModel, LogSnapshot, MobileKeySoundModel, MobileToolbarModel,
    OrphanFileItem,
    OrphanReportModel, PackageItem, PackageSchemaItem, PendingSyncDeletionModel, RimeSyncConfig,
    SchemaItem, SchemaQuickItem, SchemaSwitch, SchemeLogoItem, SubmissionPreviewModel,
    SystemFontItem, ThemeItem, UnifiedSchemeItem, UserWordItem, VersionsInfo,
};
use crate::{runtime_library, runtime_scheme, runtime_skin};
use exact_runner::Value;
use keytao_app_core::{
    env::AppRuntime, ime_host::ImeHost, scheme_host::SchemeHost, AppEnv, Core, CoreEvent,
    EventSink, Platform,
};
use keytao_theme::{EffectiveColorScheme, PanelMaterial, PanelOrientation, UiColorScheme};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock},
};

const APP_VERSION: &str = env!("CARGO_PKG_VERSION");

static RUNTIME: OnceLock<Result<RuntimeState, String>> = OnceLock::new();

pub(crate) struct RuntimeState {
    pub tokio: tokio::runtime::Runtime,
    pub core: Arc<Core>,
    pub host: ExactHost,
    pub events: Arc<EventHub>,
    pub install_lock: tokio::sync::Mutex<()>,
    pub scheme_updates: Mutex<HashMap<String, (bool, String)>>,
    pub addon_latest: Mutex<HashMap<String, String>>,
    pub word_comparisons: Mutex<HashMap<String, HashMap<String, (String, String)>>>,
    pub last_app_update: Mutex<Option<AppUpdateModel>>,
    pub pending_sync_deletions: Mutex<Option<keytao_app_core::account::UserDictionarySyncResult>>,
    pub pending_submission: Mutex<Option<keytao_app_core::submission::SubmissionPreview>>,
    pub pending_local_import: Mutex<Option<LocalImportInspectionModel>>,
    pub pending_words: Mutex<std::collections::HashSet<(String, String)>>,
    pub remote_logo_failed_at: Mutex<HashMap<String, std::time::Instant>>,
}

#[derive(Clone)]
pub(crate) struct ExactHost {
    pub core: Arc<Core>,
    pub root: PathBuf,
    #[cfg(target_os = "linux")]
    pub helper: Arc<keytao_app_core::ime_status::linux::ManagedImeHelper>,
}

impl ExactHost {
    pub(crate) fn uses_default_root(&self) -> bool {
        keytao_core::default_user_data_dir().as_ref() == Some(&self.root)
    }

    pub(crate) fn theme_path(&self) -> PathBuf {
        if self.uses_default_root() {
            keytao_theme::default_user_theme_path().unwrap_or_else(|| self.root.join("theme.yaml"))
        } else {
            self.root.join("theme.yaml")
        }
    }

    pub(crate) fn keyboard_path(&self) -> PathBuf {
        self.theme_path().with_file_name("keyboard.yaml")
    }

    pub(crate) async fn deploy_default(
        &self,
    ) -> Result<keytao_app_core::deploy::DeployResult, String> {
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        {
            if self.uses_default_root() {
                return keytao_app_core::deploy::rime_deploy_default(&self.core, self.clone())
                    .await
                    .map_err(|error| error.to_string());
            }
            let shared = keytao_app_core::deploy::deploy_shared_data_dir(&self.core, &self.root);
            keytao_app_core::deploy::deploy_isolated_in_process(&self.core, &self.root, shared)
                .await
        }
        #[cfg(target_os = "windows")]
        {
            if !self.uses_default_root() {
                return Err("Windows 仅支持在默认用户目录执行自动部署".into());
            }
            let actions = keytao_app_core::app_actions::AppActions::default();
            keytao_app_core::deploy::rime_deploy_default(&self.core, self.clone(), &actions)
                .await
                .map_err(|error| error.to_string())
        }
        #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
        {
            Err("当前平台暂未接入自动部署".into())
        }
    }
}

impl ImeHost for ExactHost {
    fn user_root(&self) -> Result<PathBuf, String> {
        Ok(self.root.clone())
    }

    fn write_reload_stamp(&self, _root: &Path) -> Result<Option<PathBuf>, String> {
        keytao_core::ReloadStamp::write(&self.root).map(Some)
    }

    #[cfg(target_os = "windows")]
    fn publish_english_settings(&self, enabled: bool) -> Result<(), String> {
        keytao_app_core::windows_public_schemas::publish_english_settings(&self.root, enabled)
    }

    #[cfg(target_os = "windows")]
    fn publish_schema_switches(&self) -> Result<(), String> {
        keytao_app_core::windows_public_schemas::publish_schema_switches(&self.root)
    }

    #[cfg(target_os = "linux")]
    fn managed_helper(&self) -> &keytao_app_core::ime_status::linux::ManagedImeHelper {
        &self.helper
    }

    #[cfg(target_os = "linux")]
    fn suspend_for_deploy(&self, _user: String, shared: String) -> keytao_core::ImeRuntime {
        keytao_core::ImeRuntime::with_dirs(self.root.clone(), shared)
    }

    #[cfg(target_os = "linux")]
    fn resume_after_deploy(&self) -> Result<(), String> {
        Ok(())
    }
}

impl SchemeHost for ExactHost {
    fn user_root(&self) -> Result<PathBuf, String> {
        Ok(self.root.clone())
    }

    async fn deploy(&self) -> Result<(), String> {
        self.deploy_default().await.map(|_| ())
    }

    async fn deploy_package(&self, key: &str) -> Result<(), String> {
        keytao_app_core::deploy::deploy_package(&self.core, &self.root, key).await
    }

    async fn switch_package(&self, key: &str) -> Result<(), String> {
        keytao_app_core::deploy::switch_package(&self.core, &self.root, key).await
    }

    fn write_reload_stamp(&self, _root: &Path) -> Result<Option<PathBuf>, String> {
        keytao_core::ReloadStamp::write(&self.root).map(Some)
    }

    #[cfg(target_os = "windows")]
    fn publish_english_addon(&self) -> Result<(), String> {
        keytao_app_core::windows_public_schemas::publish_english_addon(&self.core)
    }

    #[cfg(target_os = "windows")]
    fn remove_public_schema(&self, id: &str, files: &[PathBuf]) -> Result<(), String> {
        keytao_app_core::windows_public_schemas::remove_schema(id, files)
    }

    #[cfg(target_os = "windows")]
    fn publish_english_settings(&self, enabled: bool) -> Result<(), String> {
        ImeHost::publish_english_settings(self, enabled)
    }

    #[cfg(target_os = "windows")]
    fn publish_wanxiang_sources(&self, files: &[(PathBuf, PathBuf)]) -> Result<(), String> {
        keytao_app_core::windows_public_schemas::publish_source_files(files)
    }
}

#[derive(Default)]
pub(crate) struct EventHub {
    state: Mutex<EventSnapshot>,
}

impl EventHub {
    fn push_history(s: &mut EventSnapshot, prefix: &str, message: &str) {
        let trimmed = message.trim();
        if trimmed.is_empty() {
            return;
        }
        let now_secs = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let ts = format_epoch_ms(now_secs * 1000);
        let time_only = ts.split_once(' ').map(|(_, t)| t).unwrap_or(&ts);
        let entry = format!("[{time_only}] {prefix} {trimmed}");
        if s.history.last().is_some_and(|last| last == &entry) {
            return;
        }
        s.history.push(entry);
        if s.history.len() > 40 {
            let excess = s.history.len() - 40;
            s.history.drain(0..excess);
        }
    }

    pub fn snapshot(&self) -> EventSnapshot {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn clear_history(&self) {
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        s.seq += 1.0;
        s.history.clear();
    }

    pub fn begin(&self, stage: &str, message: &str) {
        self.begin_for(stage, "", message);
    }

    pub fn begin_for(&self, stage: &str, target_key: &str, message: &str) {
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        s.seq += 1.0;
        s.busy = true;
        s.stage = stage.to_string();
        s.target_key = target_key.to_string();
        s.percent = 5.0;
        s.message = message.to_string();
        s.error.clear();
        s.steps.clear();
        Self::push_history(&mut s, "▶", message);
    }

    pub fn finish(&self, ok: bool, message: &str) {
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        s.seq += 1.0;
        s.busy = false;
        s.stage = if ok { "done".into() } else { "error".into() };
        s.percent = if ok { 100.0 } else { 0.0 };
        if ok {
            s.message = message.to_string();
            s.error.clear();
            Self::push_history(&mut s, "✓", message);
        } else {
            s.error = message.to_string();
            Self::push_history(&mut s, "✕", message);
        }
    }
}

impl EventSink for EventHub {
    fn emit(&self, event: CoreEvent) {
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        s.seq += 1.0;
        match event {
            CoreEvent::InstallProgress(p) => {
                s.busy = p.percent < 100;
                s.stage = p.stage;
                s.percent = p.percent as f64;
                s.message = p.message;
                s.error.clear();
            }
            CoreEvent::CloudTransferProgress(p) => {
                s.busy = p.total_bytes == 0 || p.bytes_transferred < p.total_bytes;
                s.stage = format!("cloud:{}", p.direction);
                s.target_key = p.scheme_key.clone();
                s.percent = if p.total_bytes > 0 {
                    ((p.bytes_transferred as f64 / p.total_bytes as f64) * 100.0).min(100.0)
                } else {
                    0.0
                };
                s.message = format!(
                    "同步 {} ({} / {})",
                    p.scheme_key,
                    format_bytes(p.bytes_transferred),
                    format_bytes(p.total_bytes)
                );
                s.error.clear();
            }
            CoreEvent::DeployProgress(p) => {
                let stage = format!("{:?}", p.step);
                s.busy = !matches!(
                    p.step,
                    keytao_core::DeployStep::Done | keytao_core::DeployStep::Failed
                );
                s.stage = stage.clone();
                if !p.package_key.is_empty() {
                    s.target_key = p.package_key.clone();
                }
                s.percent = match p.step {
                    keytao_core::DeployStep::Materialize => 20.0,
                    keytao_core::DeployStep::Compile => 55.0,
                    keytao_core::DeployStep::Validate => 80.0,
                    keytao_core::DeployStep::Prune => 92.0,
                    keytao_core::DeployStep::Skip | keytao_core::DeployStep::Done => 100.0,
                    keytao_core::DeployStep::Failed => 0.0,
                };
                let status = match p.step {
                    keytao_core::DeployStep::Done | keytao_core::DeployStep::Skip => "ok",
                    keytao_core::DeployStep::Failed => "failed",
                    _ => "running",
                };
                let msg = p.message();
                if !p.package_key.is_empty() {
                    if let Some(existing) = s.steps.iter_mut().find(|st| st.package_key == p.package_key) {
                        existing.step = stage;
                        existing.status = status.into();
                        existing.message = msg.clone();
                        if !p.package_name.is_empty() {
                            existing.package_name = p.package_name.clone();
                        }
                    } else {
                        s.steps.push(DeployStepItem {
                            package_key: p.package_key.clone(),
                            package_name: if p.package_name.is_empty() {
                                p.package_key.clone()
                            } else {
                                p.package_name.clone()
                            },
                            step: stage,
                            status: status.into(),
                            message: msg.clone(),
                        });
                        if s.steps.len() > 16 {
                            let excess = s.steps.len() - 16;
                            s.steps.drain(0..excess);
                        }
                    }
                }
                if matches!(p.step, keytao_core::DeployStep::Failed) {
                    s.error = msg;
                } else {
                    s.message = msg;
                    s.error.clear();
                }
            }
            CoreEvent::WindowsImeStatus(_) | CoreEvent::WindowsImeAction(_) => {}
        }
    }
}

pub(crate) fn runtime() -> Result<&'static RuntimeState, String> {
    RUNTIME
        .get_or_init(init_runtime)
        .as_ref()
        .map_err(Clone::clone)
}

pub(crate) fn current_progress() -> EventSnapshot {
    match runtime() {
        Ok(state) => state.events.snapshot(),
        Err(err) => EventSnapshot {
            seq: 1.0,
            busy: false,
            stage: "error".into(),
            target_key: String::new(),
            percent: 0.0,
            message: String::new(),
            error: err,
            steps: Vec::new(),
            history: Vec::new(),
        },
    }
}

fn init_runtime() -> Result<RuntimeState, String> {
    let tokio = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .worker_threads(4)
        .thread_name("keytao-exact-rt")
        .build()
        .map_err(|e| format!("初始化 Tokio 运行时失败: {e}"))?;

    let root = resolve_user_root()?;
    let (data_dir, cache_dir) = resolve_app_dirs(&root)?;
    let resource_dir = resolve_resource_dir();

    std::fs::create_dir_all(&data_dir).map_err(|e| format!("创建数据目录失败: {e}"))?;
    std::fs::create_dir_all(&cache_dir).map_err(|e| format!("创建缓存目录失败: {e}"))?;

    keytao_core::runtime_log::init_desktop_app(&root);

    let env = AppEnv {
        data_dir,
        cache_dir,
        resource_dir,
        app_version: APP_VERSION.to_string(),
        platform: current_platform(),
    };

    let events = Arc::new(EventHub::default());
    let core =
        Core::new_with_runtime(env, events.clone(), AppRuntime::Exact).map_err(|e| e.to_string())?;
    let _ = core.initialize_onboarding(Some(root.clone()));
    let host = ExactHost {
        core: core.clone(),
        root,
        #[cfg(target_os = "linux")]
        helper: Arc::new(keytao_app_core::ime_status::linux::ManagedImeHelper::default()),
    };

    // Background platform IME registration/autostart and account token refresh (matching Flutter startup).
    if host.uses_default_root() {
        #[cfg(target_os = "windows")]
        {
            let core_bg = core.clone();
            tokio.spawn(async move {
                let _ = keytao_app_core::ime_status::windows::windows_ime_ensure_registered(core_bg)
                    .await;
            });
        }
        #[cfg(target_os = "linux")]
        {
            let core_bg = core.clone();
            let host_bg = host.clone();
            tokio.spawn(async move {
                let _ = keytao_app_core::ime_status::linux::launch_keytao_ime(
                    &core_bg, &host_bg, false,
                );
            });
        }
    }
    {
        let core_bg = core.clone();
        tokio.spawn(async move {
            let _ = keytao_app_core::account::startup_refresh(&core_bg).await;
        });
    }

    Ok(RuntimeState {
        tokio,
        core,
        host,
        events,
        install_lock: tokio::sync::Mutex::new(()),
        scheme_updates: Mutex::new(HashMap::new()),
        addon_latest: Mutex::new(HashMap::new()),
        word_comparisons: Mutex::new(HashMap::new()),
        last_app_update: Mutex::new(None),
        pending_sync_deletions: Mutex::new(None),
        pending_submission: Mutex::new(None),
        pending_local_import: Mutex::new(None),
        pending_words: Mutex::new(std::collections::HashSet::new()),
        remote_logo_failed_at: Mutex::new(HashMap::new()),
    })
}

fn current_platform() -> Platform {
    #[cfg(target_os = "macos")]
    {
        Platform::MacOs
    }
    #[cfg(target_os = "windows")]
    {
        Platform::Windows
    }
    #[cfg(target_os = "linux")]
    {
        Platform::Linux
    }
    #[cfg(target_os = "ios")]
    {
        Platform::Ios
    }
    #[cfg(target_os = "android")]
    {
        Platform::Android
    }
}

fn resolve_user_root() -> Result<PathBuf, String> {
    if let Ok(raw) = std::env::var("KEYTAO_USER_ROOT") {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            let p = PathBuf::from(trimmed);
            if p.is_absolute() {
                return Ok(p);
            }
            return Err("KEYTAO_USER_ROOT 必须是绝对路径".into());
        }
    }
    keytao_core::default_user_data_dir().ok_or_else(|| "无法定位 KeyTao 用户数据目录".into())
}

fn resolve_app_dirs(user_root: &Path) -> Result<(PathBuf, PathBuf), String> {
    if let (Ok(data), Ok(cache)) = (
        std::env::var("KEYTAO_DATA_DIR"),
        std::env::var("KEYTAO_CACHE_DIR"),
    ) {
        return Ok((PathBuf::from(data), PathBuf::from(cache)));
    }
    if std::env::var_os("KEYTAO_USER_ROOT").is_some() {
        return Ok((
            user_root.join(".exact-app-state"),
            user_root.join(".exact-app-cache"),
        ));
    }

    let home = dirs::home_dir().ok_or_else(|| "无法读取 HOME 目录".to_string())?;
    #[cfg(target_os = "macos")]
    {
        Ok((
            home.join("Library/Application Support/ink.rea.keytao-app"),
            home.join("Library/Caches/ink.rea.keytao-app"),
        ))
    }
    #[cfg(not(target_os = "macos"))]
    {
        Ok((
            dirs::data_local_dir()
                .unwrap_or_else(|| home.join(".local/share"))
                .join("ink.rea.keytao-app"),
            dirs::cache_dir()
                .unwrap_or_else(|| home.join(".cache"))
                .join("ink.rea.keytao-app"),
        ))
    }
}

fn resolve_resource_dir() -> PathBuf {
    if let Ok(raw) = std::env::var("KEYTAO_RESOURCE_DIR") {
        let p = PathBuf::from(raw);
        if p.is_absolute() {
            return p;
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(bundle_res) = exe
            .parent()
            .and_then(|p| p.parent())
            .map(|p| p.join("Resources"))
        {
            if bundle_res.join("rime-data").is_dir() || bundle_res.join("SharedSupport").is_dir() {
                return bundle_res;
            }
        }
    }
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let vendor_macos = manifest_dir.join("../../vendor/librime/macos-universal");
    if vendor_macos.join("rime-data").is_dir() {
        return vendor_macos;
    }
    manifest_dir
}

/// Typed async job dispatched onto the Tokio runtime via Exact's `Work::Later`.
#[derive(Debug, Clone)]
pub(crate) enum Job {
    // Reads
    LoadAppPalette { dark: bool },
    LoadSummary,
    LoadSchemas,
    LoadSwitches,
    LoadImeUi,
    LoadMobileKeySounds,
    LoadMobileToolbar,
    LoadRimeSync,
    LoadOrphanReport,
    LoadLivePreview { page_size: u8 },
    LoadPackages,
    LoadUnifiedSchemes,
    LoadRemoteSchemeLogos,
    LoadLocalImport,
    LoadCatalog,
    LoadPackageSchemas { scheme_key: String },
    LoadCloudPackages,
    LoadAddons,
    LoadGrammarOverview {
        target_package: String,
        target_schema: String,
        param_model_id: String,
    },
    LoadThemes,
    LoadKeyboards { current_schema_id: String },
    LoadKeyboardDoc { id: String, dark: bool },
    LoadSystemFonts,
    LoadCandidatePreview {
        dark: bool,
        orientation: String,
        font_size: f64,
        corner_radius: f64,
        query: String,
        scheme_name: String,
    },
    LoadAccountStats,
    LoadUserWords { scheme: String },
    SearchStockWords { scheme: String, query: String },
    SearchDict {
        scheme: String,
        schema_id: String,
        query: String,
        exact_code: bool,
        table: String,
        modified_only: bool,
        homographs_only: bool,
        offset: usize,
    },
    LoadDictChain {
        scheme: String,
        schema_id: String,
        code: String,
        word: String,
    },
    LoadPendingSyncDeletions,
    LoadSubmissionPreview,
    LoadVersions,
    LoadAppUpdate,
    LoadLogs { source: String, max_lines: usize },

    // Input & Settings Mutations
    DeployActive,
    ClearOperationHistory,
    OpenDirectory { kind: String, arg: String },
    SelectSchema { schema_id: String },
    SwitchPackageAndSchema { package_key: String, schema_id: String },
    ToggleSwitch { schema_id: String, name: String, enabled: bool },
    SetSwitchOption { schema_id: String, name: String, value: i32 },
    SetEngineEnabled { enabled: bool },
    SetInputEngine { engine: String },
    SetEnglishMode { mode: String },
    SetEnglishSwitchKey { key: String },
    SetCandidatePageSize { size_text: String },
    SetCandidateMaxWidth { width: f64 },
    SetEmbeddedComposition { enabled: bool },
    SetHideCandidatePanel { hide: bool },
    SetShowTrayModeIndicator { show: bool },
    SaveRimeSync { installation_id: String, sync_dir: String },
    PickRimeSyncDir,
    NewRimeInstallationId,
    SyncRimeUserData { installation_id: String, sync_dir: String },
    TrashAllOrphans,
    TrashSelectedOrphans { paths_csv: String, include_kept_backups: bool },
    SetMobileKeySounds { enabled: bool, volume: u8, profile: String },
    MutateMobileToolbar { op: String, idx: usize, payload_json: String },
    UploadKeySoundToLibrary { source_path: String },
    DeleteKeySoundFromLibrary { filename: String },
    SetKeySoundSlot { slot: String, selection: String },
    ImportCustomKeySound { slot: String, source_path: String },
    ClearCustomKeySound { slot: String },
    PreviewKeySound { profile: String, slot: String },

    // Scheme, Addon & Grammar Model Mutations
    SwitchPackage { key: String },
    SetPackageSchemas { scheme_key: String, ids_csv: String },
    CheckSchemeUpdates,
    DownloadSchemePackage { scheme_key: String, source: String },
    AddBundledScheme { bundled_id: String, display_name: String },
    ImportLocalScheme { path: String, pick_folder: bool, display_name: String },
    ExportSchemeZip { key: String },
    OpenSchemeDir { key: String },
    ImportGitScheme {
        repo_url: String,
        mode: String,
        branch: String,
        asset_name: String,
        display_name: String,
    },
    RepairSchemePackage { package_key: String },
    ReleasePackageCache { scheme_key: String, ime_jd: bool },
    RemoveSchemePackage { scheme_key: String },
    ImportLibjdPackage { key: String },
    CancelDownload,
    UploadCloudPackage { scheme_key: String },
    DownloadCloudPackage { id: String },
    DeleteCloudPackage { id: String },
    ManageAddon { id: String, install: bool, variant: String },
    CheckAddonUpdate { id: String },
    ManageGrammarModel { model_id: String, install: bool },
    SetPackageGrammarModel { package_key: String, schema_id: String, model_id: String },
    SetPackageReranker { package_key: String, schema_id: String, model_id: String, enabled: bool },
    SetSchemaModelParameter {
        package_key: String,
        schema_id: String,
        model_id: String,
        param_key: String,
        param_value: i32,
        reset_all: bool,
    },
    SaveGrammarParamsBatch {
        package_key: String,
        schema_id: String,
        model_id: String,
        params_json: String,
    },

    // Appearance, Theme Editor & Keyboard Library Mutations
    SetOrientation { orientation: String },
    SetColorScheme { scheme: String },
    SetFontSize { size: f64 },
    SetCornerRadius { radius: f64 },
    SetAccentColor { hex: String },
    SetBackgroundColor { hex: String },
    UpdateThemeField { target: String, path: String, value_json: String, label: String },
    ImportThemeBackground { target: String, scope: String, path: String },
    ApplyTheme { id: String },
    DuplicateTheme { id: String },
    RenameTheme { id: String, new_name: String },
    DeleteTheme { id: String },
    ToggleHiddenPreset { id: String, hide: bool },
    RestoreAllHiddenPresets,
    ExportTheme { id: String },
    ImportTheme { text: String, overwrite: bool },
    ExportThemeFile { id: String },
    ImportThemeFile { path: String, overwrite: bool },
    ApplyKeyboard { id: String },
    DuplicateKeyboard { id: String },
    RenameKeyboard { id: String, new_name: String },
    DeleteKeyboard { id: String },
    SaveKeyboardDoc { id: String, layout_json: String, apply: bool },
    MutateKeyboardDoc {
        id: String,
        layer: String,
        row_idx: usize,
        col_idx: usize,
        op: String,
        payload_json: String,
    },
    ExportKeyboardFile { id: String },
    ImportKeyboardFile { path: String, overwrite: bool },

    // Library, Account, User Words & Dictionary Mutations
    AccountLogin { name: String, password: String },
    AccountLogout,
    AccountSyncUserDict,
    ConfirmUserDictSync { confirm: bool },
    UploadSchemeProfile,
    FetchAndApplySchemeProfile,
    SetContributionEnabled { enabled: bool },
    SetFollowAccountSync { enabled: bool },
    SetReduceMotion { enabled: bool },
    AddUserWord { scheme: String, word: String, code: String, weight: String },
    AddUserWordsBatch { scheme: String, text: String },
    UpdateUserWord {
        scheme: String,
        id: u32,
        expected_word: String,
        expected_code: String,
        word: String,
        code: String,
        weight: String,
    },
    DeleteUserWord { scheme: String, id: u32, word: String, code: String },
    SetUserWordRemoved { scheme: String, word: String, code: String, remove: bool },
    CompareUserWords { scheme: String },
    LookupCandidateCodes { package: String, schema: String, word: String },
    EditDictionaryEntry {
        package: String,
        schema: String,
        old_code: String,
        old_word: String,
        new_code: String,
        replacement_word: String,
        restore: bool,
    },
    EditDictChain {
        package: String,
        schema: String,
        code: String,
        op: String,
        word: String,
        target_code: String,
        replacement_word: String,
    },
    PrepareWordSubmission { package: String, schema: String, words_json: String },
    ConfirmWordSubmission,
    ClearSubmissionPreview,
    SubmitContributionDraft { index: usize },
    DeployActivePackage { package_key: String },

    // Additional Scheme / Keyboard / Utility parity mutations
    MigrateToIsolated,
    DismissSchemeUpdate { scheme_key: String, version: String },
    SetSchemeSyncEnabled { scheme_key: String, enabled: bool },
    InspectLocalScheme { path: String, pick_folder: bool },
    ImportLocalSchemeGroups { selected_groups_csv: String, display_name: String },
    ClearLocalImport,
    ExportKeyboard { id: String },
    ImportKeyboard { text: String, overwrite: bool },
    CopyToClipboard { text: String },

    // About & Logs Mutations
    CheckAppUpdate,
    SetAppUpdatePrereleases { enabled: bool },
    DownloadAppUpdate { version: String },
    OpenAppUpdate { version: String, restart: bool },
    OpenExternalUrl { url: String },
    UninstallKeytao { clear_user_data: bool },
    SetLogSettings { enabled: bool, level: String },
    ClearLogs,
}

/// `Send` result produced on the Tokio runtime; converted to `!Send` `exact_runner::Value`
/// back on Exact's runner thread inside `DataSource::parse`.
pub(crate) enum JobOutput {
    Palette(AppPaletteModel),
    Summary(AppSummary),
    Schemas(Vec<SchemaItem>),
    Switches(Vec<SchemaSwitch>),
    ImeUi(ImeUiConfig),
    MobileKeySounds(MobileKeySoundModel),
    MobileToolbar(MobileToolbarModel),
    RimeSync(RimeSyncConfig),
    OrphanReport(OrphanReportModel),
    LivePreview(LivePreviewResult),
    Packages(Vec<PackageItem>),
    UnifiedSchemes(Vec<UnifiedSchemeItem>),
    RemoteSchemeLogos(Vec<SchemeLogoItem>),
    LocalImport(LocalImportInspectionModel),
    Catalog(Vec<CatalogSchemeItem>),
    PackageSchemas(Vec<PackageSchemaItem>),
    CloudPackages(Vec<CloudPackageItem>),
    Addons(Vec<AddonItem>),
    GrammarOverview(GrammarOverviewModel),
    Themes(Vec<ThemeItem>),
    Keyboards(Vec<KeyboardLibraryItem>),
    KeyboardDoc(KeyboardDocModel),
    SystemFonts(Vec<SystemFontItem>),
    Preview(CandidatePreviewModel),
    AccountStats(AccountStatsModel),
    UserWords(Vec<UserWordItem>),
    DictPage(DictPage),
    DictChain(DictChainModel),
    PendingSyncDeletions(PendingSyncDeletionModel),
    SubmissionPreview(SubmissionPreviewModel),
    Versions(VersionsInfo),
    AppUpdate(AppUpdateModel),
    Logs(LogSnapshot),
    Action(ActionResult),
}

impl JobOutput {
    pub(crate) fn into_value(self) -> Value {
        match self {
            Self::Palette(v) => v.to_value(),
            Self::Summary(v) => v.to_value(),
            Self::Schemas(v) => v.to_value(),
            Self::Switches(v) => v.to_value(),
            Self::ImeUi(v) => v.to_value(),
            Self::MobileKeySounds(v) => v.to_value(),
            Self::MobileToolbar(v) => v.to_value(),
            Self::RimeSync(v) => v.to_value(),
            Self::OrphanReport(v) => v.to_value(),
            Self::LivePreview(v) => v.to_value(),
            Self::Packages(v) => v.to_value(),
            Self::UnifiedSchemes(v) => v.to_value(),
            Self::RemoteSchemeLogos(v) => v.to_value(),
            Self::LocalImport(v) => v.to_value(),
            Self::Catalog(v) => v.to_value(),
            Self::PackageSchemas(v) => v.to_value(),
            Self::CloudPackages(v) => v.to_value(),
            Self::Addons(v) => v.to_value(),
            Self::GrammarOverview(v) => v.to_value(),
            Self::Themes(v) => v.to_value(),
            Self::Keyboards(v) => v.to_value(),
            Self::KeyboardDoc(v) => v.to_value(),
            Self::SystemFonts(v) => v.to_value(),
            Self::Preview(v) => v.to_value(),
            Self::AccountStats(v) => v.to_value(),
            Self::UserWords(v) => v.to_value(),
            Self::DictPage(v) => v.to_value(),
            Self::DictChain(v) => v.to_value(),
            Self::PendingSyncDeletions(v) => v.to_value(),
            Self::SubmissionPreview(v) => v.to_value(),
            Self::Versions(v) => v.to_value(),
            Self::AppUpdate(v) => v.to_value(),
            Self::Logs(v) => v.to_value(),
            Self::Action(v) => v.to_value(),
        }
    }
}

pub(crate) async fn execute(job: Job) -> Result<JobOutput, String> {
    let state = runtime()?;
    match job {
        // Reads
        Job::LoadAppPalette { dark } => Ok(JobOutput::Palette(load_app_palette(state, dark))),
        Job::LoadSummary => Ok(JobOutput::Summary(load_summary(state).await)),
        Job::LoadSchemas => Ok(JobOutput::Schemas(load_schemas(state))),
        Job::LoadSwitches => Ok(JobOutput::Switches(load_switches(state))),
        Job::LoadImeUi => Ok(JobOutput::ImeUi(load_ime_ui(state))),
        Job::LoadMobileKeySounds => Ok(JobOutput::MobileKeySounds(load_mobile_key_sounds(state))),
        Job::LoadMobileToolbar => Ok(JobOutput::MobileToolbar(
            runtime_skin::load_mobile_toolbar(state),
        )),
        Job::LoadRimeSync => Ok(JobOutput::RimeSync(load_rime_sync(state))),
        Job::LoadOrphanReport => Ok(JobOutput::OrphanReport(load_orphan_report(state).await)),
        Job::LoadLivePreview { page_size } => {
            Ok(JobOutput::LivePreview(load_live_preview(state, page_size).await))
        }
        Job::LoadPackages => Ok(JobOutput::Packages(runtime_scheme::load_packages(state))),
        Job::LoadUnifiedSchemes => Ok(JobOutput::UnifiedSchemes(
            runtime_scheme::load_unified_schemes(state).await,
        )),
        Job::LoadRemoteSchemeLogos => Ok(JobOutput::RemoteSchemeLogos(
            runtime_scheme::load_remote_scheme_logos(state).await,
        )),
        Job::LoadLocalImport => Ok(JobOutput::LocalImport(runtime_scheme::load_local_import(
            state,
        ))),
        Job::LoadCatalog => Ok(JobOutput::Catalog(runtime_scheme::load_catalog(state))),
        Job::LoadPackageSchemas { scheme_key } => Ok(JobOutput::PackageSchemas(
            runtime_scheme::load_package_schemas(state, &scheme_key),
        )),
        Job::LoadCloudPackages => Ok(JobOutput::CloudPackages(
            runtime_scheme::load_cloud_packages(state).await,
        )),
        Job::LoadAddons => Ok(JobOutput::Addons(runtime_scheme::load_addons(state))),
        Job::LoadGrammarOverview {
            target_package,
            target_schema,
            param_model_id,
        } => Ok(JobOutput::GrammarOverview(
            runtime_scheme::load_grammar_overview(
                state,
                &target_package,
                &target_schema,
                &param_model_id,
            ),
        )),
        Job::LoadThemes => Ok(JobOutput::Themes(runtime_skin::load_themes(state))),
        Job::LoadKeyboards { current_schema_id } => Ok(JobOutput::Keyboards(
            runtime_skin::load_keyboards(state, &current_schema_id),
        )),
        Job::LoadKeyboardDoc { id, dark } => Ok(JobOutput::KeyboardDoc(
            runtime_skin::load_keyboard_doc(state, &id, dark),
        )),
        Job::LoadSystemFonts => Ok(JobOutput::SystemFonts(runtime_skin::load_system_fonts().await)),
        Job::LoadCandidatePreview {
            dark,
            orientation,
            font_size,
            corner_radius,
            query,
            scheme_name,
        } => Ok(JobOutput::Preview(runtime_skin::load_candidate_preview(
            state,
            dark,
            &orientation,
            font_size,
            corner_radius,
            &query,
            &scheme_name,
        ))),
        Job::LoadAccountStats => Ok(JobOutput::AccountStats(
            runtime_library::load_account_stats(state).await,
        )),
        Job::LoadUserWords { scheme } => Ok(JobOutput::UserWords(
            runtime_library::load_user_words(state, &scheme).await,
        )),
        Job::SearchStockWords { scheme, query } => Ok(JobOutput::UserWords(
            runtime_library::search_stock_words(state, &scheme, &query).await,
        )),
        Job::SearchDict {
            scheme,
            schema_id,
            query,
            exact_code,
            table,
            modified_only,
            homographs_only,
            offset,
        } => Ok(JobOutput::DictPage(
            runtime_library::search_dict(
                state,
                scheme,
                schema_id,
                query,
                exact_code,
                table,
                modified_only,
                homographs_only,
                offset,
            )
            .await,
        )),
        Job::LoadDictChain {
            scheme,
            schema_id,
            code,
            word,
        } => Ok(JobOutput::DictChain(
            runtime_library::load_dict_chain(state, scheme, schema_id, code, word).await,
        )),
        Job::LoadPendingSyncDeletions => Ok(JobOutput::PendingSyncDeletions(
            runtime_library::load_pending_sync_deletions(state),
        )),
        Job::LoadSubmissionPreview => Ok(JobOutput::SubmissionPreview(
            runtime_library::load_submission_preview(state),
        )),
        Job::LoadVersions => Ok(JobOutput::Versions(load_versions(state))),
        Job::LoadAppUpdate => Ok(JobOutput::AppUpdate(load_app_update(state))),
        Job::LoadLogs { source, max_lines } => {
            Ok(JobOutput::Logs(load_logs(state, &source, max_lines).await))
        }

        // Input & Settings Mutations
        Job::DeployActive => Ok(JobOutput::Action(deploy_active(state).await)),
        Job::ClearOperationHistory => {
            state.events.clear_history();
            Ok(JobOutput::Action(ActionResult {
                ok: true,
                message: "已清空本次会话操作历史".into(),
            }))
        }
        Job::OpenDirectory { kind, arg } => {
            Ok(JobOutput::Action(open_directory(state, &kind, &arg)))
        }
        Job::SelectSchema { schema_id } => {
            Ok(JobOutput::Action(select_schema(state, &schema_id).await))
        }
        Job::SwitchPackageAndSchema {
            package_key,
            schema_id,
        } => Ok(JobOutput::Action(
            switch_package_and_schema(state, &package_key, &schema_id).await,
        )),
        Job::ToggleSwitch {
            schema_id,
            name,
            enabled,
        } => Ok(JobOutput::Action(toggle_switch(
            state, &schema_id, &name, enabled,
        ))),
        Job::SetSwitchOption {
            schema_id,
            name,
            value,
        } => Ok(JobOutput::Action(set_switch_option(
            state, &schema_id, &name, value,
        ))),
        Job::SetEngineEnabled { enabled } => {
            Ok(JobOutput::Action(set_engine_enabled(state, enabled).await))
        }
        Job::SetInputEngine { engine } => {
            Ok(JobOutput::Action(set_input_engine(state, &engine).await))
        }
        Job::SetEnglishMode { mode } => {
            Ok(JobOutput::Action(set_english_mode(state, &mode).await))
        }
        Job::SetEnglishSwitchKey { key } => {
            Ok(JobOutput::Action(set_english_switch_key(state, &key).await))
        }
        Job::SetCandidatePageSize { size_text } => Ok(JobOutput::Action(
            set_candidate_page_size(state, &size_text).await,
        )),
        Job::SetCandidateMaxWidth { width } => {
            Ok(JobOutput::Action(set_candidate_max_width(state, width)))
        }
        Job::SetEmbeddedComposition { enabled } => {
            Ok(JobOutput::Action(set_embedded_composition(state, enabled)))
        }
        Job::SetHideCandidatePanel { hide } => {
            Ok(JobOutput::Action(set_hide_candidate_panel(state, hide)))
        }
        Job::SetShowTrayModeIndicator { show } => {
            Ok(JobOutput::Action(set_show_tray_mode_indicator(state, show)))
        }
        Job::SaveRimeSync {
            installation_id,
            sync_dir,
        } => Ok(JobOutput::Action(
            save_rime_sync(state, &installation_id, &sync_dir).await,
        )),
        Job::PickRimeSyncDir => Ok(JobOutput::Action(pick_rime_sync_dir(state).await)),
        Job::NewRimeInstallationId => Ok(JobOutput::Action(new_rime_installation_id(state).await)),
        Job::SyncRimeUserData {
            installation_id,
            sync_dir,
        } => Ok(JobOutput::Action(
            sync_rime_user_data(state, &installation_id, &sync_dir).await,
        )),
        Job::TrashAllOrphans => Ok(JobOutput::Action(trash_all_orphans(state).await)),
        Job::TrashSelectedOrphans {
            paths_csv,
            include_kept_backups,
        } => Ok(JobOutput::Action(
            trash_selected_orphans(state, &paths_csv, include_kept_backups).await,
        )),
        Job::SetMobileKeySounds {
            enabled,
            volume,
            profile,
        } => Ok(JobOutput::Action(set_mobile_key_sounds(
            state, enabled, volume, &profile,
        ))),
        Job::MutateMobileToolbar {
            op,
            idx,
            payload_json,
        } => Ok(JobOutput::Action(runtime_skin::mutate_mobile_toolbar(
            state,
            &op,
            idx,
            &payload_json,
        ))),
        Job::UploadKeySoundToLibrary { source_path } => Ok(JobOutput::Action(
            upload_key_sound_to_library(state, &source_path).await,
        )),
        Job::DeleteKeySoundFromLibrary { filename } => Ok(JobOutput::Action(
            delete_key_sound_from_library(state, &filename),
        )),
        Job::SetKeySoundSlot { slot, selection } => Ok(JobOutput::Action(
            set_key_sound_slot(state, &slot, &selection),
        )),
        Job::ImportCustomKeySound { slot, source_path } => Ok(JobOutput::Action(
            import_custom_key_sound(state, &slot, &source_path).await,
        )),
        Job::ClearCustomKeySound { slot } => {
            Ok(JobOutput::Action(clear_custom_key_sound(state, &slot)))
        }
        Job::PreviewKeySound { profile, slot } => {
            Ok(JobOutput::Action(preview_key_sound(state, &profile, &slot)))
        }

        // Scheme, Addon & Grammar Model Mutations
        Job::SwitchPackage { key } => Ok(JobOutput::Action(
            runtime_scheme::switch_package(state, &key).await,
        )),
        Job::SetPackageSchemas {
            scheme_key,
            ids_csv,
        } => Ok(JobOutput::Action(
            runtime_scheme::set_package_schemas(state, &scheme_key, &ids_csv).await,
        )),
        Job::CheckSchemeUpdates => Ok(JobOutput::Action(
            runtime_scheme::check_scheme_updates(state).await,
        )),
        Job::DownloadSchemePackage { scheme_key, source } => Ok(JobOutput::Action(
            runtime_scheme::download_scheme_package(state, &scheme_key, &source).await,
        )),
        Job::AddBundledScheme {
            bundled_id,
            display_name,
        } => Ok(JobOutput::Action(
            runtime_scheme::add_bundled_scheme(state, &bundled_id, &display_name).await,
        )),
        Job::ImportLocalScheme {
            path,
            pick_folder,
            display_name,
        } => Ok(JobOutput::Action(
            runtime_scheme::import_local_scheme(state, &path, pick_folder, &display_name).await,
        )),
        Job::ExportSchemeZip { key } => Ok(JobOutput::Action(
            runtime_scheme::export_scheme_zip(state, &key).await,
        )),
        Job::OpenSchemeDir { key } => Ok(JobOutput::Action(runtime_scheme::open_scheme_dir(
            state, &key,
        ))),
        Job::ImportGitScheme {
            repo_url,
            mode,
            branch,
            asset_name,
            display_name,
        } => Ok(JobOutput::Action(
            runtime_scheme::import_git_scheme(
                state,
                &repo_url,
                &mode,
                &branch,
                &asset_name,
                &display_name,
            )
            .await,
        )),
        Job::RepairSchemePackage { package_key } => Ok(JobOutput::Action(
            runtime_scheme::repair_scheme_package(state, &package_key).await,
        )),
        Job::ReleasePackageCache { scheme_key, ime_jd } => Ok(JobOutput::Action(
            runtime_scheme::release_package_cache(state, &scheme_key, ime_jd).await,
        )),
        Job::RemoveSchemePackage { scheme_key } => Ok(JobOutput::Action(
            runtime_scheme::remove_scheme_package(state, &scheme_key).await,
        )),
        Job::ImportLibjdPackage { key } => Ok(JobOutput::Action(
            runtime_scheme::import_libjd_package(state, &key).await,
        )),
        Job::CancelDownload => Ok(JobOutput::Action(runtime_scheme::cancel_download(state))),
        Job::UploadCloudPackage { scheme_key } => Ok(JobOutput::Action(
            runtime_scheme::upload_cloud_package(state, &scheme_key).await,
        )),
        Job::DownloadCloudPackage { id } => Ok(JobOutput::Action(
            runtime_scheme::download_cloud_package(state, &id).await,
        )),
        Job::DeleteCloudPackage { id } => Ok(JobOutput::Action(
            runtime_scheme::delete_cloud_package(state, &id).await,
        )),
        Job::ManageAddon {
            id,
            install,
            variant,
        } => Ok(JobOutput::Action(
            runtime_scheme::manage_addon(state, &id, install, &variant).await,
        )),
        Job::CheckAddonUpdate { id } => Ok(JobOutput::Action(
            runtime_scheme::check_addon_update(state, &id).await,
        )),
        Job::ManageGrammarModel { model_id, install } => Ok(JobOutput::Action(
            runtime_scheme::manage_grammar_model(state, &model_id, install).await,
        )),
        Job::SetPackageGrammarModel {
            package_key,
            schema_id,
            model_id,
        } => Ok(JobOutput::Action(
            runtime_scheme::set_package_grammar_model(state, &package_key, &schema_id, &model_id)
                .await,
        )),
        Job::SetPackageReranker {
            package_key,
            schema_id,
            model_id,
            enabled,
        } => Ok(JobOutput::Action(
            runtime_scheme::set_package_reranker(
                state,
                &package_key,
                &schema_id,
                &model_id,
                enabled,
            )
            .await,
        )),
        Job::SetSchemaModelParameter {
            package_key,
            schema_id,
            model_id,
            param_key,
            param_value,
            reset_all,
        } => Ok(JobOutput::Action(
            runtime_scheme::set_schema_model_parameter(
                state,
                &package_key,
                &schema_id,
                &model_id,
                &param_key,
                param_value,
                reset_all,
            )
            .await,
        )),
        Job::SaveGrammarParamsBatch {
            package_key,
            schema_id,
            model_id,
            params_json,
        } => Ok(JobOutput::Action(
            runtime_scheme::save_grammar_params_batch(
                state,
                &package_key,
                &schema_id,
                &model_id,
                &params_json,
            )
            .await,
        )),

        // Appearance, Theme Editor & Keyboards
        Job::SetOrientation { orientation } => Ok(JobOutput::Action(
            runtime_skin::set_orientation(state, &orientation),
        )),
        Job::SetColorScheme { scheme } => Ok(JobOutput::Action(runtime_skin::set_color_scheme(
            state, &scheme,
        ))),
        Job::SetFontSize { size } => Ok(JobOutput::Action(runtime_skin::set_font_size(
            state, size,
        ))),
        Job::SetCornerRadius { radius } => Ok(JobOutput::Action(runtime_skin::set_corner_radius(
            state, radius,
        ))),
        Job::SetAccentColor { hex } => Ok(JobOutput::Action(runtime_skin::set_accent_color(
            state, &hex,
        ))),
        Job::SetBackgroundColor { hex } => Ok(JobOutput::Action(
            runtime_skin::set_background_color(state, &hex),
        )),
        Job::UpdateThemeField {
            target,
            path,
            value_json,
            label,
        } => Ok(JobOutput::Action(runtime_skin::update_theme_field(
            state,
            &target,
            &path,
            &value_json,
            &label,
        ))),
        Job::ImportThemeBackground {
            target,
            scope,
            path,
        } => Ok(JobOutput::Action(
            runtime_skin::import_theme_background(state, &target, &scope, &path).await,
        )),
        Job::ApplyTheme { id } => Ok(JobOutput::Action(runtime_skin::apply_theme(state, &id))),
        Job::DuplicateTheme { id } => {
            Ok(JobOutput::Action(runtime_skin::duplicate_theme(state, &id)))
        }
        Job::RenameTheme { id, new_name } => Ok(JobOutput::Action(runtime_skin::rename_theme(
            state, &id, &new_name,
        ))),
        Job::DeleteTheme { id } => Ok(JobOutput::Action(runtime_skin::delete_theme(state, &id))),
        Job::ToggleHiddenPreset { id, hide } => Ok(JobOutput::Action(
            runtime_skin::toggle_hidden_preset(state, &id, hide),
        )),
        Job::RestoreAllHiddenPresets => Ok(JobOutput::Action(
            runtime_skin::restore_all_hidden_presets(state),
        )),
        Job::ExportTheme { id } => Ok(JobOutput::Action(runtime_skin::export_theme(state, &id))),
        Job::ImportTheme { text, overwrite } => Ok(JobOutput::Action(runtime_skin::import_theme(
            state, &text, overwrite,
        ))),
        Job::ExportThemeFile { id } => Ok(JobOutput::Action(
            runtime_skin::export_theme_file(state, &id).await,
        )),
        Job::ImportThemeFile { path, overwrite } => Ok(JobOutput::Action(
            runtime_skin::import_theme_file(state, &path, overwrite).await,
        )),
        Job::ApplyKeyboard { id } => Ok(JobOutput::Action(runtime_skin::apply_keyboard(state, &id))),
        Job::DuplicateKeyboard { id } => Ok(JobOutput::Action(runtime_skin::duplicate_keyboard(
            state, &id,
        ))),
        Job::RenameKeyboard { id, new_name } => Ok(JobOutput::Action(
            runtime_skin::rename_keyboard(state, &id, &new_name),
        )),
        Job::DeleteKeyboard { id } => {
            Ok(JobOutput::Action(runtime_skin::delete_keyboard(state, &id)))
        }
        Job::SaveKeyboardDoc {
            id,
            layout_json,
            apply,
        } => Ok(JobOutput::Action(runtime_skin::save_keyboard_doc(
            state,
            &id,
            &layout_json,
            apply,
        ))),
        Job::MutateKeyboardDoc {
            id,
            layer,
            row_idx,
            col_idx,
            op,
            payload_json,
        } => Ok(JobOutput::Action(runtime_skin::mutate_keyboard_doc(
            state,
            &id,
            &layer,
            row_idx,
            col_idx,
            &op,
            &payload_json,
        ))),
        Job::ExportKeyboardFile { id } => Ok(JobOutput::Action(
            runtime_skin::export_keyboard_file(state, &id).await,
        )),
        Job::ImportKeyboardFile { path, overwrite } => Ok(JobOutput::Action(
            runtime_skin::import_keyboard_file(state, &path, overwrite).await,
        )),

        // Library, Account, User Words & Dictionary
        Job::AccountLogin { name, password } => Ok(JobOutput::Action(
            runtime_library::account_login(state, &name, &password).await,
        )),
        Job::AccountLogout => Ok(JobOutput::Action(runtime_library::account_logout(state).await)),
        Job::AccountSyncUserDict => Ok(JobOutput::Action(
            runtime_library::account_sync_user_dict(state).await,
        )),
        Job::ConfirmUserDictSync { confirm } => Ok(JobOutput::Action(
            runtime_library::confirm_user_dict_sync(state, confirm).await,
        )),
        Job::UploadSchemeProfile => Ok(JobOutput::Action(
            runtime_library::upload_scheme_profile(state).await,
        )),
        Job::FetchAndApplySchemeProfile => Ok(JobOutput::Action(
            runtime_library::fetch_and_apply_scheme_profile(state).await,
        )),
        Job::SetContributionEnabled { enabled } => Ok(JobOutput::Action(
            runtime_library::set_contribution_enabled(state, enabled).await,
        )),
        Job::SetFollowAccountSync { enabled } => Ok(JobOutput::Action(
            runtime_library::set_follow_account_sync(state, enabled),
        )),
        Job::SetReduceMotion { enabled } => Ok(JobOutput::Action(
            runtime_library::set_reduce_motion(state, enabled),
        )),
        Job::AddUserWord {
            scheme,
            word,
            code,
            weight,
        } => Ok(JobOutput::Action(
            runtime_library::add_user_word(state, &scheme, &word, &code, &weight).await,
        )),
        Job::AddUserWordsBatch { scheme, text } => Ok(JobOutput::Action(
            runtime_library::add_user_words_batch(state, &scheme, &text).await,
        )),
        Job::UpdateUserWord {
            scheme,
            id,
            expected_word,
            expected_code,
            word,
            code,
            weight,
        } => Ok(JobOutput::Action(
            runtime_library::update_user_word(
                state,
                &scheme,
                id,
                &expected_word,
                &expected_code,
                &word,
                &code,
                &weight,
            )
            .await,
        )),
        Job::DeleteUserWord {
            scheme,
            id,
            word,
            code,
        } => Ok(JobOutput::Action(
            runtime_library::delete_user_word(state, &scheme, id, &word, &code).await,
        )),
        Job::SetUserWordRemoved {
            scheme,
            word,
            code,
            remove,
        } => Ok(JobOutput::Action(
            runtime_library::set_user_word_removed(state, &scheme, &word, &code, remove).await,
        )),
        Job::CompareUserWords { scheme } => Ok(JobOutput::Action(
            runtime_library::compare_user_words(state, &scheme).await,
        )),
        Job::LookupCandidateCodes {
            package,
            schema,
            word,
        } => Ok(JobOutput::Action(runtime_library::candidate_codes(
            state, &package, &schema, &word,
        ))),
        Job::EditDictionaryEntry {
            package,
            schema,
            old_code,
            old_word,
            new_code,
            replacement_word,
            restore,
        } => Ok(JobOutput::Action(
            runtime_library::edit_dictionary_entry(
                state,
                &package,
                &schema,
                &old_code,
                &old_word,
                &new_code,
                &replacement_word,
                restore,
            )
            .await,
        )),
        Job::EditDictChain {
            package,
            schema,
            code,
            op,
            word,
            target_code,
            replacement_word,
        } => Ok(JobOutput::Action(
            runtime_library::edit_dict_chain(
                state,
                &package,
                &schema,
                &code,
                &op,
                &word,
                &target_code,
                &replacement_word,
            )
            .await,
        )),
        Job::PrepareWordSubmission {
            package,
            schema,
            words_json,
        } => Ok(JobOutput::Action(
            runtime_library::prepare_word_submission(state, &package, &schema, &words_json).await,
        )),
        Job::ConfirmWordSubmission => Ok(JobOutput::Action(
            runtime_library::confirm_word_submission(state).await,
        )),
        Job::ClearSubmissionPreview => Ok(JobOutput::Action(
            runtime_library::clear_submission_preview(state),
        )),
        Job::SubmitContributionDraft { index } => Ok(JobOutput::Action(
            runtime_library::submit_contribution_draft(state, index).await,
        )),
        Job::DeployActivePackage { package_key } => Ok(JobOutput::Action(
            runtime_library::deploy_active_package(state, &package_key).await,
        )),
        Job::MigrateToIsolated => Ok(JobOutput::Action(
            runtime_scheme::migrate_to_isolated(state).await,
        )),
        Job::DismissSchemeUpdate {
            scheme_key,
            version,
        } => Ok(JobOutput::Action(runtime_scheme::dismiss_scheme_update(
            state,
            &scheme_key,
            &version,
        ))),
        Job::SetSchemeSyncEnabled {
            scheme_key,
            enabled,
        } => Ok(JobOutput::Action(runtime_scheme::set_scheme_sync_enabled(
            state,
            &scheme_key,
            enabled,
        ))),
        Job::InspectLocalScheme { path, pick_folder } => Ok(JobOutput::Action(
            runtime_scheme::inspect_local_scheme_source(state, &path, pick_folder).await,
        )),
        Job::ImportLocalSchemeGroups {
            selected_groups_csv,
            display_name,
        } => Ok(JobOutput::Action(
            runtime_scheme::import_local_scheme_groups(state, &selected_groups_csv, &display_name)
                .await,
        )),
        Job::ClearLocalImport => Ok(JobOutput::Action(runtime_scheme::clear_local_import(state))),
        Job::ExportKeyboard { id } => {
            Ok(JobOutput::Action(runtime_skin::export_keyboard(state, &id)))
        }
        Job::ImportKeyboard { text, overwrite } => Ok(JobOutput::Action(
            runtime_skin::import_keyboard(state, &text, overwrite),
        )),
        Job::CopyToClipboard { text } => Ok(JobOutput::Action(copy_to_clipboard(&text))),

        // About & Logs
        Job::CheckAppUpdate => Ok(JobOutput::Action(check_app_update(state).await)),
        Job::SetAppUpdatePrereleases { enabled } => Ok(JobOutput::Action(
            set_app_update_prereleases(state, enabled).await,
        )),
        Job::DownloadAppUpdate { version } => Ok(JobOutput::Action(
            download_app_update(state, &version).await,
        )),
        Job::OpenAppUpdate { version, restart } => Ok(JobOutput::Action(
            open_app_update(state, &version, restart).await,
        )),
        Job::OpenExternalUrl { url } => Ok(JobOutput::Action(open_external_url(&url))),
        Job::UninstallKeytao { clear_user_data } => Ok(JobOutput::Action(
            uninstall_keytao(state, clear_user_data).await,
        )),
        Job::SetLogSettings { enabled, level } => Ok(JobOutput::Action(
            set_log_settings(state, enabled, &level).await,
        )),
        Job::ClearLogs => Ok(JobOutput::Action(clear_logs(state).await)),
    }
}

// ---------------------------------------------------------------------------
// Shared Read Sources
// ---------------------------------------------------------------------------

pub(crate) fn active_theme_name(state: &RuntimeState) -> String {
    let path = state.host.theme_path();
    keytao_theme::theme_store::list_themes(&path)
        .ok()
        .and_then(|list| list.into_iter().find(|t| t.current).map(|t| t.name))
        .unwrap_or_else(|| "默认".into())
}

fn load_app_palette(state: &RuntimeState, dark: bool) -> AppPaletteModel {
    let scheme = if dark {
        EffectiveColorScheme::Dark
    } else {
        EffectiveColorScheme::Light
    };
    let user_theme_path = state.host.theme_path();
    let resolved = keytao_theme::theme_store::read_current_theme_source(&user_theme_path)
        .ok()
        .flatten()
        .map(|source| keytao_theme::source::resolve_theme_source(&source, scheme))
        .unwrap_or_else(|| {
            keytao_theme::resolve_theme_from_paths_with_system_scheme(
                keytao_theme::default_bundled_theme_path().as_deref(),
                Some(user_theme_path.as_path()),
                scheme,
            )
        });
    palette_from_skin(&resolved, dark, active_theme_name(state))
}

async fn load_summary(state: &RuntimeState) -> AppSummary {
    let root = state.host.root.clone();
    let app_state = state.core.state();

    let local = keytao_app_core::scheme::check_local_schema(&state.core, Some(root.clone())).ok();
    let pending_migration = keytao_core::RuntimeDirs::needs_migration(&root);
    let active_scheme = if pending_migration {
        app_state.active_scheme.clone()
    } else {
        keytao_core::RuntimeDirs::active_package_key(&root)
            .or_else(|| app_state.active_scheme.clone())
    }
    .unwrap_or_default();

    let packages =
        keytao_app_core::packages::list_installed_packages(&state.core).unwrap_or_default();
    let active_pkg = packages.iter().find(|p| p.scheme_key == active_scheme);

    let preferred_engine = keytao_app_core::libjd::input_engine(&root);
    let prefers_libjd =
        preferred_engine == keytao_core::engine_choice::PackageEngine::LibjdEngine;
    let active_libjd_schema = (!active_scheme.is_empty())
        .then(|| keytao_core::libjd::imported_dictionary(&state.core.env().data_dir, &active_scheme))
        .flatten()
        .map(|(_, schema)| schema);
    let using_libjd = prefers_libjd && active_libjd_schema.is_some();

    let schemas = keytao_app_core::ime_settings::get_schemas(state.host.clone()).ok();
    let current_schema_id = if using_libjd {
        active_libjd_schema
            .as_ref()
            .map(|s| s.id.clone())
            .unwrap_or_default()
    } else {
        schemas
            .as_ref()
            .and_then(|s| s.current.clone())
            .unwrap_or_default()
    };
    let current_schema_name = if using_libjd {
        active_libjd_schema
            .as_ref()
            .map(|s| s.name.clone())
            .unwrap_or_default()
    } else {
        schemas
            .as_ref()
            .and_then(|s| {
                s.schemas
                    .iter()
                    .find(|item| item.id == current_schema_id)
                    .map(|item| item.name.clone())
            })
            .unwrap_or_default()
    };

    let active_scheme_name = active_pkg
        .and_then(|p| p.display_name.clone())
        .filter(|s| !s.trim().is_empty())
        .or_else(|| (!current_schema_name.trim().is_empty()).then(|| current_schema_name.clone()))
        .unwrap_or_else(|| active_scheme.clone());

    let active_scheme_version = app_state
        .installed_packages
        .get(&active_scheme)
        .and_then(|p| p.version.clone())
        .or_else(|| active_pkg.and_then(|p| p.version.clone()))
        .or_else(|| local.as_ref().and_then(|l| l.version.clone()))
        .map(|v| v.trim_start_matches('v').to_string())
        .unwrap_or_default();

    let active_logo_uri = active_schema_logo_uri(&root);
    let app_logo = app_logo_uri();
    let active_theme_name = active_theme_name(state);

    let engine = preferred_engine;
    let engine_enabled = keytao_core::engine_choice::is_enabled(&root);
    let libjd_st = keytao_app_core::libjd::libjd_status();
    let libjd_available = libjd_st.available;
    let libjd_version = libjd_st.installed_version.unwrap_or_default();

    #[cfg(target_os = "macos")]
    let (
        macos_installed,
        macos_path,
        macos_msg,
        ime_status_installed,
        ime_status_title,
        ime_status_message,
        ime_status_detail,
    ) = {
        let st = keytao_app_core::ime_status::macos::macos_ime_status(&state.core);
        let path = st.app_path.unwrap_or_default();
        (
            st.installed,
            path.clone(),
            st.message.clone(),
            st.installed,
            "macOS 系统输入法".to_string(),
            st.message,
            path,
        )
    };
    #[cfg(target_os = "windows")]
    let (
        macos_installed,
        macos_path,
        macos_msg,
        ime_status_installed,
        ime_status_title,
        ime_status_message,
        ime_status_detail,
    ) = {
        match keytao_app_core::ime_status::windows::windows_ime_status(state.core.clone()).await {
            Ok(st) => {
                let installed = st.registered && st.registered_dll;
                let detail = st
                    .dll_path
                    .filter(|p| !p.is_empty())
                    .or_else(|| st.user_data_dir.filter(|p| !p.is_empty()))
                    .unwrap_or_default();
                (
                    false,
                    String::new(),
                    String::new(),
                    installed,
                    "Windows TSF 系统输入法".to_string(),
                    st.message,
                    detail,
                )
            }
            Err(err) => (
                false,
                String::new(),
                String::new(),
                false,
                "Windows TSF 系统输入法".to_string(),
                format!("检测失败：{err}"),
                String::new(),
            ),
        }
    };
    #[cfg(target_os = "linux")]
    let (
        macos_installed,
        macos_path,
        macos_msg,
        ime_status_installed,
        ime_status_title,
        ime_status_message,
        ime_status_detail,
    ) = {
        let st = keytao_app_core::ime_status::linux::linux_ime_status(&state.core, &state.host);
        let detail = if !st.command.is_empty() {
            st.command
        } else if st.kde_session {
            "KDE Wayland InputMethod".into()
        } else {
            "Linux Input Method".into()
        };
        (
            false,
            String::new(),
            String::new(),
            st.running || st.kde_configured,
            "Linux 系统输入法".to_string(),
            st.message,
            detail,
        )
    };
    #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
    let (
        macos_installed,
        macos_path,
        macos_msg,
        ime_status_installed,
        ime_status_title,
        ime_status_message,
        ime_status_detail,
    ) = (
        false,
        String::new(),
        String::new(),
        false,
        "系统输入法".to_string(),
        "当前平台状态请查看系统输入法设置".to_string(),
        String::new(),
    );

    // Cross-package quick schema list for Hero quick switcher
    let mut all_installed_schemas = Vec::new();
    for pkg in &packages {
        if prefers_libjd && pkg.scheme_key == "easy_en" {
            continue;
        }
        let pkg_name = pkg
            .display_name
            .clone()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| runtime_scheme::scheme_display_name(&pkg.scheme_key));
        let is_cur_pkg = pkg.scheme_key == active_scheme;
        if let Ok(list) = keytao_app_core::dictionary_editor::package_schemas(
            &state.core,
            &root,
            &pkg.scheme_key,
        ) {
            let mut added = 0usize;
            for sc in list.into_iter().filter(|s| s.selected) {
                added += 1;
                all_installed_schemas.push(SchemaQuickItem {
                    package_key: pkg.scheme_key.clone(),
                    package_name: pkg_name.clone(),
                    active: is_cur_pkg && sc.id == current_schema_id,
                    is_current_package: is_cur_pkg,
                    schema_id: sc.id,
                    schema_name: sc.name,
                });
            }
            if added == 0 {
                all_installed_schemas.push(SchemaQuickItem {
                    package_key: pkg.scheme_key.clone(),
                    package_name: pkg_name.clone(),
                    active: is_cur_pkg,
                    is_current_package: is_cur_pkg,
                    schema_id: String::new(),
                    schema_name: pkg_name,
                });
            }
        }
    }
    all_installed_schemas.sort_by_key(|s| (!s.active, !s.is_current_package, s.package_name.clone()));

    let english_mode = keytao_app_core::ime_settings::get_desktop_english_mode(state.host.clone())
        .ok()
        .map(|m| match m {
            keytao_core::english_mode::EnglishMode::Schema => "schema".to_string(),
            keytao_core::english_mode::EnglishMode::Ascii => "ascii".to_string(),
        })
        .unwrap_or_else(|| "ascii".to_string());

    let (english_switch_key, english_switch_schema_summary) =
        keytao_app_core::ime_settings::get_desktop_english_switch_key(state.host.clone())
            .ok()
            .and_then(|v| serde_json::to_value(v).ok())
            .map(|v| {
                let key = v
                    .get("key")
                    .and_then(|k| k.as_str())
                    .unwrap_or("schema")
                    .to_string();
                let schema_keys: Vec<String> = v
                    .get("schemaKeys")
                    .or_else(|| v.get("schema_keys"))
                    .and_then(|a| a.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|x| x.as_str().map(String::from))
                            .collect()
                    })
                    .unwrap_or_default();
                let summary = if schema_keys.is_empty() {
                    String::new()
                } else {
                    schema_keys.join(" / ")
                };
                (key, summary)
            })
            .unwrap_or_else(|| ("schema".into(), String::new()));

    let page_size = keytao_app_core::ime_settings::read_candidate_page_size(&root).unwrap_or(0);

    let account_name = app_state
        .user
        .as_ref()
        .and_then(|u| {
            u.get("nickname")
                .or_else(|| u.get("username"))
                .or_else(|| u.get("name"))
                .or_else(|| u.get("email"))
                .and_then(|v| v.as_str())
        })
        .unwrap_or_default()
        .to_string();
    let account_role = app_state
        .user
        .as_ref()
        .and_then(|u| u.get("role").and_then(|v| v.as_str()))
        .unwrap_or_default()
        .to_string();
    let account_id = app_state
        .user
        .as_ref()
        .and_then(|u| u.get("id").and_then(|v| v.as_i64()))
        .unwrap_or(0) as f64;
    let contribution_enabled =
        keytao_app_core::submission::contribution_enabled(&state.core).unwrap_or(false);
    let easy_en_ready = keytao_app_core::addon::addon_schema_status(
        &state.core,
        || Ok(root.clone()),
        "easy_en".into(),
    )
    .ok()
    .and_then(|st| serde_json::to_value(st).ok())
    .is_some_and(|v| {
        v.get("installed").and_then(|b| b.as_bool()).unwrap_or(false)
            && v.get("deployed").and_then(|b| b.as_bool()).unwrap_or(false)
    });
    let sync_state = keytao_app_core::scheme_sync::sync_state(&state.core);
    let follow_account_sync = sync_state
        .get("followAccountSync")
        .or_else(|| sync_state.get("follow_account_sync"))
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let reduce_motion = app_state.reduce_motion;

    AppSummary {
        platform: std::env::consts::OS.to_string(),
        app_version: APP_VERSION.to_string(),
        user_root: root.to_string_lossy().into_owned(),
        installed: local.as_ref().is_some_and(|l| l.installed)
            || using_libjd
            || active_pkg.is_some(),
        deployed: if prefers_libjd {
            using_libjd
        } else {
            local.as_ref().is_some_and(|l| l.deployed)
        },
        active_scheme,
        active_scheme_name,
        active_scheme_version,
        active_logo_uri,
        app_logo_uri: app_logo,
        active_theme_name,
        current_schema_id,
        current_schema_name,
        deploy_warning: if prefers_libjd {
            String::new()
        } else {
            local
                .as_ref()
                .and_then(|l| l.deploy_warning.clone())
                .unwrap_or_default()
        },
        input_engine: engine.as_str().to_string(),
        using_libjd,
        engine_enabled,
        libjd_available,
        libjd_version,
        migration_pending: pending_migration,
        macos_ime_installed: macos_installed,
        macos_ime_path: macos_path,
        macos_ime_message: macos_msg,
        ime_status_installed,
        ime_status_title,
        ime_status_message,
        ime_status_detail,
        english_mode,
        easy_en_ready,
        english_switch_key,
        english_switch_schema_summary,
        candidate_page_size: page_size as f64,
        account_name,
        account_role,
        account_id,
        contribution_enabled,
        follow_account_sync,
        reduce_motion,
        all_installed_schemas,
    }
}

fn load_schemas(state: &RuntimeState) -> Vec<SchemaItem> {
    let root = &state.host.root;
    if keytao_app_core::libjd::input_engine(root)
        == keytao_core::engine_choice::PackageEngine::LibjdEngine
    {
        if let Some(active_pkg) = keytao_core::engine_choice::active_package(root) {
            let current =
                keytao_core::libjd::imported_dictionary(&state.core.env().data_dir, &active_pkg)
                    .map(|(_, s)| s.id)
                    .unwrap_or_default();
            if let Ok(list) = keytao_app_core::dictionary_editor::package_schemas(
                &state.core,
                root,
                &active_pkg,
            ) {
                let selected_list: Vec<SchemaItem> = list
                    .into_iter()
                    .filter(|s| s.selected)
                    .map(|s| SchemaItem {
                        selected: s.id == current,
                        id: s.id,
                        name: s.name,
                    })
                    .collect();
                if !selected_list.is_empty() {
                    return selected_list;
                }
            }
        }
    }
    let Ok(list) = keytao_app_core::ime_settings::get_schemas(state.host.clone()) else {
        return Vec::new();
    };
    let current = list.current.unwrap_or_default();
    list.schemas
        .into_iter()
        .map(|s| SchemaItem {
            selected: s.id == current,
            id: s.id,
            name: s.name,
        })
        .collect()
}

fn load_switches(state: &RuntimeState) -> Vec<SchemaSwitch> {
    let Ok(items) = keytao_app_core::ime_settings::get_schema_switches(state.host.clone()) else {
        return Vec::new();
    };
    items
        .into_iter()
        .map(|sw| {
            let is_choice = sw.options.len() >= 2;
            let options = if is_choice {
                if sw.states.len() == sw.options.len() {
                    sw.states.clone()
                } else {
                    sw.options.clone()
                }
            } else {
                Vec::new()
            };
            let off_label = sw.states.first().cloned().unwrap_or_else(|| "关闭".into());
            let on_label = sw.states.get(1).cloned().unwrap_or_else(|| "开启".into());
            let label = if is_choice {
                options.join(" / ")
            } else {
                format!("{off_label} / {on_label}")
            };
            SchemaSwitch {
                schema_id: sw.schema_id,
                name: sw.name,
                label,
                value: sw.value as f64,
                enabled: sw.value > 0,
                on_label,
                off_label,
                is_choice,
                options,
            }
        })
        .collect()
}

fn load_mobile_key_sounds(state: &RuntimeState) -> MobileKeySoundModel {
    let s = keytao_app_core::ime_settings::read_mobile_key_sound_settings_from_root(
        &state.host.root,
        String::new(),
    );
    if state.host.root.is_dir() {
        let _ = keytao_app_core::ime_settings::ensure_builtin_key_sounds_materialized(
            &state.host.root,
            "system",
        );
        if keytao_app_core::ime_settings::is_synthesizable_key_sound_profile(&s.profile) {
            let _ = keytao_app_core::ime_settings::ensure_builtin_key_sounds_materialized(
                &state.host.root,
                &s.profile,
            );
        }
    }
    let library = s
        .library
        .into_iter()
        .map(|item| {
            let size_label = if item.size_bytes >= 1024 * 1024 {
                format!("{:.1} MB", item.size_bytes as f64 / (1024.0 * 1024.0))
            } else {
                format!("{} KB", ((item.size_bytes + 1023) / 1024).max(1))
            };
            KeySoundLibraryItem {
                filename: item.filename,
                name: item.name,
                size_label,
            }
        })
        .collect();
    MobileKeySoundModel {
        enabled: s.enabled,
        volume: s.volume as f64,
        profile: s.profile,
        custom_standard: s.custom_standard.unwrap_or_default(),
        custom_delete: s.custom_delete.unwrap_or_default(),
        custom_space: s.custom_space.unwrap_or_default(),
        custom_return: s.custom_return.unwrap_or_default(),
        library,
        sounds_dir: s.sounds_dir,
        message: s.message,
    }
}

pub(crate) fn load_ime_ui(state: &RuntimeState) -> ImeUiConfig {
    if !state.host.uses_default_root() {
        return default_ime_ui_config();
    }
    let Ok(s) = keytao_app_core::ime_settings::get_ime_ui_settings() else {
        return default_ime_ui_config();
    };
    let resolved = keytao_theme::resolve_theme_from_paths_with_system_scheme(
        keytao_theme::default_bundled_theme_path().as_deref(),
        Some(state.host.theme_path().as_path()),
        EffectiveColorScheme::Light,
    );
    let panel_material = match resolved.panel.material {
        PanelMaterial::Flat => "flat",
        PanelMaterial::Frosted => "frosted",
        PanelMaterial::Liquid => "liquid",
    }
    .to_string();
    let font_family = resolved.font.family.unwrap_or_default();
    let panel_bg_image_id = resolved.panel.background_image.unwrap_or_default();

    ImeUiConfig {
        color_scheme: match s.color_scheme {
            UiColorScheme::Auto => "auto".into(),
            UiColorScheme::Light => "light".into(),
            UiColorScheme::Dark => "dark".into(),
        },
        orientation: match s.orientation {
            PanelOrientation::Horizontal => "horizontal".into(),
            PanelOrientation::Vertical => "vertical".into(),
        },
        font_size: s.font_size as f64,
        corner_radius: s.corner_radius.unwrap_or(12.0) as f64,
        accent_color: if s.accent_color.is_empty() {
            "#2563EB".into()
        } else {
            s.accent_color
        },
        background_color: s.background_color,
        panel_material,
        font_family,
        panel_bg_image_id,
        embedded_composition: s.embedded_composition,
        hide_candidate_panel: s.hide_candidate_panel,
        show_tray_mode_indicator: s.show_tray_mode_indicator,
        max_width: s.candidate_panel_max_width.unwrap_or(640.0) as f64,
    }
}

fn default_ime_ui_config() -> ImeUiConfig {
    ImeUiConfig {
        color_scheme: "auto".into(),
        orientation: "horizontal".into(),
        font_size: 16.0,
        corner_radius: 12.0,
        accent_color: "#2563EB".into(),
        background_color: String::new(),
        panel_material: "flat".into(),
        font_family: String::new(),
        panel_bg_image_id: String::new(),
        embedded_composition: false,
        hide_candidate_panel: false,
        show_tray_mode_indicator: true,
        max_width: 640.0,
    }
}

fn format_epoch_ms(ms: u64) -> String {
    let secs = if ms > 10_000_000_000 { ms / 1000 } else { ms } as i64;
    // Civil date from Unix seconds (Howard Hinnant's algorithm, UTC+8)
    let local = secs + 8 * 3600;
    let days = local.div_euclid(86400);
    let rem = local.rem_euclid(86400);
    let hour = rem / 3600;
    let min = (rem % 3600) / 60;
    let z = days + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = (z - era * 146097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}-{m:02}-{d:02} {hour:02}:{min:02}")
}

fn load_rime_sync(state: &RuntimeState) -> RimeSyncConfig {
    match keytao_app_core::rime_sync::ensure_and_read_ui_settings(&state.core, &state.host.root) {
        Ok(s) => {
            let last_sync_at_label = if s.last_sync_at > 0 {
                format!("上次同步：{}", format_epoch_ms(s.last_sync_at))
            } else {
                "尚未执行 Rime 用户数据同步".into()
            };
            RimeSyncConfig {
                installation_id: s.installation_id,
                sync_dir: s.sync_dir,
                effective_sync_dir: s.effective_sync_dir,
                default_sync_dir: s.default_sync_dir,
                package_sync_dir: s.package_sync_dir,
                last_sync_at_label,
                last_sync_error: s.last_sync_error.unwrap_or_default(),
            }
        }
        Err(_) => RimeSyncConfig::default(),
    }
}

async fn load_orphan_report(state: &RuntimeState) -> OrphanReportModel {
    let _guard = state.install_lock.lock().await;
    let root = &state.host.root;
    let Ok(report) = keytao_app_core::package_orphans::report(&state.core, root) else {
        return OrphanReportModel::default();
    };
    let total_bytes: u64 = report.files.iter().map(|f| f.size).sum();
    let count = report.files.len() + report.kept_backups.len();
    let mut files = Vec::new();
    let mut migration_dirs = Vec::new();
    for f in report.files {
        let is_dir_backup = f.size == 0 && root.join(&f.path).is_dir();
        let item = OrphanFileItem {
            path: f.path,
            sha256: f.sha256,
            size: f.size as f64,
            size_label: if is_dir_backup {
                "备份目录".into()
            } else {
                format_bytes(f.size)
            },
        };
        if is_dir_backup {
            migration_dirs.push(item);
        } else if files.len() < 100 {
            files.push(item);
        }
    }
    let kept_backups = report
        .kept_backups
        .into_iter()
        .map(|b| OrphanFileItem {
            path: b.path,
            sha256: b.backup.clone(),
            size: 0.0,
            size_label: "保留备份".into(),
        })
        .collect();
    OrphanReportModel {
        count: count as f64,
        total_size_label: format_bytes(total_bytes),
        files,
        kept_backups,
        migration_dirs,
    }
}

async fn load_live_preview(state: &'static RuntimeState, page_size: u8) -> LivePreviewResult {
    let size_opt = (1..=10).contains(&page_size).then_some(page_size);
    match keytao_app_core::deploy::preview_candidates(
        &state.core,
        state.host.clone(),
        size_opt,
        #[cfg(target_os = "macos")]
        &state.install_lock,
    )
    .await
    {
        Ok(prev) => LivePreviewResult {
            ok: true,
            preedit: prev.preedit.unwrap_or_else(|| "测试编码".into()),
            page_size: prev.page_size as f64,
            candidates: prev
                .candidates
                .into_iter()
                .map(|c| {
                    if !c.comment.is_empty() {
                        format!("{} ({})", c.text, c.comment)
                    } else {
                        c.text
                    }
                })
                .collect(),
            error: String::new(),
        },
        Err(err) => LivePreviewResult {
            ok: false,
            preedit: String::new(),
            page_size: 0.0,
            candidates: Vec::new(),
            error: err,
        },
    }
}

fn load_versions(state: &RuntimeState) -> VersionsInfo {
    let v = keytao_app_core::component_versions::get_component_versions(
        &state.core,
        &state.host,
        option_env!("RIME_VERSION"),
        option_env!("OPENCC_VERSION"),
    );
    let libjd_st = keytao_app_core::libjd::libjd_status();
    VersionsInfo {
        app_version: v.app_version,
        app_logo_uri: app_logo_uri(),
        librime_version: v.librime_version.unwrap_or_else(|| "内置".into()),
        librime_lua_version: v.librime_lua_version.unwrap_or_else(|| "内置".into()),
        opencc_version: v.opencc_version.unwrap_or_else(|| "内置".into()),
        libjd_version: libjd_st
            .installed_version
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| {
                if libjd_st.available {
                    "内置可用".into()
                } else {
                    "未启用".into()
                }
            }),
        data_dir: state.host.root.to_string_lossy().into_owned(),
    }
}

fn load_app_update(state: &RuntimeState) -> AppUpdateModel {
    let prereleases = keytao_app_core::update::includes_prereleases(&state.core);
    let runtime_str = state.core.runtime().as_str().to_string();
    let channel_str = keytao_app_core::update::update_channel_str(&state.core).to_string();
    if let Some(mut cached) = state
        .last_app_update
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
    {
        if cached.includes_prereleases == prereleases {
            cached.channel = channel_str;
            return cached;
        }
    }
    AppUpdateModel {
        checked: false,
        has_update: false,
        current_version: APP_VERSION.to_string(),
        latest_version: String::new(),
        tag_name: String::new(),
        runtime: runtime_str.clone(),
        current_runtime: runtime_str,
        channel: channel_str,
        install_mode: "link".into(),
        requires_uninstall: false,
        downloaded: false,
        release_url: String::new(),
        includes_prereleases: prereleases,
        message: "点击「检查更新」获取最新构建".into(),
    }
}

async fn load_logs(state: &RuntimeState, source: &str, max_lines: usize) -> LogSnapshot {
    let limit = if max_lines == 0 { 80 } else { max_lines.min(1000) };
    let settings_json =
        keytao_app_core::logs::get_runtime_log_settings(&state.core, &state.host)
            .await
            .ok()
            .and_then(|s| serde_json::to_value(s).ok());
    let enabled = settings_json
        .as_ref()
        .and_then(|v| v.get("enabled").and_then(|b| b.as_bool()))
        .unwrap_or(true);
    let level = settings_json
        .as_ref()
        .and_then(|v| v.get("level").and_then(|s| s.as_str()))
        .unwrap_or("info")
        .to_string();
    let file_count = settings_json
        .as_ref()
        .and_then(|v| v.get("fileCount").and_then(|n| n.as_u64()))
        .unwrap_or(0) as f64;
    let total_bytes = settings_json
        .as_ref()
        .and_then(|v| v.get("totalBytes").and_then(|n| n.as_u64()))
        .unwrap_or(0);
    let log_dir = settings_json
        .as_ref()
        .and_then(|v| v.get("logDir").and_then(|s| s.as_str()))
        .unwrap_or("")
        .to_string();
    let file_entries: Vec<String> = settings_json
        .as_ref()
        .and_then(|v| v.get("files").and_then(|a| a.as_array()))
        .map(|arr| {
            arr.iter()
                .filter_map(|item| {
                    let name = item.get("name").and_then(|s| s.as_str())?;
                    let sz = item.get("size").and_then(|n| n.as_u64()).unwrap_or(0);
                    Some(format!("{name} ({})", format_bytes(sz)))
                })
                .collect()
        })
        .unwrap_or_default();

    let src = if source.trim().is_empty() {
        "runtime"
    } else {
        source.trim()
    };

    if src == "runtime" {
        match keytao_app_core::logs::read_runtime_log(&state.core, &state.host, Some(limit)).await {
            Ok(file) => LogSnapshot {
                enabled,
                level,
                source: src.into(),
                line_count: file.lines.len() as f64,
                truncated: file.truncated,
                file_count,
                total_size_label: format_bytes(total_bytes),
                log_dir,
                file_entries,
                lines: file.lines,
            },
            Err(_) => LogSnapshot {
                enabled,
                level,
                source: src.into(),
                line_count: 0.0,
                truncated: false,
                file_count,
                total_size_label: format_bytes(total_bytes),
                log_dir,
                file_entries,
                lines: Vec::new(),
            },
        }
    } else {
        match keytao_app_core::logs::read_debug_logs(&state.core).await {
            Ok(bundle) => {
                let picked = match src {
                    "ime" => Some(bundle.ime),
                    "app" => Some(bundle.app),
                    "macos_ime" => bundle.macos_ime,
                    _ => Some(bundle.app),
                };
                let (lines, truncated) = match picked {
                    Some(file) => {
                        let total = file.lines.len();
                        let sliced = if total > limit {
                            file.lines[total - limit..].to_vec()
                        } else {
                            file.lines
                        };
                        (sliced, file.truncated || total > limit)
                    }
                    None => (Vec::new(), false),
                };
                LogSnapshot {
                    enabled,
                    level,
                    source: src.into(),
                    line_count: lines.len() as f64,
                    truncated,
                    file_count,
                    total_size_label: format_bytes(total_bytes),
                    log_dir,
                    file_entries,
                    lines,
                }
            }
            Err(_) => LogSnapshot {
                enabled,
                level,
                source: src.into(),
                line_count: 0.0,
                truncated: false,
                file_count,
                total_size_label: format_bytes(total_bytes),
                log_dir,
                file_entries,
                lines: Vec::new(),
            },
        }
    }
}

// ---------------------------------------------------------------------------
// Input, Settings, Sync, Orphan, Update & Log Mutations
// ---------------------------------------------------------------------------

async fn deploy_active(state: &RuntimeState) -> ActionResult {
    let _guard = state.install_lock.lock().await;
    let root = &state.host.root;
    if keytao_app_core::libjd::input_engine(root)
        == keytao_core::engine_choice::PackageEngine::LibjdEngine
    {
        #[cfg(target_os = "windows")]
        if !state.host.uses_default_root() {
            return ActionResult {
                ok: false,
                message: "Windows 仅支持在默认用户目录使用 ime-jd 引擎".into(),
            };
        }
        let Some(key) = keytao_core::engine_choice::active_package(root) else {
            return ActionResult {
                ok: false,
                message: "当前没有可转换的 ime-jd 方案".into(),
            };
        };
        if key == "easy_en" {
            return ActionResult {
                ok: false,
                message: "Easy English 仅支持 Rime 引擎，请先切换中文方案".into(),
            };
        }
        let existing_schema_id =
            keytao_core::libjd::imported_dictionary(&state.core.env().data_dir, &key)
                .map(|(_, schema)| schema.id);
        state
            .events
            .begin_for("libjd", &key, &format!("正在转换 {key} 为 ime-jd 词库…"));
        return match keytao_app_core::libjd::import_package(
            &state.core,
            root,
            &key,
            existing_schema_id.as_deref(),
        )
        .await
        {
            Ok(skipped) => {
                let msg = if skipped > 0 {
                    format!("已重新转换 ime-jd 词库（跳过 {skipped} 条不兼容词条）")
                } else {
                    "已重新转换 ime-jd 词库".into()
                };
                state.events.finish(true, &msg);
                ActionResult {
                    ok: true,
                    message: msg,
                }
            }
            Err(err) => {
                let msg = format!("ime-jd 词库转换失败：{err}");
                state.events.finish(false, &msg);
                ActionResult {
                    ok: false,
                    message: msg,
                }
            }
        };
    }

    state.events.begin("deploy", "正在准备 Rime 部署…");
    match state.host.deploy_default().await {
        Ok(result) => {
            let msg = if result.message.trim().is_empty() {
                "部署完成".to_string()
            } else {
                result.message
            };
            state.events.finish(result.success, &msg);
            ActionResult {
                ok: result.success,
                message: msg,
            }
        }
        Err(err) => {
            state.events.finish(false, &err);
            ActionResult {
                ok: false,
                message: format!("部署失败：{err}"),
            }
        }
    }
}

async fn select_schema(state: &RuntimeState, schema_id: &str) -> ActionResult {
    let root = &state.host.root;
    if keytao_app_core::libjd::input_engine(root)
        == keytao_core::engine_choice::PackageEngine::LibjdEngine
    {
        let _guard = state.install_lock.lock().await;
        return switch_libjd_package_and_schema_locked(state, "", Some(schema_id)).await;
    }
    match keytao_app_core::ime_settings::select_schema(state.host.clone(), schema_id) {
        Ok(()) => ActionResult {
            ok: true,
            message: format!("已切换子方案为 {schema_id}"),
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("切换子方案失败：{err}"),
        },
    }
}

async fn switch_libjd_package_and_schema_locked(
    state: &RuntimeState,
    package_key: &str,
    schema_opt: Option<&str>,
) -> ActionResult {
    let root = &state.host.root;
    #[cfg(target_os = "windows")]
    if !state.host.uses_default_root() {
        return ActionResult {
            ok: false,
            message: "Windows 仅支持在默认用户目录使用 ime-jd 引擎".into(),
        };
    }
    let active_pkg = keytao_core::engine_choice::active_package(root)
        .or_else(|| state.core.state().active_scheme.clone())
        .unwrap_or_default();
    let target_pkg = if package_key.trim().is_empty() {
        active_pkg.as_str()
    } else {
        package_key.trim()
    };
    if target_pkg.is_empty() {
        return ActionResult {
            ok: false,
            message: "当前没有可切换的方案包".into(),
        };
    }
    if target_pkg == "easy_en" {
        return ActionResult {
            ok: false,
            message: "Easy English 仅支持 Rime 引擎".into(),
        };
    }

    let existing = keytao_core::libjd::imported_dictionary(&state.core.env().data_dir, target_pkg);
    let already_matches_schema = existing.as_ref().is_some_and(|(_, schema)| {
        schema_opt.is_none_or(|wanted| wanted == schema.id)
    });

    if already_matches_schema {
        if target_pkg == active_pkg {
            return ActionResult {
                ok: true,
                message: format!("已在当前 ime-jd 方案 {target_pkg}"),
            };
        }
        state.events.begin_for(
            "switch_package",
            target_pkg,
            &format!("正在切换至 ime-jd 方案 {target_pkg}…"),
        );
        return match keytao_app_core::deploy::switch_package(&state.core, root, target_pkg).await {
            Ok(()) => {
                let msg = format!("已切换至 ime-jd 方案 {target_pkg}");
                state.events.finish(true, &msg);
                ActionResult {
                    ok: true,
                    message: msg,
                }
            }
            Err(err) => {
                let msg = format!("切换 ime-jd 方案失败：{err}");
                state.events.finish(false, &msg);
                ActionResult {
                    ok: false,
                    message: msg,
                }
            }
        };
    }

    state.events.begin_for(
        "libjd",
        target_pkg,
        &format!("正在转换 {target_pkg} 为 ime-jd 词库…"),
    );
    match keytao_app_core::libjd::import_package(&state.core, root, target_pkg, schema_opt).await {
        Ok(skipped) => {
            let msg = match (schema_opt, skipped > 0) {
                (Some(sc), true) => {
                    format!("已切换并转换 {target_pkg}（{sc}，跳过 {skipped} 条不兼容词条）")
                }
                (Some(sc), false) => format!("已切换并转换 {target_pkg}（{sc}）为 ime-jd 词库"),
                (None, true) => {
                    format!("已切换并转换 {target_pkg} 为 ime-jd 词库（跳过 {skipped} 条不兼容词条）")
                }
                (None, false) => format!("已切换并转换 {target_pkg} 为 ime-jd 词库"),
            };
            state.events.finish(true, &msg);
            ActionResult {
                ok: true,
                message: msg,
            }
        }
        Err(err) => {
            let msg = format!("ime-jd 词库转换失败：{err}");
            state.events.finish(false, &msg);
            ActionResult {
                ok: false,
                message: msg,
            }
        }
    }
}

async fn switch_package_and_schema(
    state: &RuntimeState,
    package_key: &str,
    schema_id: &str,
) -> ActionResult {
    let _guard = state.install_lock.lock().await;
    let root = &state.host.root;
    let schema_opt = (!schema_id.trim().is_empty()).then_some(schema_id.trim());
    if keytao_app_core::libjd::input_engine(root)
        == keytao_core::engine_choice::PackageEngine::LibjdEngine
    {
        return switch_libjd_package_and_schema_locked(state, package_key, schema_opt).await;
    }

    let active_pkg = keytao_core::RuntimeDirs::active_package_key(root)
        .or_else(|| state.core.state().active_scheme.clone())
        .unwrap_or_default();
    if package_key.trim().is_empty() || package_key == active_pkg {
        let Some(sc) = schema_opt else {
            return ActionResult {
                ok: true,
                message: format!("已在当前方案 {active_pkg}"),
            };
        };
        return match keytao_app_core::ime_settings::select_schema(state.host.clone(), sc) {
            Ok(()) => ActionResult {
                ok: true,
                message: format!("已切换子方案为 {sc}"),
            },
            Err(err) => ActionResult {
                ok: false,
                message: format!("切换子方案失败：{err}"),
            },
        };
    }
    state.events.begin_for(
        "switch_package",
        package_key,
        &format!("正在切换至方案 {package_key}…"),
    );
    match keytao_app_core::deploy::switch_package_with_schema(
        &state.core,
        root,
        package_key,
        schema_opt,
    )
    .await
    {
        Ok(()) => {
            let msg = match schema_opt {
                Some(sc) => format!("已切换至方案 {package_key}（子方案：{sc}）"),
                None => format!("已切换并部署方案 {package_key}"),
            };
            state.events.finish(true, &msg);
            ActionResult {
                ok: true,
                message: msg,
            }
        }
        Err(err) => {
            let msg = format!("切换方案失败：{err}");
            state.events.finish(false, &msg);
            ActionResult {
                ok: false,
                message: msg,
            }
        }
    }
}

fn toggle_switch(
    state: &RuntimeState,
    schema_id: &str,
    name: &str,
    enabled: bool,
) -> ActionResult {
    set_switch_option(state, schema_id, name, if enabled { 1 } else { 0 })
}

fn set_switch_option(
    state: &RuntimeState,
    schema_id: &str,
    name: &str,
    value: i32,
) -> ActionResult {
    let clamped = value.max(0) as usize;
    match keytao_app_core::ime_settings::set_schema_switch(
        state.host.clone(),
        schema_id,
        name,
        clamped,
    ) {
        Ok(_) => ActionResult {
            ok: true,
            message: format!("已更新方案选项 {name}"),
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("更新开关失败：{err}"),
        },
    }
}

async fn set_engine_enabled(state: &RuntimeState, enabled: bool) -> ActionResult {
    let _guard = state.install_lock.lock().await;
    #[cfg(target_os = "macos")]
    let result = keytao_app_core::ime_status::macos::set_input_engine_enabled(
        &state.host.root,
        enabled,
    )
    .await;
    #[cfg(target_os = "windows")]
    let result = {
        let root = state.host.root.clone();
        tokio::task::spawn_blocking(move || {
            keytao_app_core::ime_status::windows::set_input_engine_enabled(&root, enabled)
        })
        .await
        .map_err(|error| error.to_string())
        .and_then(|res| res)
    };
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    let result = keytao_core::engine_choice::set_enabled(&state.host.root, enabled);

    match result {
        Ok(()) => ActionResult {
            ok: true,
            message: if enabled {
                "已启用输入引擎".into()
            } else {
                "已关闭算法输入引擎".into()
            },
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("切换引擎开关失败：{err}"),
        },
    }
}

async fn set_input_engine(state: &RuntimeState, engine: &str) -> ActionResult {
    let _guard = state.install_lock.lock().await;
    let root = &state.host.root;
    #[cfg(target_os = "windows")]
    if engine == "libjd_engine" && !state.host.uses_default_root() {
        return ActionResult {
            ok: false,
            message: "Windows 仅支持在默认用户目录使用 ime-jd 引擎".into(),
        };
    }

    if let Err(err) =
        keytao_app_core::package_migration::ensure_before_write(&state.core, root).await
    {
        return ActionResult {
            ok: false,
            message: format!("切换引擎准备失败：{err}"),
        };
    }

    if engine == "libjd_engine" {
        let active = keytao_core::engine_choice::active_package(root);
        let has_converted = keytao_app_core::packages::list_installed_packages(&state.core)
            .unwrap_or_default()
            .iter()
            .any(|p| keytao_app_core::libjd::imported_package_ready(&state.core, &p.scheme_key));
        if active.as_deref() == Some("easy_en") && !has_converted {
            return ActionResult {
                ok: false,
                message: "请先切换到要转换的中文方案，再选择 ime-jd。".into(),
            };
        }
    }

    let previous = keytao_app_core::libjd::input_engine(root);
    match keytao_app_core::libjd::set_input_engine(&state.core, root, engine) {
        Ok(()) => {
            if engine == "libjd_engine" {
                let active_key = keytao_core::engine_choice::active_package(root);
                let installed_keys: std::collections::HashSet<String> =
                    keytao_app_core::packages::list_installed_packages(&state.core)
                        .unwrap_or_default()
                        .into_iter()
                        .map(|p| p.scheme_key)
                        .collect();
                if let Some(key) = active_key.filter(|k| {
                    k != "easy_en"
                        && installed_keys.contains(k)
                        && !keytao_app_core::libjd::imported_package_ready(&state.core, k)
                }) {
                    state.events.begin_for(
                        "libjd",
                        &key,
                        &format!("正在自动转换 {key} 为 ime-jd 词库…"),
                    );
                    return match keytao_app_core::libjd::import_package(
                        &state.core,
                        root,
                        &key,
                        None,
                    )
                    .await
                    {
                        Ok(skipped) => {
                            let msg = if skipped > 0 {
                                format!(
                                    "已切换为 ime-jd 极速引擎并完成词库转换（跳过 {skipped} 条不兼容词条）"
                                )
                            } else {
                                "已切换为 ime-jd 极速引擎并完成词库转换".into()
                            };
                            state.events.finish(true, &msg);
                            ActionResult {
                                ok: true,
                                message: msg,
                            }
                        }
                        Err(err) => {
                            let msg = format!("已切换引擎偏好，但词库转换失败：{err}");
                            state.events.finish(false, &msg);
                            ActionResult {
                                ok: false,
                                message: msg,
                            }
                        }
                    };
                }
                return ActionResult {
                    ok: true,
                    message: "已切换输入引擎为 ime-jd 极速引擎".into(),
                };
            }

            if let Err(err) =
                keytao_app_core::addon::ensure_easy_english_deployed(&state.core, &state.host).await
            {
                if previous.as_str() != engine {
                    let _ =
                        keytao_app_core::libjd::set_input_engine(&state.core, root, previous.as_str());
                }
                return ActionResult {
                    ok: false,
                    message: format!("切换 Rime 引擎失败：{err}"),
                };
            }
            let local =
                keytao_app_core::scheme::check_local_schema(&state.core, Some(root.clone())).ok();
            let has_active_installed = keytao_core::engine_choice::active_package(root).is_some();
            if has_active_installed && !local.as_ref().is_some_and(|l| l.deployed) {
                state
                    .events
                    .begin("deploy", "已切回 Rime 引擎，正在自动部署当前方案…");
                match state.host.deploy_default().await {
                    Ok(res) => {
                        let msg = if res.success {
                            "已切换输入引擎为 Rime 引擎并完成部署".to_string()
                        } else {
                            res.message
                        };
                        state.events.finish(res.success, &msg);
                        return ActionResult {
                            ok: res.success,
                            message: msg,
                        };
                    }
                    Err(err) => {
                        let msg = format!("已切回 Rime 引擎，但自动部署失败：{err}");
                        state.events.finish(false, &msg);
                        return ActionResult {
                            ok: false,
                            message: msg,
                        };
                    }
                }
            }
            ActionResult {
                ok: true,
                message: "已切换输入引擎为 Rime 引擎".into(),
            }
        }
        Err(err) => ActionResult {
            ok: false,
            message: format!("切换输入引擎失败：{err}"),
        },
    }
}

async fn set_english_mode(state: &RuntimeState, mode: &str) -> ActionResult {
    let parsed_mode = keytao_core::english_mode::EnglishMode::from_setting(mode);
    match keytao_app_core::ime_settings::set_desktop_english_mode(state.host.clone(), parsed_mode)
        .await
    {
        Ok(_) => ActionResult {
            ok: true,
            message: format!(
                "英文模式已切换为 {}",
                if matches!(parsed_mode, keytao_core::english_mode::EnglishMode::Schema) {
                    "方案英文候选 (Easy English)"
                } else {
                    "ASCII 直出"
                }
            ),
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("切换英文模式失败：{err}"),
        },
    }
}

async fn set_english_switch_key(state: &RuntimeState, key: &str) -> ActionResult {
    match keytao_app_core::ime_settings::set_desktop_english_switch_key(
        state.host.clone(),
        key.trim().to_string(),
    )
    .await
    {
        Ok(_) => ActionResult {
            ok: true,
            message: format!("中英切换键已设置为 {}", key.trim()),
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("设置中英切换键失败：{err}"),
        },
    }
}

async fn set_candidate_page_size(state: &RuntimeState, size_text: &str) -> ActionResult {
    let _guard = state.install_lock.lock().await;
    let parsed: Option<u8> = match size_text.trim().parse::<u8>() {
        Ok(0) => None,
        Ok(n) => Some(n),
        Err(_) => {
            return ActionResult {
                ok: false,
                message: format!("无效的候选数：{size_text}"),
            }
        }
    };
    match keytao_app_core::ime_settings::set_candidate_page_size(&state.host.root, parsed) {
        Ok(updated) => {
            let _ = ImeHost::write_reload_stamp(&state.host, &state.host.root);
            let active_pkg = keytao_core::RuntimeDirs::active_package_key(&state.host.root);
            let engine = keytao_core::engine_choice::read(&state.host.root, active_pkg.as_deref());
            if engine.as_str() == "rime" {
                state.events.begin("deploy", "正在应用候选数变更并重新部署 Rime…");
                match state.host.deploy_default().await {
                    Ok(res) => {
                        let msg = match updated {
                            Some(n) => format!("每页候选数已设为 {n} 并完成部署"),
                            None => "每页候选数已恢复方案默认并完成部署".into(),
                        };
                        state.events.finish(res.success, &msg);
                        return ActionResult {
                            ok: res.success,
                            message: if res.success { msg } else { res.message },
                        };
                    }
                    Err(err) => {
                        state.events.finish(false, &err);
                        return ActionResult {
                            ok: false,
                            message: format!("候选数已写入但部署失败：{err}"),
                        };
                    }
                }
            }
            ActionResult {
                ok: true,
                message: match updated {
                    Some(n) => format!("每页候选数已设为 {n}"),
                    None => "每页候选数已恢复方案默认".into(),
                },
            }
        }
        Err(err) => ActionResult {
            ok: false,
            message: format!("设置候选数失败：{err}"),
        },
    }
}

fn set_candidate_max_width(state: &RuntimeState, width: f64) -> ActionResult {
    if !state.host.uses_default_root() {
        return ActionResult {
            ok: false,
            message: "自定义测试目录跳过全局主题写入".into(),
        };
    }
    let val = if width <= 0.0 {
        None
    } else {
        Some((width as f32).clamp(240.0, 1600.0))
    };
    match keytao_app_core::ime_settings::set_ime_candidate_panel_max_width(val) {
        Ok(_) => ActionResult {
            ok: true,
            message: match val {
                Some(w) => format!("候选条最大宽度已设为 {:.0} px", w),
                None => "候选条最大宽度已恢复默认 (640 px)".into(),
            },
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("设置候选条最大宽度失败：{err}"),
        },
    }
}

fn set_embedded_composition(state: &RuntimeState, enabled: bool) -> ActionResult {
    if !state.host.uses_default_root() {
        return ActionResult {
            ok: false,
            message: "自定义测试目录跳过全局主题写入".into(),
        };
    }
    match keytao_app_core::ime_settings::set_ime_embedded_composition(enabled) {
        Ok(_) => ActionResult {
            ok: true,
            message: if enabled {
                "已开启嵌入式编码".into()
            } else {
                "已关闭嵌入式编码".into()
            },
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("设置嵌入式编码失败：{err}"),
        },
    }
}

fn set_hide_candidate_panel(state: &RuntimeState, hide: bool) -> ActionResult {
    if !state.host.uses_default_root() {
        return ActionResult {
            ok: false,
            message: "自定义测试目录跳过全局主题写入".into(),
        };
    }
    match keytao_app_core::ime_settings::set_ime_hide_candidate_panel(hide) {
        Ok(_) => ActionResult {
            ok: true,
            message: if hide {
                "已隐藏候选框".into()
            } else {
                "已显示候选框".into()
            },
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("设置候选框显示失败：{err}"),
        },
    }
}

fn set_show_tray_mode_indicator(state: &RuntimeState, show: bool) -> ActionResult {
    if !state.host.uses_default_root() {
        return ActionResult {
            ok: false,
            message: "自定义测试目录跳过全局主题写入".into(),
        };
    }
    match keytao_app_core::ime_settings::set_ime_show_tray_mode_indicator(show) {
        Ok(_) => ActionResult {
            ok: true,
            message: if show {
                "已开启状态栏中英指示器".into()
            } else {
                "已关闭状态栏中英指示器".into()
            },
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("设置指示器失败：{err}"),
        },
    }
}

async fn save_rime_sync(
    state: &RuntimeState,
    installation_id: &str,
    sync_dir: &str,
) -> ActionResult {
    use keytao_app_core::rime_sync;
    let _guard = state.install_lock.lock().await;
    let root = &state.host.root;
    let dir = sync_dir.trim();
    if !dir.is_empty() && !rime_sync::read_settings(root).is_ok_and(|saved| saved.sync_dir == dir) {
        if let Err(err) = rime_sync::validate_user_sync_dir(Path::new(dir)) {
            return ActionResult {
                ok: false,
                message: format!("同步目录无效：{err}"),
            };
        }
    }
    match rime_sync::save_settings(root, installation_id.trim(), dir) {
        Ok(saved) => {
            if let Err(err) =
                rime_sync::sync_active_runtime_installation_id(root, &saved.installation_id)
            {
                return ActionResult {
                    ok: true,
                    message: format!("已保存 Rime 同步设置（同步当前方案安装 ID 提示：{err}）"),
                };
            }
            ActionResult {
                ok: true,
                message: "已保存 Rime 用户数据同步设置并同步到当前运行方案".into(),
            }
        }
        Err(err) => ActionResult {
            ok: false,
            message: format!("保存同步设置失败：{err}"),
        },
    }
}

async fn pick_rime_sync_dir(state: &RuntimeState) -> ActionResult {
    let picked = match pick_folder_dialog("选择 Rime 用户数据同步目录").await {
        Ok(p) => p,
        Err(msg) => return ActionResult { ok: false, message: msg },
    };
    let cur_id = keytao_app_core::rime_sync::read_settings(&state.host.root)
        .map(|s| s.installation_id)
        .unwrap_or_default();
    save_rime_sync(state, &cur_id, &picked).await
}

async fn new_rime_installation_id(state: &RuntimeState) -> ActionResult {
    use keytao_app_core::rime_sync;
    let _guard = state.install_lock.lock().await;
    let root = &state.host.root;
    let cur_dir = rime_sync::read_settings(root)
        .map(|s| s.sync_dir)
        .unwrap_or_default();
    match rime_sync::new_installation_id() {
        Ok(new_id) => match rime_sync::save_settings(root, &new_id, &cur_dir) {
            Ok(saved) => {
                let _ =
                    rime_sync::sync_active_runtime_installation_id(root, &saved.installation_id);
                ActionResult {
                    ok: true,
                    message: format!("已生成并保存新的安装 ID：{new_id}"),
                }
            }
            Err(err) => ActionResult {
                ok: false,
                message: format!("保存新安装 ID 失败：{err}"),
            },
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("生成安装 ID 失败：{err}"),
        },
    }
}

async fn sync_rime_user_data(
    state: &RuntimeState,
    installation_id: &str,
    sync_dir: &str,
) -> ActionResult {
    use keytao_app_core::rime_sync;
    let _guard = state.install_lock.lock().await;
    let root = &state.host.root;
    let trimmed_id = installation_id.trim();
    let trimmed_dir = sync_dir.trim();
    if !trimmed_id.is_empty() || !trimmed_dir.is_empty() {
        let cur = rime_sync::read_settings(root).ok();
        let effective_id = if trimmed_id.is_empty() {
            cur.as_ref()
                .map(|c| c.installation_id.as_str())
                .unwrap_or("")
        } else {
            trimmed_id
        };
        let effective_dir = if trimmed_dir.is_empty() && cur.is_some() {
            cur.as_ref().map(|c| c.sync_dir.as_str()).unwrap_or("")
        } else {
            trimmed_dir
        };
        let dirty = cur.as_ref().is_none_or(|c| {
            c.installation_id != effective_id || c.sync_dir != effective_dir
        });
        if dirty {
            if !effective_dir.is_empty()
                && !cur.as_ref().is_some_and(|c| c.sync_dir == effective_dir)
            {
                if let Err(err) = rime_sync::validate_user_sync_dir(Path::new(effective_dir)) {
                    return ActionResult {
                        ok: false,
                        message: format!("同步目录无效：{err}"),
                    };
                }
            }
            match rime_sync::save_settings(root, effective_id, effective_dir) {
                Ok(saved) => {
                    let _ = rime_sync::sync_active_runtime_installation_id(
                        root,
                        &saved.installation_id,
                    );
                }
                Err(err) => {
                    return ActionResult {
                        ok: false,
                        message: format!("同步前保存设置失败：{err}"),
                    };
                }
            }
        }
    }
    state.events.begin("rime_sync", "正在同步 Rime 用户词典数据…");
    if let Err(err) = rime_sync::ensure_installation(&state.core, root) {
        let msg = format!("初始化同步配置失败：{err}");
        state.events.finish(false, &msg);
        return ActionResult {
            ok: false,
            message: msg,
        };
    }
    match rime_sync::sync_user_data(state.host.clone()).await {
        Ok(()) => {
            let msg = "Rime 用户数据同步完成".to_string();
            state.events.finish(true, &msg);
            ActionResult {
                ok: true,
                message: msg,
            }
        }
        Err(err) => {
            let msg = format!("Rime 同步失败：{err}");
            state.events.finish(false, &msg);
            ActionResult {
                ok: false,
                message: msg,
            }
        }
    }
}

async fn trash_all_orphans(state: &RuntimeState) -> ActionResult {
    let _guard = state.install_lock.lock().await;
    let Ok(report) = keytao_app_core::package_orphans::report(&state.core, &state.host.root) else {
        return ActionResult {
            ok: false,
            message: "扫描孤立残留文件失败".into(),
        };
    };
    if report.files.is_empty() && report.kept_backups.is_empty() {
        return ActionResult {
            ok: true,
            message: "没有需要清理的孤立残留文件".into(),
        };
    }
    match keytao_app_core::package_orphans::trash_selected_with_backups(
        &state.core,
        &state.host.root,
        &report.files,
        &report.kept_backups,
    ) {
        Ok(moved) => ActionResult {
            ok: true,
            message: format!("已将 {} 个残留文件安全移入废纸篓", moved.len()),
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("清理残留文件失败：{err}"),
        },
    }
}

async fn trash_selected_orphans(
    state: &RuntimeState,
    paths_csv: &str,
    include_kept_backups: bool,
) -> ActionResult {
    let _guard = state.install_lock.lock().await;
    let Ok(report) = keytao_app_core::package_orphans::report(&state.core, &state.host.root) else {
        return ActionResult {
            ok: false,
            message: "扫描孤立残留文件失败".into(),
        };
    };
    let selected_paths: std::collections::HashSet<&str> = paths_csv
        .split('\n')
        .flat_map(|s| s.split(','))
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    let files: Vec<_> = report
        .files
        .into_iter()
        .filter(|f| selected_paths.contains(f.path.as_str()))
        .collect();
    let backups = if include_kept_backups {
        report.kept_backups
    } else {
        report
            .kept_backups
            .into_iter()
            .filter(|b| {
                selected_paths.contains(b.path.as_str())
                    || selected_paths.contains(b.backup.as_str())
            })
            .collect()
    };
    if files.is_empty() && backups.is_empty() {
        return ActionResult {
            ok: false,
            message: "请先勾选要清理的残留文件或备份项".into(),
        };
    }
    match keytao_app_core::package_orphans::trash_selected_with_backups(
        &state.core,
        &state.host.root,
        &files,
        &backups,
    ) {
        Ok(moved) => ActionResult {
            ok: true,
            message: format!("已将选中的 {} 个残留项安全移入废纸篓", moved.len()),
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("清理选中残留失败：{err}"),
        },
    }
}

fn set_mobile_key_sounds(
    state: &RuntimeState,
    enabled: bool,
    volume: u8,
    profile: &str,
) -> ActionResult {
    match keytao_app_core::ime_settings::save_mobile_key_sound_settings_at(
        &state.host.root,
        enabled,
        volume,
        profile,
    ) {
        Ok(saved) => ActionResult {
            ok: true,
            message: saved.message,
        },
        Err(err) => ActionResult {
            ok: false,
            message: err,
        },
    }
}

pub(crate) async fn pick_file_dialog(prompt: &str, exts: &[&str]) -> Result<String, String> {
    let prompt_owned = prompt.to_string();
    let exts_owned: Vec<String> = exts.iter().map(|s| s.to_string()).collect();
    let picked = tokio::task::spawn_blocking(move || -> Option<String> {
        #[cfg(target_os = "macos")]
        {
            let escaped = prompt_owned.replace('\\', "\\\\").replace('"', "\\\"");
            let script = if exts_owned.is_empty() {
                format!(r#"POSIX path of (choose file with prompt "{escaped}")"#)
            } else {
                let types = exts_owned
                    .iter()
                    .map(|e| format!(r#""{}""#, e.trim_start_matches('.')))
                    .collect::<Vec<_>>()
                    .join(", ");
                format!(
                    r#"POSIX path of (choose file with prompt "{escaped}" of type {{{types}}})"#
                )
            };
            return std::process::Command::new("osascript")
                .arg("-e")
                .arg(script)
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .filter(|s| !s.is_empty());
        }
        #[cfg(target_os = "linux")]
        {
            let mut cmd = std::process::Command::new("zenity");
            cmd.args(["--file-selection", "--title", &prompt_owned]);
            if !exts_owned.is_empty() {
                let filter = exts_owned
                    .iter()
                    .map(|e| format!("*.{}", e.trim_start_matches('.')))
                    .collect::<Vec<_>>()
                    .join(" ");
                cmd.arg(format!("--file-filter={filter}"));
            }
            if let Ok(out) = cmd.output() {
                if out.status.success() {
                    let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
                    if !s.is_empty() {
                        return Some(s);
                    }
                }
            }
            let filter_kde = if exts_owned.is_empty() {
                "*".to_string()
            } else {
                exts_owned
                    .iter()
                    .map(|e| format!("*.{}", e.trim_start_matches('.')))
                    .collect::<Vec<_>>()
                    .join(" ")
            };
            return std::process::Command::new("kdialog")
                .args(["--getopenfilename", ".", &filter_kde, "--title", &prompt_owned])
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .filter(|s| !s.is_empty());
        }
        #[cfg(windows)]
        {
            let filter = if exts_owned.is_empty() {
                "All Files (*.*)|*.*".to_string()
            } else {
                let pats = exts_owned
                    .iter()
                    .map(|e| format!("*.{}", e.trim_start_matches('.')))
                    .collect::<Vec<_>>()
                    .join(";");
                format!("Files ({pats})|{pats}|All Files (*.*)|*.*")
            };
            let title = prompt_owned.replace('\'', "''");
            let ps = format!(
                "Add-Type -AssemblyName System.Windows.Forms; $d = New-Object System.Windows.Forms.OpenFileDialog; $d.Title = '{title}'; $d.Filter = '{filter}'; if ($d.ShowDialog() -eq 'OK') {{ Write-Output $d.FileName }}"
            );
            return std::process::Command::new("powershell")
                .args(["-NoProfile", "-STA", "-Command", &ps])
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .filter(|s| !s.is_empty());
        }
        #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
        {
            let _ = (prompt_owned, exts_owned);
            None
        }
    })
    .await
    .ok()
    .flatten()
    .unwrap_or_default();
    if picked.is_empty() {
        Err("已取消选择文件".into())
    } else {
        Ok(picked)
    }
}

pub(crate) async fn pick_folder_dialog(prompt: &str) -> Result<String, String> {
    let prompt_owned = prompt.to_string();
    let picked = tokio::task::spawn_blocking(move || -> Option<String> {
        #[cfg(target_os = "macos")]
        {
            let escaped = prompt_owned.replace('\\', "\\\\").replace('"', "\\\"");
            let script = format!(r#"POSIX path of (choose folder with prompt "{escaped}")"#);
            return std::process::Command::new("osascript")
                .arg("-e")
                .arg(script)
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .filter(|s| !s.is_empty());
        }
        #[cfg(target_os = "linux")]
        {
            if let Ok(out) = std::process::Command::new("zenity")
                .args(["--file-selection", "--directory", "--title", &prompt_owned])
                .output()
            {
                if out.status.success() {
                    let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
                    if !s.is_empty() {
                        return Some(s);
                    }
                }
            }
            return std::process::Command::new("kdialog")
                .args(["--getexistingdirectory", ".", "--title", &prompt_owned])
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .filter(|s| !s.is_empty());
        }
        #[cfg(windows)]
        {
            let title = prompt_owned.replace('\'', "''");
            let ps = format!(
                "Add-Type -AssemblyName System.Windows.Forms; $d = New-Object System.Windows.Forms.FolderBrowserDialog; $d.Description = '{title}'; if ($d.ShowDialog() -eq 'OK') {{ Write-Output $d.SelectedPath }}"
            );
            return std::process::Command::new("powershell")
                .args(["-NoProfile", "-STA", "-Command", &ps])
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .filter(|s| !s.is_empty());
        }
        #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
        {
            let _ = prompt_owned;
            None
        }
    })
    .await
    .ok()
    .flatten()
    .unwrap_or_default();
    if picked.is_empty() {
        Err("已取消选择目录".into())
    } else {
        Ok(picked)
    }
}

pub(crate) async fn save_file_dialog(prompt: &str, default_name: &str) -> Result<String, String> {
    let prompt_owned = prompt.to_string();
    let name_owned = default_name.to_string();
    let picked = tokio::task::spawn_blocking(move || -> Option<String> {
        #[cfg(target_os = "macos")]
        {
            let p_esc = prompt_owned.replace('\\', "\\\\").replace('"', "\\\"");
            let n_esc = name_owned.replace('\\', "\\\\").replace('"', "\\\"");
            let script = format!(
                r#"POSIX path of (choose file name with prompt "{p_esc}" default name "{n_esc}")"#
            );
            return std::process::Command::new("osascript")
                .arg("-e")
                .arg(script)
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .filter(|s| !s.is_empty());
        }
        #[cfg(target_os = "linux")]
        {
            if let Ok(out) = std::process::Command::new("zenity")
                .args([
                    "--file-selection",
                    "--save",
                    "--confirm-overwrite",
                    "--title",
                    &prompt_owned,
                    "--filename",
                    &name_owned,
                ])
                .output()
            {
                if out.status.success() {
                    let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
                    if !s.is_empty() {
                        return Some(s);
                    }
                }
            }
            return std::process::Command::new("kdialog")
                .args(["--getsavefilename", &name_owned, "--title", &prompt_owned])
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .filter(|s| !s.is_empty());
        }
        #[cfg(windows)]
        {
            let title = prompt_owned.replace('\'', "''");
            let fname = name_owned.replace('\'', "''");
            let ps = format!(
                "Add-Type -AssemblyName System.Windows.Forms; $d = New-Object System.Windows.Forms.SaveFileDialog; $d.Title = '{title}'; $d.FileName = '{fname}'; if ($d.ShowDialog() -eq 'OK') {{ Write-Output $d.FileName }}"
            );
            return std::process::Command::new("powershell")
                .args(["-NoProfile", "-STA", "-Command", &ps])
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .filter(|s| !s.is_empty());
        }
        #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
        {
            let _ = (prompt_owned, name_owned);
            None
        }
    })
    .await
    .ok()
    .flatten()
    .unwrap_or_default();
    if picked.is_empty() {
        Err("已取消保存文件".into())
    } else {
        Ok(picked)
    }
}

pub(crate) fn open_directory_in_os(path: &Path) -> ActionResult {
    let target = if path.exists() {
        path.to_path_buf()
    } else if let Some(parent) = path.parent().filter(|p| p.exists()) {
        parent.to_path_buf()
    } else {
        let _ = std::fs::create_dir_all(path);
        path.to_path_buf()
    };
    #[cfg(target_os = "macos")]
    let launch = std::process::Command::new("open").arg(&target).spawn();
    #[cfg(target_os = "linux")]
    let launch = std::process::Command::new("xdg-open").arg(&target).spawn();
    #[cfg(windows)]
    let launch = std::process::Command::new("explorer").arg(&target).spawn();
    #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
    let launch: std::io::Result<std::process::Child> = Err(std::io::Error::new(
        std::io::ErrorKind::Unsupported,
        "当前平台不支持打开系统文件管理器",
    ));
    match launch {
        Ok(_) => ActionResult {
            ok: true,
            message: format!("已打开目录：{}", target.display()),
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("打开目录失败：{err}"),
        },
    }
}

fn open_directory(state: &RuntimeState, kind: &str, arg: &str) -> ActionResult {
    let root = &state.host.root;
    match kind {
        "user_root" => open_directory_in_os(root),
        "themes" => {
            let dir = state
                .host
                .theme_path()
                .parent()
                .map(|p| p.join("themes"))
                .unwrap_or_else(|| root.join("themes"));
            open_directory_in_os(&dir)
        }
        "keyboards" => {
            let dir = state
                .host
                .keyboard_path()
                .parent()
                .map(|p| p.join("keyboards"))
                .unwrap_or_else(|| root.join("keyboards"));
            open_directory_in_os(&dir)
        }
        "logs" => open_directory_in_os(&root.join("logs")),
        "migrations" => open_directory_in_os(&root.join("migrations")),
        "rime_sync" => {
            let target = if !arg.trim().is_empty() {
                PathBuf::from(arg.trim())
            } else {
                keytao_app_core::rime_sync::ensure_and_read_ui_settings(&state.core, root)
                    .ok()
                    .map(|s| PathBuf::from(s.effective_sync_dir))
                    .unwrap_or_else(|| root.join("sync"))
            };
            open_directory_in_os(&target)
        }
        "scheme" => runtime_scheme::open_scheme_dir(state, arg),
        "path" if !arg.trim().is_empty() => open_directory_in_os(Path::new(arg.trim())),
        _ => open_directory_in_os(root),
    }
}

async fn pick_key_sound_file_if_empty(source_path: &str) -> Result<String, String> {
    let trimmed = source_path.trim();
    if !trimmed.is_empty() {
        return Ok(trimmed.to_string());
    }
    pick_file_dialog(
        "选择移动端键盘按键音效文件（wav/mp3/m4a/caf/ogg）",
        &["wav", "mp3", "m4a", "caf", "ogg"],
    )
    .await
}

async fn upload_key_sound_to_library(state: &RuntimeState, source_path: &str) -> ActionResult {
    let resolved = match pick_key_sound_file_if_empty(source_path).await {
        Ok(p) => p,
        Err(msg) => return ActionResult { ok: false, message: msg },
    };
    match keytao_app_core::ime_settings::add_custom_key_sound_to_library_at(
        &state.host.root,
        Path::new(&resolved),
        None,
    ) {
        Ok(saved) => ActionResult { ok: true, message: saved.message },
        Err(err) => ActionResult { ok: false, message: err },
    }
}

fn delete_key_sound_from_library(state: &RuntimeState, filename: &str) -> ActionResult {
    match keytao_app_core::ime_settings::delete_custom_key_sound_from_library_at(
        &state.host.root,
        filename,
    ) {
        Ok(saved) => ActionResult { ok: true, message: saved.message },
        Err(err) => ActionResult { ok: false, message: err },
    }
}

fn set_key_sound_slot(state: &RuntimeState, slot: &str, selection: &str) -> ActionResult {
    match keytao_app_core::ime_settings::set_mobile_key_sound_slot_at(
        &state.host.root,
        slot,
        selection,
    ) {
        Ok(saved) => ActionResult { ok: true, message: saved.message },
        Err(err) => ActionResult { ok: false, message: err },
    }
}

async fn import_custom_key_sound(
    state: &RuntimeState,
    slot: &str,
    source_path: &str,
) -> ActionResult {
    let resolved = match pick_key_sound_file_if_empty(source_path).await {
        Ok(p) => p,
        Err(msg) => return ActionResult { ok: false, message: msg },
    };
    match keytao_app_core::ime_settings::import_custom_key_sound_at(
        &state.host.root,
        slot,
        Path::new(&resolved),
    ) {
        Ok(saved) => ActionResult {
            ok: true,
            message: saved.message,
        },
        Err(err) => ActionResult {
            ok: false,
            message: err,
        },
    }
}

fn clear_custom_key_sound(state: &RuntimeState, slot: &str) -> ActionResult {
    match keytao_app_core::ime_settings::clear_custom_key_sound_at(&state.host.root, slot) {
        Ok(saved) => ActionResult {
            ok: true,
            message: saved.message,
        },
        Err(err) => ActionResult {
            ok: false,
            message: err,
        },
    }
}

fn preview_key_sound(state: &RuntimeState, profile: &str, slot: &str) -> ActionResult {
    match keytao_app_core::ime_settings::resolve_key_sound_preview_file(
        &state.host.root,
        profile,
        slot,
    ) {
        Ok(Some(path)) if path.is_file() => {
            let vol = keytao_app_core::ime_settings::read_mobile_key_sound_settings_from_root(
                &state.host.root,
                String::new(),
            )
            .volume as f32
                / 100.0;
            if vol <= 0.0 {
                return ActionResult {
                    ok: true,
                    message: "当前按键音量为 0%（已静音）".into(),
                };
            }
            let spawn_err: Option<String> = {
                #[cfg(target_os = "macos")]
                {
                    std::process::Command::new("afplay")
                        .arg("-v")
                        .arg(format!("{:.2}", vol.clamp(0.05, 1.0)))
                        .arg(&path)
                        .spawn()
                        .err()
                        .map(|e| format!("无法启动 afplay：{e}"))
                }
                #[cfg(target_os = "linux")]
                {
                    let pa_vol = (vol.clamp(0.05, 1.0) * 65536.0).round() as u32;
                    let tried = std::process::Command::new("paplay")
                        .arg(format!("--volume={pa_vol}"))
                        .arg(&path)
                        .spawn()
                        .or_else(|_| {
                            std::process::Command::new("ffplay")
                                .args(["-nodisp", "-autoexit", "-loglevel", "quiet"])
                                .arg(&path)
                                .spawn()
                        })
                        .or_else(|_| {
                            std::process::Command::new("aplay")
                                .arg("-q")
                                .arg(&path)
                                .spawn()
                        });
                    tried.err().map(|e| format!("无法播放音频（需要 paplay / ffplay / aplay）：{e}"))
                }
                #[cfg(windows)]
                {
                    let lower = path.to_string_lossy().to_ascii_lowercase();
                    let script = if lower.ends_with(".wav") {
                        "(New-Object Media.SoundPlayer $env:KEYTAO_SOUND_FILE).PlaySync()"
                    } else {
                        "Add-Type -AssemblyName presentationCore; $p = New-Object System.Windows.Media.MediaPlayer; $p.Volume = [double]$env:KEYTAO_SOUND_VOL; $p.Open([Uri]$env:KEYTAO_SOUND_FILE); Start-Sleep -Milliseconds 120; $p.Play(); $ms = if ($p.NaturalDuration.HasTimeSpan) { [Math]::Min(2000, [int]$p.NaturalDuration.TimeSpan.TotalMilliseconds + 150) } else { 600 }; Start-Sleep -Milliseconds $ms; $p.Stop(); $p.Close()"
                    };
                    std::process::Command::new("powershell")
                        .args(["-NoProfile", "-NonInteractive", "-Command", script])
                        .env("KEYTAO_SOUND_FILE", &path)
                        .env("KEYTAO_SOUND_VOL", format!("{:.2}", vol.clamp(0.05, 1.0)))
                        .spawn()
                        .err()
                        .map(|e| format!("无法播放音频：{e}"))
                }
                #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
                {
                    let _ = vol;
                    None
                }
            };
            if let Some(err) = spawn_err {
                return ActionResult {
                    ok: false,
                    message: err,
                };
            }
            ActionResult {
                ok: true,
                message: format!(
                    "试听：{} ({slot})",
                    keytao_app_core::ime_settings::key_sound_profile_display_name(profile)
                ),
            }
        }
        Ok(_) => ActionResult {
            ok: false,
            message: "当前槽位尚未配置可试听的音频".into(),
        },
        Err(err) => ActionResult {
            ok: false,
            message: err,
        },
    }
}

async fn check_app_update(state: &RuntimeState) -> ActionResult {
    let prereleases = keytao_app_core::update::includes_prereleases(&state.core);
    let channel_str = keytao_app_core::update::update_channel_str(&state.core).to_string();
    state.events.begin_for(
        "app_update",
        "app_update",
        &format!("正在检查 {channel_str} 频道更新…"),
    );
    match keytao_app_core::update::check_app_update(&state.core).await {
        Ok(info) => {
            let msg = if info.has_update {
                if info.requires_uninstall {
                    format!(
                        "发现新版本 {}（当前 {}）；跨大版本不支持一键安装，请先卸载当前版本后手动安装",
                        info.tag_name, info.current_version
                    )
                } else {
                    format!("发现新版本 {}（当前 {}）", info.tag_name, info.current_version)
                }
            } else {
                format!("当前已是最新版本 ({})", info.current_version)
            };
            let model = AppUpdateModel {
                checked: true,
                has_update: info.has_update,
                current_version: info.current_version,
                latest_version: info.latest_version,
                tag_name: info.tag_name,
                runtime: info.runtime,
                current_runtime: info.current_runtime,
                channel: info.channel,
                install_mode: info.install_mode.unwrap_or_else(|| "link".into()),
                requires_uninstall: info.requires_uninstall,
                downloaded: false,
                release_url: info.release_url,
                includes_prereleases: prereleases,
                message: msg.clone(),
            };
            *state
                .last_app_update
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = Some(model);
            state.events.finish(true, &msg);
            ActionResult {
                ok: true,
                message: msg,
            }
        }
        Err(err) => {
            let msg = format!("检查应用更新失败：{err}");
            state.events.finish(false, &msg);
            ActionResult {
                ok: false,
                message: msg,
            }
        }
    }
}

async fn set_app_update_prereleases(state: &RuntimeState, enabled: bool) -> ActionResult {
    match keytao_app_core::update::set_app_update_prereleases(&state.core, enabled).await {
        Ok(()) => {
            *state
                .last_app_update
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = None;
            let checked = check_app_update(state).await;
            if checked.ok {
                checked
            } else {
                ActionResult {
                    ok: true,
                    message: if enabled {
                        "已切换到测试版频道 (Alpha / Pre-release)".into()
                    } else {
                        "已切换到正式版频道 (Stable)".into()
                    },
                }
            }
        }
        Err(err) => ActionResult {
            ok: false,
            message: format!("保存更新频道失败：{err}"),
        },
    }
}

async fn download_app_update(state: &RuntimeState, version: &str) -> ActionResult {
    state.events.begin_for(
        "app_update_downloading",
        "app_update",
        &format!("正在下载更新包 {version}…"),
    );
    match keytao_app_core::update::download_app_update(&state.core, version).await {
        Ok(true) => {
            if let Some(ref mut cached) = *state
                .last_app_update
                .lock()
                .unwrap_or_else(|e| e.into_inner())
            {
                cached.downloaded = true;
            }
            let msg = format!("更新包 {version} 下载完成，可立即安装");
            state.events.finish(true, &msg);
            ActionResult {
                ok: true,
                message: msg,
            }
        }
        Ok(false) => {
            let msg = "未找到适配当前平台的安装包，请前往 Release 页面查看".to_string();
            state.events.finish(false, &msg);
            ActionResult {
                ok: false,
                message: msg,
            }
        }
        Err(err) => {
            let msg = format!("下载应用更新失败：{err}");
            state.events.finish(false, &msg);
            ActionResult {
                ok: false,
                message: msg,
            }
        }
    }
}

async fn open_app_update(state: &RuntimeState, version: &str, restart: bool) -> ActionResult {
    let _guard = state.install_lock.lock().await;
    match keytao_app_core::update::open_app_update_package(&state.core, version, restart).await {
        Ok(path) => {
            if !restart && !path.trim().is_empty() {
                // Windows already launches the verified installer via ShellExecuteExW inside
                // `open_app_update_package`; only macOS / Linux need to open the package path.
                #[cfg(target_os = "macos")]
                {
                    let _ = std::process::Command::new("open").arg(&path).spawn();
                }
                #[cfg(target_os = "linux")]
                {
                    let _ = std::process::Command::new("xdg-open").arg(&path).spawn();
                }
            }
            if restart {
                if let Some(ref mut cached) = *state
                    .last_app_update
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                {
                    cached.downloaded = false;
                }
            }
            ActionResult {
                ok: true,
                message: if restart {
                    #[cfg(target_os = "linux")]
                    {
                        "升级包安装完成，已自动清理安装包缓存，请重启应用".into()
                    }
                    #[cfg(not(target_os = "linux"))]
                    {
                        "已启动安装程序，升级完成后将自动清理安装包缓存".into()
                    }
                } else if path.trim().is_empty() {
                    "已打开更新安装包".into()
                } else {
                    format!("已打开更新安装包：{path}")
                },
            }
        }
        Err(err) => ActionResult {
            ok: false,
            message: format!("打开更新安装包失败：{err}"),
        },
    }
}

pub(crate) fn copy_to_clipboard(text: &str) -> ActionResult {
    use std::io::Write;
    let content = text.trim();
    if content.is_empty() {
        return ActionResult {
            ok: false,
            message: "没有可复制的内容".into(),
        };
    }
    #[cfg(target_os = "macos")]
    let res = std::process::Command::new("pbcopy")
        .stdin(std::process::Stdio::piped())
        .spawn()
        .and_then(|mut child| {
            if let Some(mut stdin) = child.stdin.take() {
                stdin.write_all(content.as_bytes())?;
            }
            child.wait()
        });
    #[cfg(target_os = "linux")]
    let res = std::process::Command::new("wl-copy")
        .stdin(std::process::Stdio::piped())
        .spawn()
        .and_then(|mut child| {
            if let Some(mut stdin) = child.stdin.take() {
                stdin.write_all(content.as_bytes())?;
            }
            child.wait()
        })
        .or_else(|_| {
            std::process::Command::new("xclip")
                .args(["-selection", "clipboard"])
                .stdin(std::process::Stdio::piped())
                .spawn()
                .and_then(|mut child| {
                    if let Some(mut stdin) = child.stdin.take() {
                        stdin.write_all(content.as_bytes())?;
                    }
                    child.wait()
                })
        });
    #[cfg(windows)]
    let res = std::process::Command::new("cmd")
        .args(["/C", "clip"])
        .stdin(std::process::Stdio::piped())
        .spawn()
        .and_then(|mut child| {
            if let Some(mut stdin) = child.stdin.take() {
                stdin.write_all(content.as_bytes())?;
            }
            child.wait()
        });
    #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
    let res: std::io::Result<std::process::ExitStatus> = Err(std::io::Error::new(
        std::io::ErrorKind::Unsupported,
        "当前平台不支持剪贴板写入",
    ));
    match res {
        Ok(status) if status.success() => ActionResult {
            ok: true,
            message: "已复制到剪贴板".into(),
        },
        Ok(_) => ActionResult {
            ok: false,
            message: "写入剪贴板失败".into(),
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("写入剪贴板失败：{err}"),
        },
    }
}

fn open_external_url(url: &str) -> ActionResult {
    let trimmed = url.trim();
    if !trimmed.starts_with("https://") && !trimmed.starts_with("http://") {
        return ActionResult {
            ok: false,
            message: "无效的下载链接地址".into(),
        };
    }
    #[cfg(target_os = "macos")]
    let launch = std::process::Command::new("open").arg(trimmed).spawn();
    #[cfg(target_os = "linux")]
    let launch = std::process::Command::new("xdg-open").arg(trimmed).spawn();
    #[cfg(windows)]
    let launch = std::process::Command::new("cmd")
        .args(["/C", "start", "", trimmed])
        .spawn();
    #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
    let launch: std::io::Result<std::process::Child> = Err(std::io::Error::new(
        std::io::ErrorKind::Unsupported,
        "当前平台不支持直接拉起外部浏览器",
    ));
    match launch {
        Ok(_) => ActionResult {
            ok: true,
            message: format!("已在浏览器打开发布页：{trimmed}"),
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("打开浏览器失败：{err}，请手动访问 {trimmed}"),
        },
    }
}

async fn set_log_settings(state: &RuntimeState, enabled: bool, level: &str) -> ActionResult {
    let parsed_level = if level.eq_ignore_ascii_case("verbose") {
        keytao_app_core::logs::RuntimeLogLevel::Verbose
    } else {
        keytao_app_core::logs::RuntimeLogLevel::Info
    };
    match keytao_app_core::logs::set_runtime_log_settings(
        &state.core,
        &state.host,
        enabled,
        parsed_level,
    )
    .await
    {
        Ok(()) => ActionResult {
            ok: true,
            message: format!(
                "运行日志已{}（级别：{}）",
                if enabled { "开启" } else { "关闭" },
                if level.eq_ignore_ascii_case("verbose") {
                    "verbose"
                } else {
                    "info"
                }
            ),
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("更新日志设置失败：{err}"),
        },
    }
}

async fn clear_logs(state: &RuntimeState) -> ActionResult {
    match keytao_app_core::logs::clear_runtime_log(&state.core, &state.host).await {
        Ok(()) => ActionResult {
            ok: true,
            message: "已清空结构化运行日志".into(),
        },
        Err(err) => ActionResult {
            ok: false,
            message: format!("清空日志失败：{err}"),
        },
    }
}

async fn uninstall_keytao(state: &RuntimeState, clear_user_data: bool) -> ActionResult {
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (state, clear_user_data);
        return ActionResult {
            ok: false,
            message: "应用内一键卸载目前仅支持 macOS；Windows / Linux 请通过系统应用管理卸载。".into(),
        };
    }

    #[cfg(target_os = "macos")]
    {
        let _guard = state.install_lock.lock().await;
        state.events.begin("uninstall", "正在请求管理员权限以卸载 KeyTao…");
        let shell_cmd = r#"set -e
main_app="/Applications/KeyTao.app"
ime_app="/Library/Input Methods/KeyTao.app"
validate() {
  if [ -L "$1" ]; then exit 1; fi
  if [ -e "$1" ]; then
    identifier=$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$1/Contents/Info.plist")
    [ "$identifier" = "$2" ] || exit 1
  fi
}
validate "$main_app" ink.rea.keytao-app
validate "$ime_app" ink.rea.inputmethod.keytao
if [ ! -d "$main_app" ] && [ ! -d "$ime_app" ]; then exit 1; fi
lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
for app in "$main_app" "$ime_app"; do
  if [ -d "$app" ]; then "$lsregister" -u "$app" >/dev/null 2>&1 || true; fi
done
/bin/rm -rf -- "$main_app" "$ime_app"
/usr/sbin/pkgutil --forget ink.rea.keytao-app.exact.pkg >/dev/null 2>&1 || true
/usr/sbin/pkgutil --forget ink.rea.keytao-app.pkg >/dev/null 2>&1 || true"#;

        let escaped = shell_cmd.replace('\\', "\\\\").replace('"', "\\\"");
        let apple_script = format!(
            r#"do shell script "{escaped}" with administrator privileges"#
        );

        let res = tokio::task::spawn_blocking(move || -> Result<String, String> {
            let out = std::process::Command::new("/usr/bin/osascript")
                .arg("-e")
                .arg(&apple_script)
                .output()
                .map_err(|e| format!("启动卸载命令失败：{e}"))?;
            if !out.status.success() {
                let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
                let lower = stderr.to_ascii_lowercase();
                if lower.contains("cancel") || stderr.contains("取消") {
                    return Err("已取消卸载".into());
                }
                return Err(if stderr.is_empty() {
                    "系统卸载命令执行失败（请确认 /Applications/KeyTao.app 或系统输入法存在）".into()
                } else {
                    stderr
                });
            }
            let _ = std::process::Command::new("/usr/bin/pkill")
                .args([
                    "-f",
                    r"^/Library/Input Methods/KeyTao\.app/Contents/MacOS/KeyTaoIME( |$)",
                ])
                .output();

            if clear_user_data {
                let home = std::env::var("HOME").unwrap_or_default();
                let home_path = PathBuf::from(home.trim());
                let resolved_home = std::fs::canonicalize(&home_path)
                    .map_err(|_| "无法确认当前用户目录，已保留个人资料。".to_string())?;
                if resolved_home == Path::new("/") {
                    return Err("无法确认当前用户目录，已保留个人资料。".into());
                }
                let library = resolved_home.join("Library");
                let targets = [
                    library.join("keytao"),
                    library.join("Application Support/ink.rea.keytao-app"),
                    library.join("Caches/ink.rea.keytao-app"),
                    library.join("Preferences/ink.rea.keytao-app.plist"),
                ];
                let mut failures = Vec::new();
                for target in &targets {
                    if !target.starts_with(&library) {
                        failures.push(target.display().to_string());
                        continue;
                    }
                    let Ok(meta) = std::fs::symlink_metadata(target) else {
                        continue;
                    };
                    if let Some(parent) = target.parent() {
                        if std::fs::canonicalize(parent).ok().as_deref() != Some(parent) {
                            failures.push(target.display().to_string());
                            continue;
                        }
                    }
                    let del = if meta.file_type().is_symlink() || meta.is_file() {
                        std::fs::remove_file(target)
                    } else if meta.is_dir() {
                        std::fs::remove_dir_all(target)
                    } else {
                        Err(std::io::Error::new(std::io::ErrorKind::Other, "unsupported type"))
                    };
                    if del.is_err() {
                        failures.push(target.display().to_string());
                    }
                }
                if !failures.is_empty() {
                    return Err(format!(
                        "应用与输入法已移除，但以下个人资料未能删除：{}",
                        failures.join("、")
                    ));
                }
            }
            Ok(if clear_user_data {
                "KeyTao 应用、系统输入法及本机个人资料已卸载完成，即将退出应用".into()
            } else {
                "KeyTao 应用与系统输入法已卸载（已保留本机个人资料），即将退出应用".into()
            })
        })
        .await
        .map_err(|e| e.to_string())
        .and_then(|r| r);

        match res {
            Ok(msg) => {
                state.events.finish(true, &msg);
                std::thread::spawn(|| {
                    std::thread::sleep(std::time::Duration::from_millis(900));
                    std::process::exit(0);
                });
                ActionResult { ok: true, message: msg }
            }
            Err(err) => {
                state.events.finish(false, &err);
                ActionResult { ok: false, message: err }
            }
        }
    }
}

pub(crate) fn format_bytes(bytes: u64) -> String {
    const KB: f64 = 1024.0;
    const MB: f64 = 1024.0 * 1024.0;
    const GB: f64 = 1024.0 * 1024.0 * 1024.0;
    let b = bytes as f64;
    if b >= GB {
        format!("{:.2} GB", b / GB)
    } else if b >= MB {
        format!("{:.1} MB", b / MB)
    } else if b >= KB {
        format!("{:.0} KB", b / KB)
    } else {
        format!("{bytes} B")
    }
}
