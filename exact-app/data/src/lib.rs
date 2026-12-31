//! KeyTao Exact App Rust `DataSource`.
//!
//! - Without `feature = "runtime"` (used in `apple/build.rs` bake): zero `librime` dependency,
//!   answers async sources with `Answer::Later` so Exact bakes the UI plan cleanly and links `ExactIO`.
//! - With `feature = "runtime"` (used in the actual app binary): executes every source and mutation
//!   against real `keytao-app-core`, `keytao-core`, `keytao-theme`, `keytao-schema-logo`, and `librime`
//!   on a dedicated Tokio runtime via Exact's non-blocking `Work::Later` handoff.

mod canvas;
#[cfg(feature = "runtime")]
mod core_runtime;
#[cfg(feature = "runtime")]
mod images;
#[cfg(feature = "runtime")]
mod palette;
#[cfg(feature = "runtime")]
mod runtime_library;
#[cfg(feature = "runtime")]
mod runtime_scheme;
#[cfg(feature = "runtime")]
mod runtime_skin;

#[allow(dead_code, clippy::all)]
pub(crate) mod shapes {
    include!(concat!(env!("OUT_DIR"), "/shapes.rs"));
}

#[cfg(feature = "runtime")]
use core_runtime::{current_progress, execute, runtime, Job, JobOutput};
use exact_runner::{
    exact_canvas::{Context2d, DrawError, Frame},
    store::Store,
    Answer, DataError, DataSource, Dispatch, HostWork, Outcome, Request, Value,
};
#[cfg(feature = "runtime")]
use exact_runner::{Reply, Work};
#[cfg(feature = "runtime")]
use shapes::ContractValue;
#[cfg(feature = "runtime")]
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};

/// KeyTao's pure-Rust Exact data source.
#[derive(Default)]
pub struct KeyTao {
    #[cfg(feature = "runtime")]
    next_token: u64,
    #[cfg(feature = "runtime")]
    pending: HashMap<u64, Job>,
    #[cfg(feature = "runtime")]
    results: Arc<Mutex<HashMap<u64, Result<JobOutput, String>>>>,
}

impl HostWork for KeyTao {}

impl KeyTao {
    #[cfg(feature = "runtime")]
    fn enqueue(&mut self, job: Job) -> Result<Answer, DataError> {
        self.next_token = self.next_token.wrapping_add(1).max(1);
        let token = self.next_token;
        self.pending.insert(token, job);
        Ok(Answer::Later(
            Request::continuation::<Self>(token).independent(4096),
        ))
    }
}

impl DataSource for KeyTao {
    fn query(&mut self, source: &str, _args: &[Value]) -> Result<Value, DataError> {
        Err(DataError::UnknownSource(source.into()))
    }

