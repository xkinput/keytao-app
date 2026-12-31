pub mod account;
pub mod addon;
mod addon_store;
#[cfg(target_os = "android")]
pub mod android_jni;
#[cfg(target_os = "windows")]
pub mod app_actions;
pub mod billing;
mod candidate_page_size;
pub mod cdn;
pub mod cloud_items;
pub mod cloud_packages;
pub mod code_suggest;
pub mod component_versions;
pub mod deploy;
pub mod dictionary_editor;
pub mod download;
mod downloaded_addon;
mod generic_rime;
mod grammar_hint;
pub mod grammar_models;
pub mod handwriting_model;
mod http_client;
pub mod ime_host;
pub mod ime_paths;
pub mod ime_settings;
pub mod ime_status;
pub mod input_memory;
pub mod install;
pub mod keyboard_library;
pub mod language_addons;
pub mod learning;
pub mod libjd;
mod libjd_dictionary;
pub mod logs;
mod managed_custom;
pub mod market;
mod package_activation;
#[cfg(test)]
mod package_activation_tests;
pub mod package_cache;
mod package_fs;
pub mod package_migration;
pub mod package_orphans;
pub mod package_schemas;
mod package_store;
pub mod packages;
mod pinyin_addons;
#[cfg(any(
    target_os = "macos",
    target_os = "windows",
    target_os = "linux",
    target_os = "android",
    test
))]
pub mod prediction;
pub(crate) mod profile_parts;
mod remove_filter;
pub mod rime_frost;
pub mod rime_ice;
pub mod rime_lssp;
pub mod rime_mint;
pub mod rime_snow;
pub mod rime_sync;
pub mod runtime_materialize;
pub mod scheme;
pub mod scheme_files;
pub mod scheme_host;
pub mod scheme_info;
pub mod scheme_sync;
pub mod scheme_types;
mod shape_addons;
pub mod speech_models;
pub mod submission;
pub mod system_fonts;
pub mod theme_library;
pub mod tinyasr;
pub mod update;
pub mod upload_bundle;
pub mod user_fonts;
pub mod user_words;
pub mod wanxiang;
#[cfg(any(target_os = "windows", test))]
pub mod windows_public_schemas;
pub use scheme_types::*;

pub mod env;
pub mod error;
pub mod events;
pub mod state;

pub use env::{AppEnv, AppRuntime, Platform};
pub use error::CoreError;
pub use events::{CoreEvent, EventSink};
pub use state::AppState;

#[cfg(test)]
pub(crate) fn set_test_mtime(path: &std::path::Path, modified: SystemTime) {
    let file = {
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            use windows::Win32::Storage::FileSystem::{
                FILE_FLAG_BACKUP_SEMANTICS, FILE_WRITE_ATTRIBUTES,
            };
            let mut opts = fs::OpenOptions::new();
            if fs::metadata(path).is_ok_and(|meta| meta.is_dir()) {
                opts.access_mode(FILE_WRITE_ATTRIBUTES.0)
                    .custom_flags(FILE_FLAG_BACKUP_SEMANTICS.0);
            } else {
                opts.write(true);
            }
            opts.open(path).unwrap()
        }
        #[cfg(not(windows))]
        {
            fs::File::open(path).unwrap()
        }
    };
    file.set_times(fs::FileTimes::new().set_modified(modified))
        .unwrap();
}

#[cfg(test)]
fn run_librime_test_in_child(name: &str) -> bool {
    const CASE: &str = "KEYTAO_APP_CORE_LIBRIME_TEST";
    if std::env::var(CASE).as_deref() == Ok(name) {
        return false;
    }
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", name, "--nocapture"])
        .env(CASE, name)
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&output.stdout);
    for line in stdout.lines() {
        if line.contains("[PROOF]") || line.contains("[BENCH]") {
            println!("{line}");
        }
    }
    assert!(
        output.status.success() && stdout.contains("1 passed; 0 failed;"),
        "{name}: {}\n{stdout}\n{}",
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );
    true
}

use keytao_core::runtime_log::AppOperation;
use std::{
    collections::BTreeMap,
    fs,
    path::PathBuf,
    sync::{Arc, Mutex, MutexGuard, Weak},
    time::{SystemTime, UNIX_EPOCH},
};

#[cfg(test)]
pub(crate) const TEST_STATE_WRITE_KILL: &str = "__test_state_write_kill__";

#[cfg(test)]
#[derive(Default)]
struct TestWriteHook {
    count: usize,
    stop_before: Option<usize>,
    stop_after: Option<usize>,
}