    fn answer(
        &mut self,
        _store: &mut Store,
        source: &str,
        args: &[Value],
    ) -> Result<Answer, DataError> {
        #[cfg(not(feature = "runtime"))]
        {
            let _ = args;
            return match source {
                "loadAppPalette"
                | "loadSummary"
                | "loadSchemas"
                | "loadSwitches"
                | "loadImeUi"
                | "loadMobileKeySounds"
                | "loadMobileToolbar"
                | "loadRimeSync"
                | "loadOrphanReport"
                | "loadLivePreview"
                | "loadPackages"
                | "loadUnifiedSchemes"
                | "loadRemoteSchemeLogos"
                | "loadLocalImport"
                | "loadCatalog"
                | "loadPackageSchemas"
                | "loadCloudPackages"
                | "loadAddons"
                | "loadGrammarOverview"
                | "loadThemes"
                | "loadKeyboards"
                | "loadKeyboardDoc"
                | "loadSystemFonts"
                | "loadCandidatePreview"
                | "loadAccountStats"
                | "loadUserWords"
                | "searchStockWords"
                | "searchDict"
                | "loadDictChain"
                | "loadPendingSyncDeletions"
                | "loadSubmissionPreview"
                | "loadVersions"
                | "loadAppUpdate"
                | "loadLogs"
                | "loadProgress"
                // Input & settings mutations
                | "deployActive"
                | "clearOperationHistory"
                | "openDirectory"
                | "selectSchema"
                | "switchPackageAndSchema"
                | "toggleSwitch"
                | "setSwitchOption"
                | "setEngineEnabled"
                | "setInputEngine"
                | "setEnglishMode"
                | "setEnglishSwitchKey"
                | "setCandidatePageSize"
                | "setCandidateMaxWidth"
                | "setEmbeddedComposition"
                | "setHideCandidatePanel"
                | "setShowTrayModeIndicator"
                | "saveRimeSync"
                | "pickRimeSyncDir"
                | "newRimeInstallationId"
                | "syncRimeUserData"
                | "trashAllOrphans"
                | "trashSelectedOrphans"
                | "setMobileKeySounds"
                | "mutateMobileToolbar"
                | "uploadKeySoundToLibrary"
                | "deleteKeySoundFromLibrary"
                | "setKeySoundSlot"
                | "importCustomKeySound"
                | "clearCustomKeySound"
                | "previewKeySound"
                // Scheme, addon & grammar mutations
                | "switchPackage"
                | "setPackageSchemas"
                | "checkSchemeUpdates"
                | "downloadSchemePackage"
                | "addBundledScheme"
                | "importLocalScheme"
                | "inspectLocalScheme"
                | "importLocalSchemeGroups"
                | "clearLocalImport"
                | "migrateToIsolated"
                | "dismissSchemeUpdate"
                | "setSchemeSyncEnabled"
                | "exportSchemeZip"
                | "openSchemeDir"
                | "importGitScheme"
                | "repairSchemePackage"
                | "releasePackageCache"
                | "removeSchemePackage"
                | "importLibjdPackage"
                | "cancelDownload"
                | "uploadCloudPackage"
                | "downloadCloudPackage"
                | "deleteCloudPackage"
                | "manageAddon"
                | "checkAddonUpdate"
                | "manageGrammarModel"
                | "setPackageGrammarModel"
                | "setPackageReranker"
                | "setSchemaModelParameter"
                | "saveGrammarParamsBatch"
                // Appearance, theme & keyboard mutations
                | "setOrientation"
                | "setColorScheme"
                | "setFontSize"
                | "setCornerRadius"
                | "setAccentColor"
                | "setBackgroundColor"
                | "updateThemeField"
                | "importThemeBackground"
                | "applyTheme"
                | "duplicateTheme"
                | "renameTheme"
                | "deleteTheme"
                | "toggleHiddenPreset"
                | "restoreAllHiddenPresets"
                | "exportTheme"
                | "importTheme"
                | "exportThemeFile"
                | "importThemeFile"
                | "applyKeyboard"
                | "duplicateKeyboard"
                | "renameKeyboard"
                | "deleteKeyboard"
                | "saveKeyboardDoc"
                | "mutateKeyboardDoc"
                | "exportKeyboard"
                | "importKeyboard"
                | "exportKeyboardFile"
                | "importKeyboardFile"
                // Library, account, user words & dict mutations
                | "accountLogin"
                | "accountLogout"
                | "accountSyncUserDict"
                | "confirmUserDictSync"
                | "uploadSchemeProfile"
                | "fetchAndApplySchemeProfile"
                | "setContributionEnabled"
                | "setFollowAccountSync"
                | "setReduceMotion"
                | "addUserWord"
                | "addUserWordsBatch"
                | "updateUserWord"
                | "deleteUserWord"
                | "setUserWordRemoved"
                | "compareUserWords"
                | "lookupCandidateCodes"
                | "editDictionaryEntry"
                | "editDictChain"
                | "prepareWordSubmission"
                | "confirmWordSubmission"
                | "clearSubmissionPreview"
                | "submitContributionDraft"
                | "deployActivePackage"
                // About & log mutations
                | "checkAppUpdate"
                | "setAppUpdatePrereleases"
                | "downloadAppUpdate"
                | "openAppUpdate"
                | "openExternalUrl"
                | "copyToClipboard"
                | "uninstallKeytao"
                | "setLogSettings"
                | "clearLogs" => Ok(Answer::Later(
                    Request::continuation::<Self>(1).independent(4096),
                )),
                _ => Err(DataError::UnknownSource(source.into())),
            };
        }

        #[cfg(feature = "runtime")]
        {
            match source {
                "loadProgress" => Ok(Answer::Now(current_progress().to_value())),

                // Reads
                "loadAppPalette" => self.enqueue(Job::LoadAppPalette {
                    dark: arg_bool(args, 0).unwrap_or(false),
                }),
                "loadSummary" => self.enqueue(Job::LoadSummary),
                "loadSchemas" => self.enqueue(Job::LoadSchemas),
                "loadSwitches" => self.enqueue(Job::LoadSwitches),
                "loadImeUi" => self.enqueue(Job::LoadImeUi),
                "loadMobileKeySounds" => self.enqueue(Job::LoadMobileKeySounds),
                "loadMobileToolbar" => self.enqueue(Job::LoadMobileToolbar),
                "loadRimeSync" => self.enqueue(Job::LoadRimeSync),
                "loadOrphanReport" => self.enqueue(Job::LoadOrphanReport),
                "loadLivePreview" => self.enqueue(Job::LoadLivePreview {
                    page_size: arg_f64(args, 0).unwrap_or(0.0).max(0.0) as u8,
                }),
                "loadPackages" => self.enqueue(Job::LoadPackages),
                "loadUnifiedSchemes" => self.enqueue(Job::LoadUnifiedSchemes),
                "loadRemoteSchemeLogos" => self.enqueue(Job::LoadRemoteSchemeLogos),
                "loadLocalImport" => self.enqueue(Job::LoadLocalImport),
                "loadCatalog" => self.enqueue(Job::LoadCatalog),
                "loadPackageSchemas" => self.enqueue(Job::LoadPackageSchemas {
                    scheme_key: arg_str(args, 0).unwrap_or_default(),
                }),
                "loadCloudPackages" => self.enqueue(Job::LoadCloudPackages),
                "loadAddons" => self.enqueue(Job::LoadAddons),
                "loadGrammarOverview" => self.enqueue(Job::LoadGrammarOverview {
                    target_package: arg_str(args, 0).unwrap_or_default(),
                    target_schema: arg_str(args, 1).unwrap_or_default(),
                    param_model_id: arg_str(args, 2).unwrap_or_default(),
                }),
                "loadThemes" => self.enqueue(Job::LoadThemes),
                "loadKeyboards" => self.enqueue(Job::LoadKeyboards {
                    current_schema_id: arg_str(args, 0).unwrap_or_default(),
                }),
                "loadKeyboardDoc" => self.enqueue(Job::LoadKeyboardDoc {
                    id: arg_str(args, 0).unwrap_or_default(),
                    dark: arg_bool(args, 1).unwrap_or(false),
                }),
                "loadSystemFonts" => self.enqueue(Job::LoadSystemFonts),
                "loadCandidatePreview" => self.enqueue(Job::LoadCandidatePreview {
                    dark: arg_bool(args, 0).unwrap_or(false),
                    orientation: arg_str(args, 1).unwrap_or_default(),
                    font_size: arg_f64(args, 2).unwrap_or(16.0),
                    corner_radius: arg_f64(args, 3).unwrap_or(12.0),
                    query: arg_str(args, 4).unwrap_or_default(),
                    scheme_name: arg_str(args, 5).unwrap_or_default(),
                }),
                "loadAccountStats" => self.enqueue(Job::LoadAccountStats),
                "loadUserWords" => self.enqueue(Job::LoadUserWords {
                    scheme: arg_str(args, 0).unwrap_or_default(),
                }),
                "searchStockWords" => self.enqueue(Job::SearchStockWords {
                    scheme: arg_str(args, 0).unwrap_or_default(),
                    query: arg_str(args, 1).unwrap_or_default(),
                }),
                "searchDict" => self.enqueue(Job::SearchDict {
                    scheme: arg_str(args, 0).unwrap_or_default(),
                    schema_id: arg_str(args, 1).unwrap_or_default(),
                    query: arg_str(args, 2).unwrap_or_default(),
                    exact_code: arg_bool(args, 3).unwrap_or(false),
                    table: arg_str(args, 4).unwrap_or_default(),
                    modified_only: arg_bool(args, 5).unwrap_or(false),
                    homographs_only: arg_bool(args, 6).unwrap_or(false),
                    offset: arg_f64(args, 7).unwrap_or(0.0).max(0.0) as usize,
                }),
                "loadDictChain" => self.enqueue(Job::LoadDictChain {
                    scheme: arg_str(args, 0).unwrap_or_default(),
                    schema_id: arg_str(args, 1).unwrap_or_default(),
                    code: arg_str(args, 2).unwrap_or_default(),
                    word: arg_str(args, 3).unwrap_or_default(),
                }),
                "loadPendingSyncDeletions" => self.enqueue(Job::LoadPendingSyncDeletions),
                "loadSubmissionPreview" => self.enqueue(Job::LoadSubmissionPreview),
                "loadVersions" => self.enqueue(Job::LoadVersions),
                "loadAppUpdate" => self.enqueue(Job::LoadAppUpdate),
                "loadLogs" => self.enqueue(Job::LoadLogs {
                    source: arg_str(args, 0).unwrap_or_else(|| "runtime".into()),
                    max_lines: arg_f64(args, 1).unwrap_or(80.0).max(10.0) as usize,
                }),

                // Input & settings mutations
                "deployActive" => self.enqueue(Job::DeployActive),
                "clearOperationHistory" => self.enqueue(Job::ClearOperationHistory),
                "openDirectory" => self.enqueue(Job::OpenDirectory {
                    kind: arg_str_req(args, 0, source)?,
                    arg: arg_str(args, 1).unwrap_or_default(),
                }),
                "selectSchema" => self.enqueue(Job::SelectSchema {
                    schema_id: arg_str_req(args, 0, source)?,
                }),
                "switchPackageAndSchema" => self.enqueue(Job::SwitchPackageAndSchema {
                    package_key: arg_str_req(args, 0, source)?,
                    schema_id: arg_str(args, 1).unwrap_or_default(),
                }),
                "toggleSwitch" => self.enqueue(Job::ToggleSwitch {
                    schema_id: arg_str_req(args, 0, source)?,
                    name: arg_str_req(args, 1, source)?,
                    enabled: arg_bool(args, 2)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "setSwitchOption" => self.enqueue(Job::SetSwitchOption {
                    schema_id: arg_str_req(args, 0, source)?,
                    name: arg_str_req(args, 1, source)?,
                    value: arg_f64(args, 2)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?
                        .round() as i32,
                }),
                "setEngineEnabled" => self.enqueue(Job::SetEngineEnabled {
                    enabled: arg_bool(args, 0)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "setInputEngine" => self.enqueue(Job::SetInputEngine {
                    engine: arg_str_req(args, 0, source)?,
                }),
                "setEnglishMode" => self.enqueue(Job::SetEnglishMode {
                    mode: arg_str_req(args, 0, source)?,
                }),
                "setEnglishSwitchKey" => self.enqueue(Job::SetEnglishSwitchKey {
                    key: arg_str_req(args, 0, source)?,
                }),
                "setCandidatePageSize" => self.enqueue(Job::SetCandidatePageSize {
                    size_text: arg_str_req(args, 0, source)?,
                }),
                "setCandidateMaxWidth" => self.enqueue(Job::SetCandidateMaxWidth {
                    width: arg_f64(args, 0)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "setEmbeddedComposition" => self.enqueue(Job::SetEmbeddedComposition {
                    enabled: arg_bool(args, 0)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "setHideCandidatePanel" => self.enqueue(Job::SetHideCandidatePanel {
                    hide: arg_bool(args, 0)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "setShowTrayModeIndicator" => self.enqueue(Job::SetShowTrayModeIndicator {
                    show: arg_bool(args, 0)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "saveRimeSync" => self.enqueue(Job::SaveRimeSync {
                    installation_id: arg_str(args, 0).unwrap_or_default(),
                    sync_dir: arg_str(args, 1).unwrap_or_default(),
                }),
                "pickRimeSyncDir" => self.enqueue(Job::PickRimeSyncDir),
                "newRimeInstallationId" => self.enqueue(Job::NewRimeInstallationId),
                "syncRimeUserData" => self.enqueue(Job::SyncRimeUserData {
                    installation_id: arg_str(args, 0).unwrap_or_default(),
                    sync_dir: arg_str(args, 1).unwrap_or_default(),
                }),
                "trashAllOrphans" => self.enqueue(Job::TrashAllOrphans),
                "trashSelectedOrphans" => self.enqueue(Job::TrashSelectedOrphans {
                    paths_csv: arg_str(args, 0).unwrap_or_default(),
                    include_kept_backups: arg_bool(args, 1).unwrap_or(false),
                }),
                "setMobileKeySounds" => self.enqueue(Job::SetMobileKeySounds {
                    enabled: arg_bool(args, 0)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                    volume: arg_f64(args, 1).unwrap_or(100.0).clamp(0.0, 100.0).round() as u8,
                    profile: arg_str(args, 2).unwrap_or_else(|| "system".into()),
                }),
                "mutateMobileToolbar" => self.enqueue(Job::MutateMobileToolbar {
                    op: arg_str(args, 0)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                    idx: arg_f64(args, 1).unwrap_or(0.0).max(0.0) as usize,
                    payload_json: arg_str(args, 2).unwrap_or_else(|| "{}".into()),
                }),
                "uploadKeySoundToLibrary" => self.enqueue(Job::UploadKeySoundToLibrary {
                    source_path: arg_str(args, 0).unwrap_or_default(),
                }),
                "deleteKeySoundFromLibrary" => self.enqueue(Job::DeleteKeySoundFromLibrary {
                    filename: arg_str_req(args, 0, source)?,
                }),
                "setKeySoundSlot" => self.enqueue(Job::SetKeySoundSlot {
                    slot: arg_str_req(args, 0, source)?,
                    selection: arg_str(args, 1).unwrap_or_default(),
                }),
                "importCustomKeySound" => self.enqueue(Job::ImportCustomKeySound {
                    slot: arg_str_req(args, 0, source)?,
                    source_path: arg_str(args, 1).unwrap_or_default(),
                }),
                "clearCustomKeySound" => self.enqueue(Job::ClearCustomKeySound {
                    slot: arg_str_req(args, 0, source)?,
                }),
                "previewKeySound" => self.enqueue(Job::PreviewKeySound {
                    profile: arg_str(args, 0).unwrap_or_else(|| "system".into()),
                    slot: arg_str(args, 1).unwrap_or_else(|| "standard".into()),
                }),

                // Scheme, addon & grammar mutations
                "switchPackage" => self.enqueue(Job::SwitchPackage {
                    key: arg_str_req(args, 0, source)?,
                }),
                "setPackageSchemas" => self.enqueue(Job::SetPackageSchemas {
                    scheme_key: arg_str_req(args, 0, source)?,
                    ids_csv: arg_str_req(args, 1, source)?,
                }),
                "checkSchemeUpdates" => self.enqueue(Job::CheckSchemeUpdates),
                "downloadSchemePackage" => self.enqueue(Job::DownloadSchemePackage {
                    scheme_key: arg_str_req(args, 0, source)?,
                    source: arg_str(args, 1).unwrap_or_else(|| "gitee".into()),
                }),
                "addBundledScheme" => self.enqueue(Job::AddBundledScheme {
                    bundled_id: arg_str_req(args, 0, source)?,
                    display_name: arg_str_req(args, 1, source)?,
                }),
                "importLocalScheme" => self.enqueue(Job::ImportLocalScheme {
                    path: arg_str(args, 0).unwrap_or_default(),
                    pick_folder: arg_bool(args, 1).unwrap_or(false),
                    display_name: arg_str(args, 2).unwrap_or_default(),
                }),
                "inspectLocalScheme" => self.enqueue(Job::InspectLocalScheme {
                    path: arg_str(args, 0).unwrap_or_default(),
                    pick_folder: arg_bool(args, 1).unwrap_or(false),
                }),
                "importLocalSchemeGroups" => self.enqueue(Job::ImportLocalSchemeGroups {
                    selected_groups_csv: arg_str_req(args, 0, source)?,
                    display_name: arg_str(args, 1).unwrap_or_default(),
                }),
                "clearLocalImport" => self.enqueue(Job::ClearLocalImport),
                "migrateToIsolated" => self.enqueue(Job::MigrateToIsolated),
                "dismissSchemeUpdate" => self.enqueue(Job::DismissSchemeUpdate {
                    scheme_key: arg_str_req(args, 0, source)?,
                    version: arg_str_req(args, 1, source)?,
                }),
                "setSchemeSyncEnabled" => self.enqueue(Job::SetSchemeSyncEnabled {
                    scheme_key: arg_str_req(args, 0, source)?,
                    enabled: arg_bool(args, 1)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "exportSchemeZip" => self.enqueue(Job::ExportSchemeZip {
                    key: arg_str_req(args, 0, source)?,
                }),
                "openSchemeDir" => self.enqueue(Job::OpenSchemeDir {
                    key: arg_str(args, 0).unwrap_or_default(),
                }),
                "importGitScheme" => self.enqueue(Job::ImportGitScheme {
                    repo_url: arg_str_req(args, 0, source)?,
                    mode: arg_str(args, 1).unwrap_or_else(|| "release".into()),
                    branch: arg_str(args, 2).unwrap_or_default(),
                    asset_name: arg_str(args, 3).unwrap_or_default(),
                    display_name: arg_str(args, 4).unwrap_or_default(),
                }),
                "repairSchemePackage" => self.enqueue(Job::RepairSchemePackage {
                    package_key: arg_str_req(args, 0, source)?,
                }),
                "releasePackageCache" => self.enqueue(Job::ReleasePackageCache {
                    scheme_key: arg_str_req(args, 0, source)?,
                    ime_jd: arg_bool(args, 1).unwrap_or(false),
                }),
                "removeSchemePackage" => self.enqueue(Job::RemoveSchemePackage {
                    scheme_key: arg_str_req(args, 0, source)?,
                }),
                "importLibjdPackage" => self.enqueue(Job::ImportLibjdPackage {
                    key: arg_str_req(args, 0, source)?,
                }),
                "cancelDownload" => self.enqueue(Job::CancelDownload),
                "uploadCloudPackage" => self.enqueue(Job::UploadCloudPackage {
                    scheme_key: arg_str_req(args, 0, source)?,
                }),
                "downloadCloudPackage" => self.enqueue(Job::DownloadCloudPackage {
                    id: arg_str_req(args, 0, source)?,
                }),
                "deleteCloudPackage" => self.enqueue(Job::DeleteCloudPackage {
                    id: arg_str_req(args, 0, source)?,
                }),
                "manageAddon" => self.enqueue(Job::ManageAddon {
                    id: arg_str_req(args, 0, source)?,
                    install: arg_bool(args, 1)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                    variant: arg_str(args, 2).unwrap_or_default(),
                }),
                "checkAddonUpdate" => self.enqueue(Job::CheckAddonUpdate {
                    id: arg_str_req(args, 0, source)?,
                }),
                "manageGrammarModel" => self.enqueue(Job::ManageGrammarModel {
                    model_id: arg_str_req(args, 0, source)?,
                    install: arg_bool(args, 1)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "setPackageGrammarModel" => self.enqueue(Job::SetPackageGrammarModel {
                    package_key: arg_str_req(args, 0, source)?,
                    schema_id: arg_str(args, 1).unwrap_or_default(),
                    model_id: arg_str(args, 2).unwrap_or_default(),
                }),
                "setPackageReranker" => self.enqueue(Job::SetPackageReranker {
                    package_key: arg_str_req(args, 0, source)?,
                    schema_id: arg_str(args, 1).unwrap_or_default(),
                    model_id: arg_str(args, 2).unwrap_or_default(),
                    enabled: arg_bool(args, 3)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "setSchemaModelParameter" => self.enqueue(Job::SetSchemaModelParameter {
                    package_key: arg_str_req(args, 0, source)?,
                    schema_id: arg_str_req(args, 1, source)?,
                    model_id: arg_str_req(args, 2, source)?,
                    param_key: arg_str(args, 3).unwrap_or_default(),
                    param_value: arg_f64(args, 4).unwrap_or(0.0).round() as i32,
                    reset_all: arg_bool(args, 5).unwrap_or(false),
                }),
                "saveGrammarParamsBatch" => self.enqueue(Job::SaveGrammarParamsBatch {
                    package_key: arg_str_req(args, 0, source)?,
                    schema_id: arg_str_req(args, 1, source)?,
                    model_id: arg_str_req(args, 2, source)?,
                    params_json: arg_str(args, 3).unwrap_or_default(),
                }),

                // Appearance, theme & keyboard mutations
                "setOrientation" => self.enqueue(Job::SetOrientation {
                    orientation: arg_str_req(args, 0, source)?,
                }),
                "setColorScheme" => self.enqueue(Job::SetColorScheme {
                    scheme: arg_str_req(args, 0, source)?,
                }),
                "setFontSize" => self.enqueue(Job::SetFontSize {
                    size: arg_f64(args, 0)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "setCornerRadius" => self.enqueue(Job::SetCornerRadius {
                    radius: arg_f64(args, 0)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "setAccentColor" => self.enqueue(Job::SetAccentColor {
                    hex: arg_str(args, 0).unwrap_or_default(),
                }),
                "setBackgroundColor" => self.enqueue(Job::SetBackgroundColor {
                    hex: arg_str(args, 0).unwrap_or_default(),
                }),
                "updateThemeField" => self.enqueue(Job::UpdateThemeField {
                    target: arg_str_req(args, 0, source)?,
                    path: arg_str_req(args, 1, source)?,
                    value_json: arg_str(args, 2).unwrap_or_default(),
                    label: arg_str(args, 3).unwrap_or_else(|| "主题属性".into()),
                }),
                "importThemeBackground" => self.enqueue(Job::ImportThemeBackground {
                    target: arg_str_req(args, 0, source)?,
                    scope: arg_str_req(args, 1, source)?,
                    path: arg_str(args, 2).unwrap_or_default(),
                }),
                "applyTheme" => self.enqueue(Job::ApplyTheme {
                    id: arg_str_req(args, 0, source)?,
                }),
                "duplicateTheme" => self.enqueue(Job::DuplicateTheme {
                    id: arg_str_req(args, 0, source)?,
                }),
                "renameTheme" => self.enqueue(Job::RenameTheme {
                    id: arg_str_req(args, 0, source)?,
                    new_name: arg_str_req(args, 1, source)?,
                }),
                "deleteTheme" => self.enqueue(Job::DeleteTheme {
                    id: arg_str_req(args, 0, source)?,
                }),
                "toggleHiddenPreset" => self.enqueue(Job::ToggleHiddenPreset {
                    id: arg_str_req(args, 0, source)?,
                    hide: arg_bool(args, 1)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "restoreAllHiddenPresets" => self.enqueue(Job::RestoreAllHiddenPresets),
                "exportTheme" => self.enqueue(Job::ExportTheme {
                    id: arg_str_req(args, 0, source)?,
                }),
                "importTheme" => self.enqueue(Job::ImportTheme {
                    text: arg_str_req(args, 0, source)?,
                    overwrite: arg_bool(args, 1).unwrap_or(false),
                }),
                "exportThemeFile" => self.enqueue(Job::ExportThemeFile {
                    id: arg_str_req(args, 0, source)?,
                }),
                "importThemeFile" => self.enqueue(Job::ImportThemeFile {
                    path: arg_str(args, 0).unwrap_or_default(),
                    overwrite: arg_bool(args, 1).unwrap_or(false),
                }),
                "applyKeyboard" => self.enqueue(Job::ApplyKeyboard {
                    id: arg_str_req(args, 0, source)?,
                }),
                "duplicateKeyboard" => self.enqueue(Job::DuplicateKeyboard {
                    id: arg_str_req(args, 0, source)?,
                }),
                "renameKeyboard" => self.enqueue(Job::RenameKeyboard {
                    id: arg_str_req(args, 0, source)?,
                    new_name: arg_str_req(args, 1, source)?,
                }),
                "deleteKeyboard" => self.enqueue(Job::DeleteKeyboard {
                    id: arg_str_req(args, 0, source)?,
                }),
                "saveKeyboardDoc" => self.enqueue(Job::SaveKeyboardDoc {
                    id: arg_str_req(args, 0, source)?,
                    layout_json: arg_str_req(args, 1, source)?,
                    apply: arg_bool(args, 2).unwrap_or(true),
                }),
                "mutateKeyboardDoc" => self.enqueue(Job::MutateKeyboardDoc {
                    id: arg_str_req(args, 0, source)?,
                    layer: arg_str(args, 1).unwrap_or_else(|| "rows".into()),
                    row_idx: arg_f64(args, 2).unwrap_or(0.0).max(0.0) as usize,
                    col_idx: arg_f64(args, 3).unwrap_or(0.0).max(0.0) as usize,
                    op: arg_str_req(args, 4, source)?,
                    payload_json: arg_str(args, 5).unwrap_or_default(),
                }),
                "exportKeyboard" => self.enqueue(Job::ExportKeyboard {
                    id: arg_str_req(args, 0, source)?,
                }),
                "importKeyboard" => self.enqueue(Job::ImportKeyboard {
                    text: arg_str_req(args, 0, source)?,
                    overwrite: arg_bool(args, 1).unwrap_or(false),
                }),
                "exportKeyboardFile" => self.enqueue(Job::ExportKeyboardFile {
                    id: arg_str_req(args, 0, source)?,
                }),
                "importKeyboardFile" => self.enqueue(Job::ImportKeyboardFile {
                    path: arg_str(args, 0).unwrap_or_default(),
                    overwrite: arg_bool(args, 1).unwrap_or(false),
                }),

                // Library, account, user words & dict mutations
                "accountLogin" => self.enqueue(Job::AccountLogin {
                    name: arg_str_req(args, 0, source)?,
                    password: arg_str_req(args, 1, source)?,
                }),
                "accountLogout" => self.enqueue(Job::AccountLogout),
                "accountSyncUserDict" => self.enqueue(Job::AccountSyncUserDict),
                "confirmUserDictSync" => self.enqueue(Job::ConfirmUserDictSync {
                    confirm: arg_bool(args, 0).unwrap_or(false),
                }),
                "uploadSchemeProfile" => self.enqueue(Job::UploadSchemeProfile),
                "fetchAndApplySchemeProfile" => self.enqueue(Job::FetchAndApplySchemeProfile),
                "setContributionEnabled" => self.enqueue(Job::SetContributionEnabled {
                    enabled: arg_bool(args, 0)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "setFollowAccountSync" => self.enqueue(Job::SetFollowAccountSync {
                    enabled: arg_bool(args, 0)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "setReduceMotion" => self.enqueue(Job::SetReduceMotion {
                    enabled: arg_bool(args, 0)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "addUserWord" => self.enqueue(Job::AddUserWord {
                    scheme: arg_str_req(args, 0, source)?,
                    word: arg_str_req(args, 1, source)?,
                    code: arg_str_req(args, 2, source)?,
                    weight: arg_str(args, 3).unwrap_or_default(),
                }),
                "addUserWordsBatch" => self.enqueue(Job::AddUserWordsBatch {
                    scheme: arg_str_req(args, 0, source)?,
                    text: arg_str_req(args, 1, source)?,
                }),
                "updateUserWord" => self.enqueue(Job::UpdateUserWord {
                    scheme: arg_str_req(args, 0, source)?,
                    id: arg_f64(args, 1).unwrap_or(0.0).max(0.0) as u32,
                    expected_word: arg_str_req(args, 2, source)?,
                    expected_code: arg_str_req(args, 3, source)?,
                    word: arg_str_req(args, 4, source)?,
                    code: arg_str_req(args, 5, source)?,
                    weight: arg_str(args, 6).unwrap_or_default(),
                }),
                "deleteUserWord" => self.enqueue(Job::DeleteUserWord {
                    scheme: arg_str_req(args, 0, source)?,
                    id: arg_f64(args, 1)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?
                        .max(0.0) as u32,
                    word: arg_str_req(args, 2, source)?,
                    code: arg_str_req(args, 3, source)?,
                }),
                "setUserWordRemoved" => self.enqueue(Job::SetUserWordRemoved {
                    scheme: arg_str_req(args, 0, source)?,
                    word: arg_str_req(args, 1, source)?,
                    code: arg_str_req(args, 2, source)?,
                    remove: arg_bool(args, 3).unwrap_or(true),
                }),
                "compareUserWords" => self.enqueue(Job::CompareUserWords {
                    scheme: arg_str_req(args, 0, source)?,
                }),
                "lookupCandidateCodes" => self.enqueue(Job::LookupCandidateCodes {
                    package: arg_str_req(args, 0, source)?,
                    schema: arg_str_req(args, 1, source)?,
                    word: arg_str_req(args, 2, source)?,
                }),
                "editDictionaryEntry" => self.enqueue(Job::EditDictionaryEntry {
                    package: arg_str_req(args, 0, source)?,
                    schema: arg_str_req(args, 1, source)?,
                    old_code: arg_str_req(args, 2, source)?,
                    old_word: arg_str_req(args, 3, source)?,
                    new_code: arg_str(args, 4).unwrap_or_default(),
                    replacement_word: arg_str(args, 5).unwrap_or_default(),
                    restore: arg_bool(args, 6).unwrap_or(false),
                }),
                "editDictChain" => self.enqueue(Job::EditDictChain {
                    package: arg_str_req(args, 0, source)?,
                    schema: arg_str_req(args, 1, source)?,
                    code: arg_str_req(args, 2, source)?,
                    op: arg_str_req(args, 3, source)?,
                    word: arg_str(args, 4).unwrap_or_default(),
                    target_code: arg_str(args, 5).unwrap_or_default(),
                    replacement_word: arg_str(args, 6).unwrap_or_default(),
                }),
                "prepareWordSubmission" => self.enqueue(Job::PrepareWordSubmission {
                    package: arg_str_req(args, 0, source)?,
                    schema: arg_str(args, 1).unwrap_or_default(),
                    words_json: arg_str(args, 2).unwrap_or_default(),
                }),
                "confirmWordSubmission" => self.enqueue(Job::ConfirmWordSubmission),
                "clearSubmissionPreview" => self.enqueue(Job::ClearSubmissionPreview),
                "submitContributionDraft" => self.enqueue(Job::SubmitContributionDraft {
                    index: arg_f64(args, 0).unwrap_or(0.0).max(0.0) as usize,
                }),
                "deployActivePackage" => self.enqueue(Job::DeployActivePackage {
                    package_key: arg_str(args, 0).unwrap_or_default(),
                }),

                // About & logs mutations
                "checkAppUpdate" => self.enqueue(Job::CheckAppUpdate),
                "setAppUpdatePrereleases" => self.enqueue(Job::SetAppUpdatePrereleases {
                    enabled: arg_bool(args, 0)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                }),
                "downloadAppUpdate" => self.enqueue(Job::DownloadAppUpdate {
                    version: arg_str_req(args, 0, source)?,
                }),
                "openAppUpdate" => self.enqueue(Job::OpenAppUpdate {
                    version: arg_str_req(args, 0, source)?,
                    restart: arg_bool(args, 1).unwrap_or(false),
                }),
                "openExternalUrl" => self.enqueue(Job::OpenExternalUrl {
                    url: arg_str_req(args, 0, source)?,
                }),
                "copyToClipboard" => self.enqueue(Job::CopyToClipboard {
                    text: arg_str_req(args, 0, source)?,
                }),
                "uninstallKeytao" => self.enqueue(Job::UninstallKeytao {
                    clear_user_data: arg_bool(args, 0).unwrap_or(false),
                }),
                "setLogSettings" => self.enqueue(Job::SetLogSettings {
                    enabled: arg_bool(args, 0)
                        .ok_or_else(|| DataError::BadArguments(source.into()))?,
                    level: arg_str(args, 1).unwrap_or_else(|| "info".into()),
                }),
                "clearLogs" => self.enqueue(Job::ClearLogs),

                _ => Err(DataError::UnknownSource(source.into())),
            }
        }
    }

    fn dispatch(&mut self, token: u64, _store: &Store) -> Dispatch {
        #[cfg(not(feature = "runtime"))]
        {
            let _ = token;
            Dispatch::Missing
        }

        #[cfg(feature = "runtime")]
        {
            let Some(job) = self.pending.remove(&token) else {
                return Dispatch::Missing;
            };
            let results = Arc::clone(&self.results);
            Dispatch::Run(Work::Later(Box::new(move |reply: Reply| {
                match runtime() {
                    Ok(rt) => {
                        rt.tokio.spawn(async move {
                            let res = execute(job).await;
                            results
                                .lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .insert(token, res);
                            reply.send(Outcome::Storage(token.to_le_bytes().to_vec()));
                        });
                    }
                    Err(err) => {
                        results
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .insert(token, Err(err));
                        reply.send(Outcome::Storage(token.to_le_bytes().to_vec()));
                    }
                }
            })))
        }
    }

    fn discard(&mut self, token: u64) {
        #[cfg(feature = "runtime")]
        {
            self.pending.remove(&token);
            self.results
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&token);
        }
        #[cfg(not(feature = "runtime"))]
        {
            let _ = token;
        }
    }

    fn parse(
        &mut self,
        _store: &mut Store,
        source: &str,
        _args: &[Value],
        outcome: Outcome,
    ) -> Result<Answer, DataError> {
        #[cfg(not(feature = "runtime"))]
        {
            let _ = outcome;
            Err(DataError::Unavailable(format!("bake-only source {source}")))
        }

        #[cfg(feature = "runtime")]
        {
            let Outcome::Storage(bytes) = outcome else {
                return Err(DataError::Unavailable(format!(
                    "unexpected outcome for {source}"
                )));
            };
            let arr: [u8; 8] = bytes
                .try_into()
                .map_err(|_| DataError::Unavailable(format!("invalid token bytes for {source}")))?;
            let token = u64::from_le_bytes(arr);
            let res = self
                .results
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&token)
                .ok_or_else(|| DataError::Unavailable(format!("missing result for {source}")))?;
            match res {
                Ok(out) => Ok(Answer::Now(out.into_value())),
                Err(msg) => Err(DataError::Unavailable(msg)),
            }
        }
    }

    fn canvas_surfaces(&self) -> Vec<(String, usize)> {
        vec![
            ("stageDots".into(), 2),
            ("schemeKeycaps".into(), 3),
            ("miniKeycap".into(), 3),
            ("kbTexture".into(), 3),
            ("kbPressFx".into(), 11),
        ]
    }

    fn draw_2d(
        &mut self,
        surface: &str,
        args: &[Value],
        ctx: &Context2d,
        frame: &Frame,
    ) -> Result<bool, DrawError> {
        canvas::draw(surface, args, ctx, frame)
    }
}

#[cfg(feature = "runtime")]
fn arg_str(args: &[Value], idx: usize) -> Option<String> {
    args.get(idx).and_then(Value::as_str).map(ToString::to_string)
}

#[cfg(feature = "runtime")]
fn arg_str_req(args: &[Value], idx: usize, source: &str) -> Result<String, DataError> {
    arg_str(args, idx).ok_or_else(|| DataError::BadArguments(source.into()))
}

#[cfg(feature = "runtime")]
fn arg_bool(args: &[Value], idx: usize) -> Option<bool> {
    args.get(idx).and_then(Value::as_bool)
}

#[cfg(feature = "runtime")]
fn arg_f64(args: &[Value], idx: usize) -> Option<f64> {
    args.get(idx).and_then(Value::as_number)
}

#[cfg(all(test, feature = "runtime"))]
mod tests {
    use super::*;
    use std::sync::mpsc;

    #[test]
    fn runtime_loads_isolated_summary_catalog_grammar_keyboards_and_preview() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-exact-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        // SAFETY: single-test process override before runtime OnceLock initializes.
        unsafe {
            std::env::set_var("KEYTAO_USER_ROOT", &dir);
        }

        let mut source = KeyTao::default();
        let mut store = Store::default();

        for (name, args) in [
            ("loadAppPalette", vec![Value::Bool(false)]),
            ("loadAppPalette", vec![Value::Bool(true)]),
            ("loadSummary", vec![]),
            ("loadUnifiedSchemes", vec![]),
            ("loadMobileKeySounds", vec![]),
            ("loadMobileToolbar", vec![]),
            ("loadCatalog", vec![]),
            ("loadGrammarOverview", vec![Value::str(""), Value::str(""), Value::str("")]),
            ("loadThemes", vec![]),
            ("loadKeyboards", vec![Value::str("keytao")]),
            ("loadKeyboardDoc", vec![Value::str(""), Value::Bool(false)]),
            ("loadRimeSync", vec![]),
            ("loadOrphanReport", vec![]),
            ("loadPendingSyncDeletions", vec![]),
            ("loadSubmissionPreview", vec![]),
            ("loadDictChain", vec![Value::str(""), Value::str(""), Value::str(""), Value::str("")]),
            ("loadVersions", vec![]),
            ("loadAppUpdate", vec![]),
            ("loadLogs", vec![Value::str("runtime"), Value::Number(80.0)]),
            (
                "loadCandidatePreview",
                vec![
                    Value::Bool(true),
                    Value::str("horizontal"),
                    Value::Number(17.0),
                    Value::Number(12.0),
                    Value::str("键道 预览"),
                    Value::str("键道6"),
                ],
            ),
        ] {
            let Answer::Later(req) = source.answer(&mut store, name, &args).unwrap() else {
                panic!("{name} expected Answer::Later");
            };
            let token = req.continuation.expect("continuation token");
            let Dispatch::Run(Work::Later(start)) = source.dispatch(token, &store) else {
                panic!("{name} expected Work::Later");
            };
            let (tx, rx) = mpsc::channel();
            start(Reply::new(move |outcome| {
                let _ = tx.send(outcome);
            }));
            let outcome = rx.recv().expect("async outcome");
            let Answer::Now(val) = source.parse(&mut store, name, &args, outcome).unwrap() else {
                panic!("{name} expected Answer::Now");
            };
            assert!(!matches!(val, Value::Unit), "{name} returned unit");
        }

        let surfaces = source.canvas_surfaces();
        assert_eq!(surfaces.len(), 5);
        assert!(surfaces.iter().any(|(name, arity)| name == "kbTexture" && *arity == 3));
        assert!(surfaces.iter().any(|(name, arity)| name == "kbPressFx" && *arity == 11));

        // Verify Canvas Engine v2 extraction on refreshed designer presets (candy-pill & softui).
        let layout = keytao_theme::resolve_keyboard_from_paths(None, None).unwrap();
        let theme_path = dir.join("theme.yaml");
        keytao_theme::theme_store::apply_theme(&theme_path, "keytao.softui").unwrap();
        let softui = keytao_theme::resolve_theme_from_paths_with_system_scheme(
            keytao_theme::default_bundled_theme_path().as_deref(),
            Some(theme_path.as_path()),
            keytao_theme::EffectiveColorScheme::Light,
        );
        let soft_kb = palette::keyboard_preview_from_skin(
            &softui,
            false,
            "键道",
            "新拟态",
            String::new(),
            String::new(),
            &layout,
        );
        assert!(soft_kb.has_highlight_layer, "softui must expose highlight layer");
        assert!(
            soft_kb.rows[0].keys[0].box_shadow.contains(','),
            "softui key must combine highlight + drop shadow layers: {}",
            soft_kb.rows[0].keys[0].box_shadow
        );

        keytao_theme::theme_store::apply_theme(&theme_path, "keytao.candy-pill").unwrap();
        let candy = keytao_theme::resolve_theme_from_paths_with_system_scheme(
            keytao_theme::default_bundled_theme_path().as_deref(),
            Some(theme_path.as_path()),
            keytao_theme::EffectiveColorScheme::Light,
        );
        let candy_kb = palette::keyboard_preview_from_skin(
            &candy,
            false,
            "键道",
            "糖果胶囊",
            String::new(),
            String::new(),
            &layout,
        );
        assert_eq!(candy_kb.kb_texture, "dots");
        assert_eq!(candy_kb.kb_texture_label, "点阵");
        assert!(candy_kb.kb_bg_gradient.starts_with("linear-gradient(90deg,"));
        assert!(candy_kb.has_key_gradients);
        assert!(candy_kb.has_row_or_id_selectors);
        assert_ne!(
            candy_kb.rows[0].keys[0].bg,
            candy_kb.rows[1].keys[0].bg,
            "candy-pill keyRows must tint rows 0 and 1 differently"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }
}