#[cfg(test)]
fn test_write_hooks() -> &'static Mutex<BTreeMap<PathBuf, TestWriteHook>> {
    static HOOKS: std::sync::OnceLock<Mutex<BTreeMap<PathBuf, TestWriteHook>>> =
        std::sync::OnceLock::new();
    HOOKS.get_or_init(Mutex::default)
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum ActiveSpeechDownload {
    SenseVoice { done: u64, total: u64 },
    TinyAsr { language: String, done: u64, total: u64 },
}

pub struct Core {
    self_ref: Weak<Self>,
    env: AppEnv,
    runtime: AppRuntime,
    sink: Arc<dyn EventSink>,
    state: Mutex<AppState>,
    prediction_auth_root: Mutex<Option<PathBuf>>,
    download_cancel: tokio::sync::watch::Sender<u64>,
    speech_download_cancel: tokio::sync::watch::Sender<u64>,
    speech_download_progress: Mutex<Option<ActiveSpeechDownload>>,
    pub(crate) speech_model_lock: tokio::sync::Mutex<()>,
    app_update_package: tokio::sync::Mutex<Option<update::VerifiedPackage>>,
    pub(crate) pending_package: Mutex<()>,
    pub(crate) user_words: Mutex<user_words::UserWordsState>,
    package_word_support: Mutex<BTreeMap<String, package_schemas::PackageWordSupport>>,
    pub(crate) input_memory: input_memory::InputMemoryRuntime,
}

impl Core {
    pub fn new(env: AppEnv, sink: Arc<dyn EventSink>) -> Result<Arc<Core>, CoreError> {
        Self::new_with_runtime(env, sink, AppRuntime::Flutter)
    }

    pub fn new_with_runtime(
        env: AppEnv,
        sink: Arc<dyn EventSink>,
        runtime: AppRuntime,
    ) -> Result<Arc<Core>, CoreError> {
        Self::new_with_download_cancel(env, sink, runtime, tokio::sync::watch::channel(0).0)
    }

    fn new_with_download_cancel(
        env: AppEnv,
        sink: Arc<dyn EventSink>,
        runtime: AppRuntime,
        download_cancel: tokio::sync::watch::Sender<u64>,
    ) -> Result<Arc<Core>, CoreError> {
        let (core, state_file_existed) =
            Self::new_base(env, sink, runtime, download_cancel)?;
        input_memory::on_startup_init(&core, state_file_existed);
        if matches!(core.env.platform, Platform::Windows | Platform::Linux) && state_file_existed {
            let mut state = core.lock_state();
            if !state.onboarding_completed && !state.onboarding_started {
                let mut next = state.clone();
                next.onboarding_completed = true;
                next.onboarding_initialized = true;
                if let Err(error) = next.save(&core.env.data_dir) {
                    tracing::warn!(%error, "Failed to persist existing-user desktop onboarding state");
                }
                *state = next;
            }
        }
        if let Err(error) = AppOperation::run("package_store_migrate", || {
            package_store::PackageStore::new(&core).migrate()
        }) {
            tracing::warn!(%error, "Package store migration will retry at next startup");
        }
        if let Err(error) = AppOperation::run("snow_package_migrate", || {
            addon_store::migrate_snow_package(&core)
        }) {
            tracing::warn!(%error, "Snow package migration will retry at next startup");
        }
        update::prune_app_update_cache(&core);
        download::prune_stale_download_scratch(&core);
        if core.env.platform != Platform::Ios {
            speech_models::prune_stale_files(&core, None);
        }
        packages::package_logos::prune_package_logo_cache(&core);
        Ok(core)
    }

    #[cfg(any(target_os = "linux", target_os = "macos", target_os = "windows"))]
    pub(crate) fn new_for_migration(
        env: AppEnv,
        sink: Arc<dyn EventSink>,
    ) -> Result<Arc<Core>, CoreError> {
        let (core, _) = Self::new_base(
            env,
            sink,
            AppRuntime::Flutter,
            tokio::sync::watch::channel(0).0,
        )?;
        Ok(core)
    }

    fn new_base(
        env: AppEnv,
        sink: Arc<dyn EventSink>,
        runtime: AppRuntime,
        download_cancel: tokio::sync::watch::Sender<u64>,
    ) -> Result<(Arc<Core>, bool), CoreError> {
        let loaded = AppOperation::run("app_state_load", || {
            AppState::load_if_present(&env.data_dir)
        });
        let (state, state_file_existed) = match loaded {
            Ok(Some(state)) => (state, true),
            Ok(None) => (AppState::default(), false),
            Err(CoreError::Parse(_)) => {
                let recovered = AppOperation::run(
                    "app_state_quarantine",
                    || -> Result<_, CoreError> {
                        let mut millis = SystemTime::now()
                            .duration_since(UNIX_EPOCH)
                            .map_err(|error| CoreError::Other(error.to_string()))?
                            .as_millis();
                        let mut quarantine = env
                            .data_dir
                            .join(format!("app-state.json.corrupt-{millis}"));
                        // Preserve earlier quarantines if recovery repeats in one millisecond.
                        while quarantine.try_exists()? {
                            millis += 1;
                            quarantine = env
                                .data_dir
                                .join(format!("app-state.json.corrupt-{millis}"));
                        }
                        fs::rename(env.data_dir.join("app-state.json"), &quarantine)?;
                        Ok(AppState::default())
                    },
                )?;
                (recovered, true)
            }
            Err(error) => return Err(error),
        };
        let core = Arc::new_cyclic(|self_ref| Self {
            self_ref: self_ref.clone(),
            env,
            runtime,
            sink,
            state: Mutex::new(state),
            prediction_auth_root: Mutex::default(),
            download_cancel,
            speech_download_cancel: tokio::sync::watch::channel(0).0,
            speech_download_progress: Mutex::new(None),
            speech_model_lock: tokio::sync::Mutex::new(()),
            app_update_package: tokio::sync::Mutex::new(None),
            pending_package: Mutex::new(()),
            user_words: Mutex::new(user_words::UserWordsState::default()),
            package_word_support: Mutex::default(),
            input_memory: input_memory::InputMemoryRuntime::default(),
        });
        AppOperation::run("package_activation_recover", || {
            package_activation::recover(&core)
        })?;
        *core.lock_state() = AppOperation::run("app_state_reload", || {
            AppState::load(&core.env.data_dir)
        })?;
        Ok((core, state_file_existed))
    }

    pub fn env(&self) -> &AppEnv {
        &self.env
    }

    pub fn runtime(&self) -> AppRuntime {
        self.runtime
    }

    pub fn emit(&self, event: CoreEvent) {
        self.sink.emit(event);
    }

    pub fn cancel_download(&self) {
        self.download_cancel.send_modify(|generation| *generation += 1);
    }

    pub fn cancel_speech_download(&self) {
        self.speech_download_cancel
            .send_modify(|generation| *generation += 1);
    }

    pub(crate) fn subscribe_speech_download_cancel(&self) -> tokio::sync::watch::Receiver<u64> {
        let mut rx = self.speech_download_cancel.subscribe();
        rx.borrow_and_update();
        rx
    }

    pub(crate) fn speech_download_progress(&self) -> Option<(u64, u64)> {
        match self
            .speech_download_progress
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .as_ref()
        {
            Some(ActiveSpeechDownload::SenseVoice { done, total }) => Some((*done, *total)),
            _ => None,
        }
    }

    pub(crate) fn set_speech_download_progress(&self, progress: Option<(u64, u64)>) {
        *self
            .speech_download_progress
            .lock()
            .unwrap_or_else(|error| error.into_inner()) = progress
            .map(|(done, total)| ActiveSpeechDownload::SenseVoice { done, total });
    }

    pub(crate) fn tinyasr_download_progress(&self) -> Option<(String, u64, u64)> {
        match self
            .speech_download_progress
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .as_ref()
        {
            Some(ActiveSpeechDownload::TinyAsr {
                language,
                done,
                total,
            }) => Some((language.clone(), *done, *total)),
            _ => None,
        }
    }

    pub(crate) fn set_tinyasr_download_progress(&self, progress: Option<(String, u64, u64)>) {
        *self
            .speech_download_progress
            .lock()
            .unwrap_or_else(|error| error.into_inner()) = progress.map(|(language, done, total)| {
            ActiveSpeechDownload::TinyAsr {
                language,
                done,
                total,
            }
        });
    }

    pub fn state(&self) -> AppState {
        self.lock_state().clone()
    }

    pub fn set_ios_prediction_auth_root(&self, root: PathBuf) {
        if self.env.platform == Platform::Ios {
            {
                let state = self.lock_state();
                let mut auth_root = self
                    .prediction_auth_root
                    .lock()
                    .unwrap_or_else(|error| error.into_inner());
                account::sync_prediction_auth(&root, state.auth_token.as_deref());
                *auth_root = Some(root.clone());
            }
            speech_models::prune_stale_files(self, Some(&root));
        }
    }

    /// Classify fresh/recovered state once a local IME root can be resolved.
    /// Keep unknown roots pending across both auth writes and restarts.
    pub fn initialize_onboarding(&self, local_schema_dir: Option<PathBuf>) -> Result<(), CoreError> {
        if self.lock_state().onboarding_initialized {
            return Ok(());
        }
        if matches!(self.env.platform, Platform::Windows | Platform::Linux) {
            return AppOperation::run("initialize_onboarding", || {
                let mut state = self.lock_state();
                if state.onboarding_initialized {
                    return Ok(());
                }
                let mut next = state.clone();
                if !next.onboarding_completed {
                    next.onboarding_started = true;
                }
                next.onboarding_initialized = true;
                next.save(&self.env.data_dir)?;
                *state = next;
                Ok(())
            });
        }
        let Some(local_schema_dir) = local_schema_dir else {
            return Ok(());
        };
        AppOperation::run("initialize_onboarding", || {
            let installed = self.env.platform != Platform::Android
                && scheme::check_local_schema(self, Some(local_schema_dir))?.installed;
            let mut state = self.lock_state();
            if state.onboarding_initialized {
                return Ok(());
            }
            let mut next = state.clone();
            next.onboarding_completed |= state::should_complete_onboarding(true, installed);
            next.onboarding_initialized = true;
            // Persist even a fresh user's false value so later installs do not turn
            // a subsequent startup into an old-user migration.
            next.save(&self.env.data_dir)?;
            *state = next;
            Ok(())
        })
    }

    pub fn onboarding(&self) -> state::OnboardingState {
        state::OnboardingState { completed: self.lock_state().onboarding_completed }
    }

    pub fn complete_onboarding(&self) -> Result<(), CoreError> {
        self.update_state(|state| {
            state.onboarding_completed = true;
            state.onboarding_initialized = true;
        })
    }

    /// Serialize updates within this Core. The callback must not re-enter Core.
    /// Publish the snapshot only after the atomic file replacement succeeds.
    pub fn update_state(&self, update: impl FnOnce(&mut AppState)) -> Result<(), CoreError> {
        self.update_state_with_revision_delta(update).map(|_| ())
    }

    #[cfg(test)]
    pub(crate) fn reset_test_write_hook(
        &self,
        stop_before: Option<usize>,
        stop_after: Option<usize>,
    ) {
        let mut hooks = test_write_hooks()
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        hooks.insert(
            self.env.data_dir.clone(),
            TestWriteHook {
                count: 0,
                stop_before,
                stop_after,
            },
        );
    }

    #[cfg(test)]
    pub(crate) fn clear_test_write_hook(&self) {
        test_write_hooks()
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .remove(&self.env.data_dir);
    }

    #[cfg(test)]
    pub(crate) fn test_write_count(&self) -> usize {
        test_write_hooks()
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .get(&self.env.data_dir)
            .map_or(0, |hook| hook.count)
    }

    pub(crate) fn update_state_with_revision_delta(
        &self,
        update: impl FnOnce(&mut AppState),
    ) -> Result<(AppState, u64), CoreError> {
        self.update_state_with_post(update, |_, _, _| Ok(()))
    }

    /// Like `update_state_with_revision_delta`, running `post(&before, &mut next, out)`
    /// inside the same lock *after* dirty and account-change flags are finalized
    /// and *before* persisting to disk. Neither callback may re-enter `Core::lock_state`.
    /// If `post` returns `Err`, nothing is persisted or published.
    pub(crate) fn update_state_with_post<T>(
        &self,
        update: impl FnOnce(&mut AppState) -> T,
        post: impl FnOnce(&AppState, &mut AppState, T) -> Result<(), CoreError>,
    ) -> Result<(AppState, u64), CoreError> {
        let mut state = self.lock_state();
        let before_revision = state.scheme_profile_revision;
        let mut next = state.clone();
        let out = update(&mut next);
        if next.active_scheme != state.active_scheme {
            next.last_deploy = None;
        }
        let synced_settings_changed = next.scheme_sync_settings != state.scheme_sync_settings && {
            let before_aliases = crate::cloud_items::move_aliases_for_account(
                self,
                state.authenticated_account_id(),
            );
            let next_aliases = if next.authenticated_account_id()
                == state.authenticated_account_id()
            {
                before_aliases.clone()
            } else {
                crate::cloud_items::move_aliases_for_account(self, next.authenticated_account_id())
            };
            crate::scheme_sync::canonical_profile_settings_with_aliases(
                &next.scheme_sync_settings,
                &next,
                &next_aliases,
            ) != crate::scheme_sync::canonical_profile_settings_with_aliases(
                &state.scheme_sync_settings,
                &state,
                &before_aliases,
            )
        };
        if next.active_scheme != state.active_scheme
            || next.installed_packages != state.installed_packages
            || synced_settings_changed
        {
            next.scheme_profile_dirty = true;
            if next.scheme_profile_revision.get() == before_revision.get() {
                next.scheme_profile_revision.bump();
            }
        }
        let auth_account_changed =
            state.authenticated_account_id() != next.authenticated_account_id();
        if auth_account_changed {
            // A restored or recreated app state must not adopt an earlier dictionary session.
            next.account_generation =
                getrandom::u64().map_err(|e| CoreError::Other(e.to_string()))?;
        }
        let user_id_changed = state.user.as_ref().and_then(|user| user["id"].as_i64())
            != next.user.as_ref().and_then(|user| user["id"].as_i64());
        if auth_account_changed || user_id_changed {
            next.scheme_cloud_ids.clear();
            next.last_scheme_sync_at = None;
            next.last_cloud_profile = None;
            next.last_local_profile = None;
            next.scheme_profile_dirty = false;
            next.upload_whole_profile = false;
            next.pending_apply = None;
            next.scheme_profile_revision.bump();
        }
        if !(auth_account_changed || user_id_changed) {
            post(&state, &mut next, out)?;
        }
        if next.last_cloud_profile.is_some() != next.last_local_profile.is_some() {
            return Err(CoreError::Other(
                "invalid sync state: last_cloud_profile and last_local_profile must exist together"
                    .into(),
            ));
        }
        let delta = next.scheme_profile_revision.delta_since(before_revision);
        if next != *state || delta != 0 {
            #[cfg(test)]
            let (kill_before, kill_after) = {
                let mut hooks = test_write_hooks()
                    .lock()
                    .unwrap_or_else(|error| error.into_inner());
                if let Some(hook) = hooks.get_mut(&self.env.data_dir) {
                    hook.count += 1;
                    (
                        hook.stop_before == Some(hook.count),
                        hook.stop_after == Some(hook.count),
                    )
                } else {
                    (false, false)
                }
            };
            #[cfg(test)]
            if kill_before {
                return Err(CoreError::Other(TEST_STATE_WRITE_KILL.into()));
            }
            next.save(&self.env.data_dir)?;
            if next.auth_token != state.auth_token {
                let root = self
                    .prediction_auth_root
                    .lock()
                    .unwrap_or_else(|error| error.into_inner());
                if let Some(root) = root.as_deref() {
                    account::sync_prediction_auth(root, next.auth_token.as_deref());
                }
            }
            let prev_account = state.authenticated_account_id();
            let next_account = next.authenticated_account_id();
            *state = next.clone();
            #[cfg(test)]
            if kill_after {
                return Err(CoreError::Other(TEST_STATE_WRITE_KILL.into()));
            }
            drop(state);
            if prev_account != next_account {
                input_memory::on_account_changed(
                    self,
                    prev_account,
                    next_account,
                    next.follow_account_sync,
                );
            }
        }
        Ok((next, delta))
    }

    #[cfg(test)]
    pub(crate) fn import_legacy_state(
        &self,
        auth_token: Option<String>,
        user: Option<serde_json::Value>,
        onboarding_completed: bool,
    ) -> Result<(), CoreError> {
        let auth_token = auth_token.filter(|token| !token.trim().is_empty());
        let user = auth_token.as_ref().and(user);
        self.update_state(move |state| {
            if !state.legacy_imported {
                if state.auth_token.is_none() {
                    state.auth_token = auth_token;
                    state.user = user;
                }
                state.onboarding_completed |= onboarding_completed;
                state.legacy_imported = true;
            }
        })
    }

    pub fn clear_auth(&self) -> Result<(), CoreError> {
        self.update_state(|state| {
            state.auth_token = None;
            state.user = None;
            // A delayed WebView import must not resurrect a cleared session.
            state.legacy_imported = true;
        })
    }

    fn lock_state(&self) -> MutexGuard<'_, AppState> {
        // Callbacks only mutate a candidate snapshot, so a panic cannot publish
        // partial changes to either the persisted or in-memory state.
        self.state.lock().unwrap_or_else(|error| error.into_inner())
    }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod scheme_tests;

#[cfg(test)]
mod install_tests;

#[cfg(test)]
mod package_files_tests;

#[cfg(test)]
mod storage_lifecycle_tests;

#[cfg(test)]
mod learned_words_tests;

#[cfg(test)]
mod input_memory_final_fixes_tests;
