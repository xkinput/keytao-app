//! Pure librime engine wrapper — no D-Bus, no platform I/O.
//! Every consumer (the Flutter app via keytao-app-bridge, the C FFI and the
//! platform IMEs) links against this crate as its rime back-end.

mod build_prune;
pub use build_prune::{is_rime_compiled_output, prune_rime_build_artifacts};
#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
pub mod deploy_child;
pub mod lua_action;
mod deployment_log;
mod deployment_state;
pub use deployment_state::{
    current_deploy_progress, deployment_in_progress, deployment_progress_message,
    mark_deployment_failed, scheme_operation_progress_message, track_usable_input_session,
    DeployProgress, DeployStep, DeploymentState, SchemeConversionProgress,
};
#[cfg(test)]
mod deployment_state_tests;
pub mod english_mode;
mod file_lock;
pub use file_lock::lock_file;
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub mod isolated_deploy;
pub mod library_usage;
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub use isolated_deploy::{package_build_ready, switch_ready_package};
pub mod key_batch;
pub mod learning_rime;
pub mod package_store;
mod prediction;
pub use prediction::{
    ComposingSnapshot, InputMetricsDelta, PredictionCancel, PredictionItem, PredictionKind,
    PredictionProvider, PredictionRequest, PredictionSettings, PredictionTrigger,
};
mod preview;
pub use preview::{CandidatePreview, PreviewCandidate, PreviewRequest};
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "ios"
))]
mod desktop_inputs;
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
mod global_input;
#[cfg(test)]
mod grammar_tests;
mod reload_stamp_cache;
mod runtime_dirs;
pub use runtime_dirs::RuntimeDirs;
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub mod switcher_model;
mod schema_inputs;
#[cfg(test)]
pub(crate) use schema_inputs::record_schema_input_fingerprints;
pub use schema_inputs::schema_input_fingerprints;
mod schema_shortcuts;
pub use schema_shortcuts::SchemaShortcut;
mod rime_lua;
#[cfg(all(
    test,
    any(target_os = "windows", target_os = "macos", target_os = "linux")
))]
mod runtime_access_tests;
pub mod runtime_log;
pub use reload_stamp_cache::ReloadStampCache;
mod schema_switch_request;
pub use schema_switch_request::{
    read_schema_switch_request, request_schema, schema_switch_applied_generation,
    write_file_atomic, SchemaSwitchRequest, SCHEMA_SWITCH_APPLIED_FILE, SCHEMA_SWITCH_REQUEST_FILE,
};
mod user_data_sync;
pub use user_data_sync::{
    cancel_user_data_sync, read_user_data_sync_result, request_user_data_sync, UserDataSyncResult,
    USER_DATA_SYNC_REQUEST_FILE, USER_DATA_SYNC_RESULT_FILE,
};
mod backend;
pub(crate) use backend::ImeBackend;
mod data_dirs;
pub use data_dirs::*;
mod default_custom;
pub use default_custom::*;
mod deployment_markers;
pub use deployment_markers::*;
mod grammar;
pub use grammar::*;
pub mod key_policy;
pub use key_policy::{
    rime_modifier_mask, DEFAULT_SELECT_KEYS, RIME_MOD_ALT, RIME_MOD_CONTROL, RIME_MOD_HYPER,
    RIME_MOD_LOCK, RIME_MOD_META, RIME_MOD_SHIFT, RIME_MOD_SUPER, RIME_RELEASE_MASK,
};
mod locks;
pub use locks::*;
mod lua_files;
pub use lua_files::*;
mod reload_stamp;
pub use reload_stamp::*;
mod schemas;
pub use schemas::*;
mod state;
pub use state::*;

use runtime_log::Level;
use std::{
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicU8, Ordering},
        Arc, Mutex, PoisonError, RwLock, Weak,
    },
    time::{Duration, Instant},
};

pub mod engine_choice;
pub mod libjd;

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows", target_os = "android", target_os = "ios"))]
mod inline_ascii;

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows", target_os = "android", target_os = "ios"))]
pub mod jd_backend;

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows", target_os = "android", target_os = "ios"))]
mod runtime_libjd;
#[cfg(target_os = "android")]
pub use runtime_libjd::{android_libjd_enabled, android_libjd_ready, set_android_libjd_data_root};
#[cfg(target_os = "ios")]
pub use runtime_libjd::active_libjd_schema;
#[cfg(target_os = "linux")]
pub use runtime_libjd::LIBJD_DICTIONARY_MISSING;

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
mod rime;
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub use rime::{deploy, deploy_for_process};

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) use rime::RimeBackend;

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Clone)]
pub struct ImeRuntime(Arc<ImeRuntimeState>);

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Clone)]
pub struct ImeRuntimeSession {
    /// The resolved deployment this session belongs to. Another runtime may
    /// switch the process-wide librime instance to different directories.
    dirs: RimeDataDirs,
    inner: Arc<Mutex<ImeRuntimeSessionInner>>,
    policy: Arc<SessionInputPolicy>,
    context_ascii_mode: Arc<AtomicU8>,
    pending: Arc<Mutex<PendingRuntimeInput>>,
    prediction: Arc<prediction::PredictionRuntime>,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Default)]
struct PendingRuntimeInput {
    state_callback: Option<Arc<dyn Fn() + Send + Sync>>,
    package_menu: Option<switcher_model::Menu>,
    armed_modifier_tap: Option<(u32, Instant)>,
    prediction: prediction::Context,
}

/// Offsets refer to the concatenated commit returned to the host.
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum AiAcceptSource {
    Tab,
    Space,
    Other,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Default)]
struct PredictionCommits {
    composing: Option<(u64, prediction::ComposingOverlay)>,
    skip_composing_request: bool,
    navigated_native_candidates: bool,
    bytes: usize,
    raw: Vec<std::ops::Range<usize>>,
    edited_at: Option<usize>,
    space: bool,
    had_space_press: bool,
    had_tab_press: bool,
    ai_commit_recorded: bool,
    metrics: InputMetricsDelta,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
struct PredictionEntry<'a>(&'a Mutex<PendingRuntimeInput>);

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl Drop for PredictionEntry<'_> {
    fn drop(&mut self) {
        lock_ignore_poison(self.0).prediction.active_entries -= 1;
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl PredictionCommits {
    fn record_ai_accept(&mut self, source: AiAcceptSource, is_correction: bool) {
        self.ai_commit_recorded = true;
        self.metrics.word_commits = self.metrics.word_commits.saturating_add(1);
        self.metrics.ai_accepted_count = self.metrics.ai_accepted_count.saturating_add(1);
        match source {
            AiAcceptSource::Tab => {
                self.metrics.tab_word_commits = self.metrics.tab_word_commits.saturating_add(1);
                self.metrics.ai_accepted_tab_count =
                    self.metrics.ai_accepted_tab_count.saturating_add(1);
            }
            AiAcceptSource::Space => {
                self.metrics.space_word_commits = self.metrics.space_word_commits.saturating_add(1);
                self.metrics.ai_accepted_space_count =
                    self.metrics.ai_accepted_space_count.saturating_add(1);
            }
            AiAcceptSource::Other => {
                self.metrics.ai_accepted_other_count =
                    self.metrics.ai_accepted_other_count.saturating_add(1);
            }
        }
        if is_correction {
            self.metrics.ai_correction_accepted_count =
                self.metrics.ai_correction_accepted_count.saturating_add(1);
        }
    }

    fn composing_candidate(&self, index: usize) -> Option<&Candidate> {
        let (_, overlay) = self.composing.as_ref()?;
        if index < overlay.state.cloud_start? {
            return None;
        }
        overlay.state.candidates.get(index)
    }

    fn step(&mut self, state: &ImeState, raw: Option<std::ops::Range<usize>>) {
        if let Some(raw) = raw {
            self.raw.push(self.bytes + raw.start..self.bytes + raw.end);
        }
        self.bytes += state.committed.as_ref().map_or(0, String::len);
    }

    fn record(self, context: &mut prediction::Context, text: &str) -> bool {
        let mut start = self.edited_at.unwrap_or(0);
        let mut recorded = false;
        for raw in self.raw {
            if raw.end <= start {
                continue;
            }
            if start < raw.start {
                context.record(&text[start..raw.start]);
                recorded = true;
            }
            start = raw.end;
        }
        if start < text.len() {
            context.record(&text[start..]);
            recorded = true;
        }
        recorded
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
struct WeakRuntimeSession {
    dirs: RimeDataDirs,
    inner: Weak<Mutex<ImeRuntimeSessionInner>>,
    policy: Weak<SessionInputPolicy>,
    context_ascii_mode: Weak<AtomicU8>,
    pending: Weak<Mutex<PendingRuntimeInput>>,
    prediction: Weak<prediction::PredictionRuntime>,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl WeakRuntimeSession {
    fn upgrade(&self) -> Option<ImeRuntimeSession> {
        Some(ImeRuntimeSession {
            dirs: self.dirs.clone(),
            inner: self.inner.upgrade()?,
            policy: self.policy.upgrade()?,
            context_ascii_mode: self.context_ascii_mode.upgrade()?,
            pending: self.pending.upgrade()?,
            prediction: self.prediction.upgrade()?,
        })
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Clone)]
struct ImeRuntimeState {
    user_data_dir: Option<PathBuf>,
    shared_data_dir: Option<String>,
    ime_host: bool,
    prediction: Arc<prediction::PredictionRuntime>,
    #[cfg(windows)]
    libjd_server: bool,
}

/// The data directories librime is running for.
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Clone, Debug, PartialEq, Eq)]
struct RimeDataDirs {
    user: PathBuf,
    shared: String,
}

/// State of the single librime instance the process has.
///
/// librime keeps its service, its session map and its config, table and prism
/// caches in process globals, so initializing, finalizing and reloading are
/// process-wide events no matter which [`ImeRuntime`] triggers them. Keeping
/// the barrier, the generation and the session registry per runtime would let
/// one runtime finalize librime while another runtime's sessions still hold
/// live session ids.
///
/// Reloads lock `initialized` → write barrier → `sessions` → session inner →
/// global input → librime. UI paths pin a read barrier, release `initialized`,
/// and try their session/native locks before accessing shared input state.
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
struct ProcessRimeState {
    /// The directories librime is initialized for, `None` while it is down.
    initialized: Mutex<Option<RimeDataDirs>>,
    libjd: Mutex<Option<runtime_libjd::ActiveJd>>,
    /// Bumped whenever librime was torn down; a session whose generation is
    /// behind rebuilds its engine before its next call.
    generation: AtomicU64,
    /// Held for reading while a session touches its engine and for writing
    /// while librime is torn down, so that no session call can race a
    /// finalize/initialize cycle.
    reload_barrier: RwLock<()>,
    /// Every session handed out in this process. A teardown must drop their
    /// engines before finalizing librime; entries die with their session.
    sessions: Mutex<Vec<WeakRuntimeSession>>,
    build: EngineBuildLock,
    prewarm_pass: EngineBuildLock,
    package_reload: Mutex<Option<(PathBuf, String, u64)>>,
    prewarm_scheduled: AtomicBool,
    lua_retry_after: Mutex<Option<(PathBuf, Instant)>>,
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    global_input: Mutex<Option<global_input::GlobalInput>>,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
static PROCESS_RIME: ProcessRimeState = ProcessRimeState {
    initialized: Mutex::new(None),
    libjd: Mutex::new(None),
    generation: AtomicU64::new(0),
    reload_barrier: RwLock::new(()),
    sessions: Mutex::new(Vec::new()),
    build: EngineBuildLock::new(),
    prewarm_pass: EngineBuildLock::new(),
    package_reload: Mutex::new(None),
    prewarm_scheduled: AtomicBool::new(false),
    lua_retry_after: Mutex::new(None),
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    global_input: Mutex::new(None),
};

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl ProcessRimeState {
    /// Drop the engine of every live session so that librime is left without a
    /// single strong reference to its cached config, tables and prisms.
    /// The ascii_mode of each engine is carried over to its replacement.
    /// Callers hold the reload barrier for writing.
    fn drop_live_engines(&self) {
        let mut sessions = lock_ignore_poison(&self.sessions);
        sessions.retain(|session| {
            if let Some(pending) = session.pending.upgrade() {
                if let Some(prediction) = session.prediction.upgrade() {
                    prediction.cancel_queued(&pending);
                }
                let mut pending = lock_ignore_poison(&pending);
                pending.package_menu = None;
                pending.armed_modifier_tap = None;
                pending.prediction.clear();
            }
            let Some(session) = session.inner.upgrade() else {
                return false;
            };
            let mut inner = lock_ignore_poison(&session);
            inner.usable = None;
            if let Some(engine) = inner.engine.take() {
                inner.carried_ascii_mode = Some(engine.is_ascii_mode());
                inner.carried_english_mode = Some(inner.english_mode.is_english(engine.as_ref()));
            }
            true
        });
    }

    fn register(&self, session: &ImeRuntimeSession) {
        let mut sessions = lock_ignore_poison(&self.sessions);
        sessions.retain(|session| session.inner.strong_count() > 0);
        sessions.push(WeakRuntimeSession {
            dirs: session.dirs.clone(),
            inner: Arc::downgrade(&session.inner),
            policy: Arc::downgrade(&session.policy),
            context_ascii_mode: Arc::downgrade(&session.context_ascii_mode),
            pending: Arc::downgrade(&session.pending),
            prediction: Arc::downgrade(&session.prediction),
        });
    }

    fn refresh_prediction_settings(&self, root: &Path) {
        let settings = PredictionSettings::read(root);
        for session in lock_ignore_poison(&self.sessions).iter() {
            if session.dirs.user == root {
                if let Some(pending_arc) = session.pending.upgrade() {
                    let mut pending = lock_ignore_poison(&pending_arc);
                    if pending.prediction.settings != settings {
                        if let Some(prediction) = session.prediction.upgrade() {
                            prediction.cancel_queued(&pending_arc);
                        }
                        pending.prediction.clear();
                        pending.prediction.settings = settings.clone();
                    }
                }
            }
        }
    }

    /// Callers hold the reload barrier; acknowledge only after every live
    /// session has been rebuilt and received the same request.
    fn apply_switch_request(
        &self,
        root: &Path,
        extra: Option<&dyn ImeBackend>,
        request: Option<&SchemaSwitchRequest>,
    ) -> Result<(), String> {
        if request.is_none() {
            return Ok(());
        }
        let active_schema = request
            .and_then(|request| request.schema_id.clone())
            .or_else(|| current_schema_id_from_dir(root));
        let schema_root = rime::loaded_schema_root(root);
        let schema_root = schema_root.as_path();
        let sessions = lock_ignore_poison(&self.sessions);
        let apply = |engine: &dyn ImeBackend| -> Result<(), String> {
            if let Some(request) = request {
                #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
                {
                    let mut global = lock_ignore_poison(&self.global_input);
                    let global =
                        global_input::GlobalInput::get(&mut global, engine, root, schema_root);
                    if let Some(id) = request.schema_id.as_deref() {
                        global.request_schema(id);
                    }
                    if !engine.is_composing() {
                        global.apply(engine, schema_root)?;
                    }
                    let before = global_input::InputState::read(engine);
                    engine.apply_switch_request(request, false)?;
                    global.publish(&before, &global_input::InputState::read(engine));
                }
                #[cfg(any(target_os = "android", target_os = "ios"))]
                engine.apply_switch_request(request, false)?;
            }
            Ok(())
        };
        let mut applied = false;
        let mut live = None;
        for session in sessions.iter().filter_map(WeakRuntimeSession::upgrade) {
            let mut inner = lock_ignore_poison(&session.inner);
            if !inner.ime_host || inner.user_data_dir != root {
                continue;
            }
            ImeRuntimeSession::rebuild_engine(&mut inner, root, &session.pending)?;
            let ImeRuntimeSessionInner {
                engine,
                applied_input_version,
                #[cfg(any(target_os = "android", target_os = "ios"))]
                pending_schema_id,
                ..
            } = &mut *inner;
            if let Some(engine) = engine.as_deref() {
                apply(engine)?;
                #[cfg(any(target_os = "android", target_os = "ios"))]
                if let Some(id) = request.and_then(|request| request.schema_id.as_deref()) {
                    if engine.is_composing() {
                        *pending_schema_id = Some(id.to_owned());
                    } else {
                        engine.select_schema(id)?;
                        engine.apply_reset_switch_request(schema_root)?;
                        engine.apply_ascii_mode(false);
                        publish_current_schema(schema_root, id);
                    }
                }
                if session.policy.current() == InputContextPolicy::default()
                    && session.context_ascii_mode.load(Ordering::Acquire) == 0
                {
                    let state = global_input::InputState::read(engine);
                    if Some(&state.schema_id) == active_schema.as_ref() {
                        live = Some(state);
                    }
                }
                *applied_input_version = 0;
                applied = true;
            }
        }
        if let Some(engine) = extra {
            apply(engine)?;
            #[cfg(any(target_os = "android", target_os = "ios"))]
            if let Some(id) = request.and_then(|request| request.schema_id.as_deref()) {
                engine.select_schema(id)?;
                engine.apply_reset_switch_request(schema_root)?;
                publish_current_schema(schema_root, id);
            }
            let state = global_input::InputState::read(engine);
            if Some(&state.schema_id) == active_schema.as_ref() {
                live = Some(state);
            }
            applied = true;
        }
        if applied {
            if let Some(request) = request {
                schema_switch_request::acknowledge(schema_root, request.generation)?;
                if let Some(state) = live {
                    self.publish_live_switches(root, schema_root, &state);
                }
            }
        }
        Ok(())
    }

    fn apply_pending_switch_request(&self, root: &Path) -> Result<(), String> {
        let request = RimeBackend::prepare_switch_request(root)?;
        self.apply_switch_request(root, None, request.as_ref())
    }

    fn publish_live_switches(&self, root: &Path, schema_root: &Path, state: &global_input::InputState) {
        if let Some(dirs) = rime::loaded_runtime().filter(|dirs| dirs.user_data_dir == schema_root) {
            schema_switch_request::publish_live_state(root, &dirs, state);
        }
    }

    /// Tear librime down when it is up for different directories, so that the
    /// caller can bring it back up for the ones it wants. Every live engine is
    /// dropped first, exactly like a reload.
    /// The caller holds the reload barrier for writing through initialization.
    fn shutdown_for_dir_change(
        &self,
        initialized: &mut Option<RimeDataDirs>,
        wanted: &RimeDataDirs,
        package_changed: bool,
    ) -> Result<(), String> {
        match initialized.as_ref() {
            None => return Ok(()),
            Some(current) if current == wanted && !package_changed => return Ok(()),
            Some(_) => {}
        }
        self.drop_live_engines();
        if package_changed {
            for session in lock_ignore_poison(&self.sessions)
                .iter()
                .filter_map(WeakRuntimeSession::upgrade)
            {
                let mut inner = lock_ignore_poison(&session.inner);
                inner.carried_ascii_mode = None;
                inner.carried_english_mode = None;
                inner.applied_input_version = 0;
                inner.last_input_state = None;
                #[cfg(any(target_os = "android", target_os = "ios"))]
                {
                    inner.pending_schema_id = None;
                }
            }
            *lock_ignore_poison(&self.lua_retry_after) = None;
            *lock_ignore_poison(&rime_lua::SAVE_RETRY) = None;
            rime_lua::RELOAD_PENDING.store(false, Ordering::Release);
        }
        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        {
            *lock_ignore_poison(&self.global_input) = None;
        }
        *initialized = None;
        self.generation.fetch_add(1, Ordering::SeqCst);
        self.finalize_backend()
    }
}

/// Finalize librime and initialize it again for these directories.
///
/// Every engine handed out by an [`ImeRuntime`] in this process is dropped
/// first: librime only re-reads a deployment once the last session holding its
/// cached config and dictionaries is gone, and a session that survived the
/// finalize would be talking to a torn-down engine.
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub fn reinitialize(user_data_dir: String, shared_data_dir: String) -> Result<(), String> {
    let _build = PROCESS_RIME
        .build
        .acquire()
        .ok_or("Rime engine build timed out")?;
    let dirs = RimeDataDirs {
        user: PathBuf::from(&user_data_dir),
        shared: shared_data_dir.clone(),
    };
    let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
    let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
    if deployment_in_progress(&dirs.user) {
        return Err("Rime deployment is busy".into());
    }
    let runtime = RuntimeDirs::resolve(&dirs.user, Path::new(&dirs.shared))?;
    let changed = PROCESS_RIME.using_libjd() || rime::loaded_package_changed(&runtime);
    if changed {
        PROCESS_RIME.shutdown_for_dir_change(&mut initialized, &dirs, true)?;
    } else {
        PROCESS_RIME.drop_live_engines();
        PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
    }
    let result = rime::reinitialize_resolved_runtime(&dirs.user, &runtime);
    *initialized = result.is_ok().then_some(dirs);
    result
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) fn with_rime_finalized(
    action: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    let _build = PROCESS_RIME
        .build
        .acquire()
        .ok_or("Rime engine build timed out")?;
    let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
    let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
    PROCESS_RIME.drop_live_engines();
    *initialized = None;
    PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
    PROCESS_RIME.finalize_backend()?;
    action()
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
struct ImeRuntimeSessionInner {
    user_data_dir: PathBuf,
    ime_host: bool,
    #[cfg(windows)]
    libjd_server: bool,
    /// `None` after teardown. Pending switch requests rebuild all live engines
    /// before acknowledgment; other reloads rebuild lazily on the next access.
    engine: Option<Box<dyn ImeBackend>>,
    usable: Option<Arc<()>>,
    generation: u64,
    /// ascii_mode of the engine that was dropped, restored on the rebuilt one.
    carried_ascii_mode: Option<bool>,
    carried_english_mode: Option<bool>,
    english_mode: english_mode::EnglishModeController,
    #[cfg(any(target_os = "android", target_os = "ios"))]
    pending_schema_id: Option<String>,
    applied_input_version: u64,
    last_input_state: Option<global_input::InputState>,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl ImeRuntime {
    pub fn new() -> Self {
        Self::with_optional_dirs(None, None)
    }

    pub fn with_dirs(
        user_data_dir: impl Into<PathBuf>,
        shared_data_dir: impl Into<String>,
    ) -> Self {
        Self::with_optional_dirs(Some(user_data_dir.into()), Some(shared_data_dir.into()))
    }

    fn with_optional_dirs(user_data_dir: Option<PathBuf>, shared_data_dir: Option<String>) -> Self {
        Self(Arc::new(ImeRuntimeState {
            user_data_dir,
            shared_data_dir,
            ime_host: false,
            prediction: Arc::new(prediction::PredictionRuntime::default()),
            #[cfg(windows)]
            libjd_server: false,
        }))
    }

    pub fn set_prediction_provider(&self, provider: Option<Arc<dyn PredictionProvider>>) {
        self.0.prediction.set_provider(provider);
        self.clear_prediction_context();
    }

    pub fn clear_prediction_context(&self) {
        self.0.prediction.cancel_all();
        let mut callbacks = Vec::new();
        for session in lock_ignore_poison(&PROCESS_RIME.sessions).iter() {
            if session.prediction.as_ptr() == Arc::as_ptr(&self.0.prediction) {
                if let Some(pending) = session.pending.upgrade() {
                    let mut pending = lock_ignore_poison(&pending);
                    let had_loading = pending.prediction.loading.is_some();
                    pending.prediction.clear();
                    if had_loading {
                        if let Some(callback) = pending.state_callback.clone() {
                            callbacks.push(callback);
                        }
                    }
                }
            }
        }
        for callback in callbacks {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback()));
        }
    }

    /// Allow only an IME host process to apply and acknowledge switch requests.
    /// App previews, test input and deployment runtimes must keep the default.
    pub fn with_ime_host(mut self) -> Self {
        Arc::make_mut(&mut self.0).ime_host = true;
        self
    }

    #[cfg(windows)]
    pub fn with_libjd_server(mut self) -> Self {
        Arc::make_mut(&mut self.0).libjd_server = true;
        self
    }

    pub fn switch_package(&self, key: &str) -> Result<(), String> {
        let dirs = self.data_dirs()?;
        switch_ready_package(&dirs.user, Path::new(&dirs.shared), key)
    }

    fn switch_package_from_ime(
        &self,
        key: &str,
        schema_id: Option<&str>,
        finish_composition: impl FnOnce(),
    ) -> Result<(), String> {
        // Keep a local stamp watcher from reloading between publishing the
        // switch and bringing up the selected package's runtime.
        let mut applied = try_lock_ignore_poison(&PROCESS_RIME.package_reload)
            .ok_or("Rime package reload is busy")?;
        let dirs = self.data_dirs()?;
        if !engine_choice::is_enabled(&dirs.user) {
            return Err("The input engine is disabled".into());
        }
        if deployment_in_progress(&dirs.user) {
            return Err("Rime deployment is busy".into());
        }
        isolated_deploy::try_switch_ready_package_with_schema(
            &dirs.user,
            Path::new(&dirs.shared),
            key,
            schema_id,
            PROCESS_RIME.using_libjd(),
        )?;
        let signature = ReloadStamp::current_signature(&dirs.user);
        finish_composition();
        self.reload_without_deploy_inner()?;
        let target = RuntimeDirs::isolated_user_data_dir(&dirs.user, key);
        if !PROCESS_RIME.using_libjd()
            && target.as_deref() != Some(rime::loaded_schema_root(&dirs.user).as_path())
        {
            return Err(PACKAGE_SWITCH_PENDING.into());
        }
        *applied = signature.map(|signature| (dirs.user, signature, self.generation()));
        Ok(())
    }

    pub fn has_applied_package_switch(&self, signature: &str) -> bool {
        lock_ignore_poison(&PROCESS_RIME.package_reload)
            .as_ref()
            .is_some_and(|(root, applied, generation)| {
                applied == signature
                    && *generation == self.generation()
                    && self.data_dirs().is_ok_and(|dirs| dirs.user == *root)
            })
    }

    fn apply_pending_switch_request(&self, root: &Path) -> Result<(), String> {
        if self.0.ime_host {
            PROCESS_RIME.apply_pending_switch_request(root)?;
        }
        Ok(())
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    fn apply_pending_user_data_sync(&self, root: &Path, runtime_root: &Path) -> Result<bool, String> {
        if !self.0.ime_host {
            return Ok(false);
        }
        let Some(generation) = user_data_sync::claim(runtime_root)? else {
            return Ok(false);
        };
        // RimeSyncUserData destroys all native sessions before releasing userdbs.
        PROCESS_RIME.drop_live_engines();
        let outcome = rime::sync_user_data_and_wait(runtime_root);
        PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
        let rebuilt = PROCESS_RIME.apply_pending_switch_request(root);
        user_data_sync::finish(runtime_root, generation, outcome.and(rebuilt))?;
        Ok(true)
    }

    /// What the linked librime can do natively, see [`EngineCapabilities`].
    pub fn capabilities(&self) -> EngineCapabilities {
        engine_capabilities()
    }

    /// Whether the process-wide librime instance is running for this runtime's
    /// directories. Waits for an in-flight initialization/reload so callers
    /// deciding whether to retire handles do not mistake contention for teardown.
    pub fn is_initialized(&self) -> bool {
        let Ok(dirs) = self.data_dirs() else {
            return false;
        };
        lock_ignore_poison(&PROCESS_RIME.initialized).as_ref() == Some(&dirs)
    }

    /// Release this runtime before removing its isolated data directory.
    pub fn shutdown(&self) -> Result<(), String> {
        let dirs = self.data_dirs()?;
        let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
        if initialized.as_ref() != Some(&dirs) {
            return Ok(());
        }
        let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
        PROCESS_RIME.drop_live_engines();
        *initialized = None;
        PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
        PROCESS_RIME.finalize_backend()
    }

    fn stop_if_disabled(&self, dirs: &RimeDataDirs) -> Result<bool, String> {
        if engine_choice::is_enabled(&dirs.user) {
            return Ok(false);
        }
        self.shutdown()?;
        Ok(true)
    }

    /// Initialize and deploy. Idempotent per process: librime can only run for
    /// one pair of directories, so a second runtime asking for the ones it is
    /// already running for is a no-op instead of a second deployment.
    pub fn init(&self) -> Result<(), String> {
        let _build = PROCESS_RIME
            .build
            .acquire()
            .ok_or("Rime engine build timed out")?;
        let dirs = self.data_dirs()?;
        if self.0.ime_host && self.stop_if_disabled(&dirs)? {
            return Ok(());
        }
        if self.activate_libjd(&dirs, false)? {
            return Ok(());
        }
        if deployment_in_progress(&dirs.user)
            && !deployment_state::failed_deployment_owned_by_process(&dirs.user)
        {
            return Err("Rime deployment is busy".into());
        }
        runtime_log::init_for_engine(&dirs.user);
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let mut deployed = false;
        let result = (|| {
            let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
            let runtime = RuntimeDirs::resolve(&dirs.user, Path::new(&dirs.shared))?;
            let changed = PROCESS_RIME.using_libjd() || rime::loaded_package_changed(&runtime);
            if initialized.as_ref() == Some(&dirs) && !changed {
                return Ok(());
            }

            let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
            if deployment_in_progress(&dirs.user)
                && !deployment_state::failed_deployment_owned_by_process(&dirs.user)
            {
                return Err("Rime deployment is busy".into());
            }
            PROCESS_RIME.shutdown_for_dir_change(&mut initialized, &dirs, changed)?;
            deploy(
                dirs.user.to_string_lossy().into_owned(),
                dirs.shared.clone(),
            )?;
            // Deployment may have just enabled or disabled Wanxiang grammar.
            rime::reinitialize_rime(
                dirs.user.to_string_lossy().into_owned(),
                dirs.shared.clone(),
            )?;
            deployed = true;
            *initialized = Some(dirs);
            Ok(())
        })();
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "init",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                deployed = deployed,
                ok = result.is_ok()
            );
        }
        result
    }

    pub fn init_without_deploy(&self) -> Result<(), String> {
        let _build = PROCESS_RIME
            .build
            .acquire()
            .ok_or("Rime engine build timed out")?;
        let dirs = self.data_dirs()?;
        if self.stop_if_disabled(&dirs)? {
            return Ok(());
        }
        if self.activate_libjd(&dirs, false)? {
            return Ok(());
        }
        runtime_log::init_for_engine(&dirs.user);
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let result = (|| {
            let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
            let runtime = RuntimeDirs::resolve(&dirs.user, Path::new(&dirs.shared))?;
            let changed = PROCESS_RIME.using_libjd() || rime::loaded_package_changed(&runtime);
            if initialized.as_ref() == Some(&dirs) && !changed {
                return Ok(());
            }
            if deployment_in_progress(&dirs.user) {
                return Err("Rime deployment is busy".into());
            }

            let schema_state = resolved_schema_install_state(&runtime);
            if !schema_state.installed {
                return Err(
                    "no KeyTao scheme is installed; install one in the KeyTao app first".into(),
                );
            }
            if !schema_state.deployed {
                return Err(
                    "the installed KeyTao scheme has not been deployed in the KeyTao app".into(),
                );
            }

            #[cfg(target_os = "windows")]
            {
                if windows_rime_build_repair_required(&dirs.user) {
                    return Err(
                        "Windows RIME build repair is pending; open the KeyTao app to finish it"
                            .into(),
                    );
                }
                patch_windows_lua_compatibility(&runtime.user_data_dir)?;
            }

            let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
            PROCESS_RIME.shutdown_for_dir_change(&mut initialized, &dirs, changed)?;
            rime::setup_resolved_runtime(&dirs.user, &runtime, DeployProcess::InProcess)?;
            *initialized = Some(dirs);
            Ok(())
        })();
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "init",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                deployed = false,
                ok = result.is_ok()
            );
        }
        result
    }

    /// Inspect a private session in the existing mobile runtime without saving a schema.
    #[cfg(any(target_os = "android", target_os = "ios"))]
    pub fn preview_candidates(&self, page_size: Option<u8>) -> Result<CandidatePreview, String> {
        let dirs = self.data_dirs()?;
        let needs_reload = {
            let initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
            if initialized.is_none() {
                false
            } else if initialized.as_ref() != Some(&dirs) {
                true
            } else {
                let applied = lock_ignore_poison(&PROCESS_RIME.package_reload);
                applied.as_ref().is_none_or(|(root, signature, generation)| {
                    *generation != self.generation()
                        || *root != dirs.user
                        || ReloadStamp::current_signature(&dirs.user).as_deref()
                            != Some(signature.as_str())
                })
            }
        };
        if needs_reload {
            let _ = self.reload_without_deploy_changed();
        }
        let initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
        let _barrier = PROCESS_RIME
            .reload_barrier
            .read()
            .unwrap_or_else(PoisonError::into_inner);
        if initialized.is_none() {
            // An App can open settings before its keyboard/IME has started librime.
            return rime::preview_deployed_candidates(
                &dirs.user,
                &PreviewRequest { page_size },
                None,
            );
        }
        if initialized.as_ref() != Some(&dirs) {
            return Err("candidate preview runtime is not initialized".into());
        }
        let schema = deployed_schema_id_from_dir(&dirs.user).ok_or("no active deployed schema")?;
        rime::preview_session(&schema, &PreviewRequest { page_size }, true)
    }

    pub fn reload_without_deploy(&self) -> Result<(), String> {
        self.reload_without_deploy_changed().map(|_| ())
    }

    pub fn reload_without_deploy_changed(&self) -> Result<bool, String> {
        let applied = lock_ignore_poison(&PROCESS_RIME.package_reload);
        if applied.as_ref().is_some_and(|(root, signature, generation)| {
            *generation == self.generation()
                && self.data_dirs().is_ok_and(|dirs| dirs.user == *root)
                && ReloadStamp::current_signature(root).as_deref() == Some(signature.as_str())
        }) {
            return Ok(false);
        }
        self.reload_without_deploy_inner()
    }

    fn reload_without_deploy_inner(&self) -> Result<bool, String> {
        let _build = PROCESS_RIME
            .build
            .acquire()
            .ok_or("Rime engine build timed out")?;
        let dirs = self.data_dirs()?;
        if self.stop_if_disabled(&dirs)? {
            return Ok(true);
        }
        if self.activate_libjd(&dirs, true)? {
            PROCESS_RIME.refresh_prediction_settings(&dirs.user);
            return Ok(true);
        }
        if deployment_in_progress(&dirs.user) {
            return Err("Rime deployment is busy".into());
        }
        runtime_log::init_for_engine(&dirs.user);
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let result = (|| {
            let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
            if deployment_in_progress(&dirs.user) {
                return Err("Rime deployment is busy".into());
            }
            let runtime = RuntimeDirs::resolve(&dirs.user, Path::new(&dirs.shared))?;
            let package_changed = PROCESS_RIME.using_libjd() || rime::loaded_package_changed(&runtime);
            if self.0.ime_host
                && runtime.active_package_key.is_some()
                && ReloadStamp::package_key(&ReloadStamp::path(&dirs.user))
                    .is_some_and(|key| runtime.active_package_key.as_deref() != Some(key.as_str()))
            {
                return Err(PACKAGE_SWITCH_PENDING.into());
            }
            let schema_state = resolved_schema_install_state(&runtime);
            if self.0.ime_host
                && !schema_state.deployed
                && initialized.as_ref() == Some(&dirs)
                && PROCESS_RIME.using_libjd()
                && engine_choice::preferred(&dirs.user) == engine_choice::PackageEngine::Rime
            {
                // An explicit mode switch must take effect even without a Rime build.
                let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
                if deployment_in_progress(&dirs.user) {
                    return Err("Rime deployment is busy".into());
                }
                PROCESS_RIME.shutdown_for_dir_change(&mut initialized, &dirs, true)?;
                return Ok(true);
            }
            if schema_state.schemas.is_empty() {
                if runtime.active_package_key.is_some() {
                    return Err("请在键道 App 部署此方案包".into());
                }
                if initialized.as_ref() == Some(&dirs) {
                    let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
                    PROCESS_RIME.drop_live_engines();
                    *initialized = None;
                    PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
                    PROCESS_RIME.finalize_backend()?;
                }
                return Ok(true);
            }
            if !schema_state.deployed {
                return Err(
                    "the installed KeyTao scheme has not been deployed in the KeyTao app".into(),
                );
            }

            let barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
            if deployment_in_progress(&dirs.user) {
                return Err("Rime deployment is busy".into());
            }
            if runtime.active_package_key.is_none() {
                regenerate_rime_lua_for_ime(&dirs.user);
            }
            // A schema signal can replace a deployment signal before the IME sees it.
            if self.0.ime_host
                && initialized.as_ref() == Some(&dirs)
                && !package_changed
                && rime::loaded_deployment_is_current(&runtime)
                && rime::loaded_lua_is_current(&dirs.user)
            {
                #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
                if self.apply_pending_user_data_sync(&dirs.user, &runtime.user_data_dir)? {
                    return Ok(true);
                }
                let schema_root = rime::loaded_schema_root(&dirs.user);
                let request = schema_switch_request::read_at(&schema_root)?;
                let schema_stamp = std::fs::read_to_string(ReloadStamp::path(&dirs.user))
                    .ok()
                    .is_some_and(|stamp| {
                        stamp.starts_with(&format!("schema:{}:", request.generation))
                    });
                if schema_stamp || (request.schema_id.is_some()
                    && schema_switch_request::pending_for_process(&schema_root)?.is_some()) {
                    self.apply_pending_switch_request(&dirs.user)?;
                    return Ok(request.schema_id.is_some());
                }
            }
            if package_changed {
                PROCESS_RIME.shutdown_for_dir_change(&mut initialized, &dirs, true)?;
            } else {
                PROCESS_RIME.drop_live_engines();
                PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
            }
            let result = rime::reinitialize_resolved_runtime(&dirs.user, &runtime);
            *initialized = result.is_ok().then(|| dirs.clone());
            let result = result.and_then(|()| self.apply_pending_switch_request(&dirs.user));
            #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
            let result = result.and_then(|()| {
                self.apply_pending_user_data_sync(&dirs.user, &runtime.user_data_dir)
                    .map(|_| ())
            });
            drop(barrier);
            result.map(|()| true)
        })();
        if result.is_ok() {
            PROCESS_RIME.refresh_prediction_settings(&dirs.user);
        }
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "reload",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                deployed = false,
                ok = result.is_ok()
            );
        }
        result
    }

    pub fn generation(&self) -> u64 {
        PROCESS_RIME.generation.load(Ordering::SeqCst)
    }

    /// Rebuild the focused engine first on the caller's worker. Rime also
    /// rebuilds its peers, while ime-jd can restart idle sessions as needed.
    /// Keys can take the build gate between session rebuilds.
    /// Returns whether any session was rebuilt.
    pub fn prewarm(&self, focused: Option<&ImeRuntimeSession>) -> Result<bool, String> {
        let dirs = self.data_dirs()?;
        let pass = PROCESS_RIME
            .prewarm_pass
            .acquire()
            .ok_or("Rime engine build timed out")?;
        PROCESS_RIME
            .prewarm_scheduled
            .store(true, Ordering::Release);
        let mut changed = Vec::new();
        let result = (|| {
            let acquire = || {
                PROCESS_RIME
                    .build
                    .acquire_background()
                    .ok_or("Rime engine build timed out")
            };
            let mut worker = acquire()?;
            let initial_generation = self.generation();
            let mut generation = initial_generation;
            if self.stop_if_disabled(&dirs)? {
                return Ok(self.generation() != initial_generation);
            }
            if deployment_in_progress(&dirs.user) {
                return Err("Rime deployment is busy".into());
            }
            let libjd = PROCESS_RIME.using_libjd();
            let mut focused = focused.cloned();
            loop {
                let mut sessions: Vec<_> = lock_ignore_poison(&PROCESS_RIME.sessions)
                    .iter()
                    .filter_map(WeakRuntimeSession::upgrade)
                    .filter(|session| session.dirs == dirs)
                    .collect();
                if let Some(first) = focused.take().filter(|session| session.dirs == dirs) {
                    sessions.retain(|session| !Arc::ptr_eq(&session.inner, &first.inner));
                    sessions.insert(0, first);
                }
                if libjd {
                    // Each jd_init scans the whole dictionary even when contexts share its bytes.
                    sessions.truncate(1);
                }
                if self.generation() != generation {
                    return Err("Rime generation changed".into());
                }
                // Lua refresh may finalize librime; never do it while holding
                // the pending-input mutex needed by host callbacks.
                if let Some(session) = sessions.first() {
                    session.try_finish_lua_reload();
                    generation = self.generation();
                }
                drop(worker);
                let mut worked = false;
                for session in sessions {
                    let _worker = acquire()?;
                    if self.generation() != generation {
                        return Err("Rime generation changed".into());
                    }
                    let initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
                    if initialized.as_ref() != Some(&dirs) {
                        return Err("librime is running for other data directories".into());
                    }
                    let barrier = PROCESS_RIME
                        .reload_barrier
                        .read()
                        .unwrap_or_else(PoisonError::into_inner);
                    drop(initialized);
                    let mut inner = lock_ignore_poison(&session.inner);
                    if inner.generation != generation || inner.engine.is_none() {
                        let rime = (!libjd).then(rime::rime_api_lock);
                        if self.generation() != generation {
                            return Err("Rime generation changed".into());
                        }
                        if deployment_in_progress(&dirs.user) {
                            return Err("Rime deployment is busy".into());
                        }
                        ImeRuntimeSession::rebuild_engine(
                            &mut inner,
                            &dirs.user,
                            &session.pending,
                        )?;
                        drop(rime);
                        changed.push(session.clone());
                        worked = true;
                    }
                    drop(inner);
                    drop(barrier);
                }
                if !worked || libjd {
                    return Ok(generation != initial_generation || !changed.is_empty());
                }
                worker = acquire()?;
            }
        })();
        PROCESS_RIME
            .prewarm_scheduled
            .store(false, Ordering::Release);
        drop(pass);
        for session in changed {
            let callback = lock_ignore_poison(&session.pending).state_callback.clone();
            if let Some(callback) = callback {
                callback();
            }
        }
        result
    }

    pub fn reload(&self) -> Result<(), String> {
        let _build = PROCESS_RIME
            .build
            .acquire()
            .ok_or("Rime engine build timed out")?;
        let dirs = self.data_dirs()?;
        if self.stop_if_disabled(&dirs)? {
            return Ok(());
        }
        if self.activate_libjd(&dirs, true)? {
            return Ok(());
        }
        if deployment_in_progress(&dirs.user)
            && !deployment_state::failed_deployment_owned_by_process(&dirs.user)
        {
            return Err("Rime deployment is busy".into());
        }
        runtime_log::init_for_engine(&dirs.user);
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);

        let barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
        if deployment_in_progress(&dirs.user)
            && !deployment_state::failed_deployment_owned_by_process(&dirs.user)
        {
            return Err("Rime deployment is busy".into());
        }
        PROCESS_RIME.drop_live_engines();
        if PROCESS_RIME.clear_libjd() {
            *initialized = None;
        }
        // Deploying while an old session keeps librime's config and dictionary
        // caches alive would rebuild the artifacts but keep serving the stale
        // ones, so the engine is torn down first.
        let result = (|| {
            if initialized.is_some() {
                rime::reinitialize_rime(
                    dirs.user.to_string_lossy().into_owned(),
                    dirs.shared.clone(),
                )?;
            }
            deploy(
                dirs.user.to_string_lossy().into_owned(),
                dirs.shared.clone(),
            )?;
            rime::reinitialize_rime(
                dirs.user.to_string_lossy().into_owned(),
                dirs.shared.clone(),
            )
        })();
        PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
        *initialized = result.is_ok().then(|| dirs.clone());
        let result = result.and_then(|()| self.apply_pending_switch_request(&dirs.user));
        drop(barrier);
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "reload",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                deployed = result.is_ok(),
                ok = result.is_ok()
            );
        }
        result
    }

    fn data_dirs(&self) -> Result<RimeDataDirs, String> {
        let user = self
            .0
            .user_data_dir
            .clone()
            .or_else(default_user_data_dir)
            .ok_or("cannot determine keytao data directory")?;
        let shared = self
            .0
            .shared_data_dir
            .clone()
            .unwrap_or_else(default_shared_data_dir);
        Ok(RimeDataDirs { user, shared })
    }

    /// Create a session after a worker initialized this runtime. UI callers
    /// wait for an in-flight engine build, or receive an error after 20 seconds.
    pub fn create_session(&self) -> Result<ImeRuntimeSession, String> {
        self.create_session_inner(false)
    }

    pub fn try_create_spare_session(&self) -> Result<ImeRuntimeSession, String> {
        self.create_session_inner(true)
    }

    fn create_session_inner(&self, spare: bool) -> Result<ImeRuntimeSession, String> {
        let dirs = self.data_dirs()?;
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let result = (|| {
            let _build = if spare {
                PROCESS_RIME
                    .build
                    .try_acquire_background()
                    .ok_or("Rime engine build is busy")?
            } else {
                PROCESS_RIME
                    .build
                    .acquire()
                    .ok_or("Rime engine build timed out")?
            };
            let disabled = if spare {
                if !engine_choice::is_enabled(&dirs.user) || deployment_in_progress(&dirs.user) {
                    return Err("Rime is disabled or deployment is busy".into());
                }
                false
            } else {
                self.stop_if_disabled(&dirs)?
            };
            // Pin the read barrier before releasing the directory check, so
            // teardown cannot race creation or block peers behind this session.
            let initialized = try_lock_ignore_poison(&PROCESS_RIME.initialized)
                .ok_or("librime initialization or reload is busy")?;
            let has_backend = initialized.as_ref() == Some(&dirs);
            // Frontends keep a session while the engine is off or ime-jd is waiting for a scheme.
            if !has_backend
                && !disabled
                && (spare || initialized.is_some() || !self.libjd_requested(&dirs.user))
            {
                return Err("librime is running for other data directories".into());
            }
            let barrier = try_read_ignore_poison(&PROCESS_RIME.reload_barrier)
                .ok_or("librime initialization or reload is busy")?;
            drop(initialized);
            let generation = PROCESS_RIME.generation.load(Ordering::SeqCst);
            let libjd = has_backend && PROCESS_RIME.using_libjd();
            let rime = if has_backend && !libjd {
                Some(rime::try_rime_api_lock().ok_or("librime session is busy")?)
            } else {
                None
            };
            let mut english_mode = english_mode::EnglishModeController::default();
            let engine = if has_backend {
                let schema_root = PROCESS_RIME.schema_root(&dirs.user);
                let request = if self.0.ime_host && !libjd {
                    // Schema requests need the registered session's Lua reload barrier first.
                    let pending = schema_switch_request::pending_for_process(&schema_root)?;
                    if pending
                        .as_ref()
                        .is_some_and(|request| request.schema_id.is_some())
                    {
                        None
                    } else {
                        RimeBackend::prepare_switch_request(&dirs.user)?
                    }
                } else {
                    None
                };
                let engine = PROCESS_RIME.create_backend(&dirs.user)?;
                let mode = english_mode::read_english_mode(&dirs.user);
                let switch_key = english_mode::read_english_switch_key(&dirs.user);
                let switcher_hotkey = switcher_model::read_switcher_hotkey(&dirs.user);
                let schemas = engine.list_schemas();
                if self.0.ime_host {
                    engine.apply_reset_switch_request(&schema_root)?;
                }
                #[cfg(any(target_os = "android", target_os = "ios"))]
                {
                    // Mobile keyboards own Chinese/English state via their dedicated 中/英 key;
                    // ignore upstream desktop defaults like `ascii_mode: reset: 1`.
                    engine.apply_ascii_mode(false);
                }
                #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
                if self.0.ime_host {
                    let mut global = lock_ignore_poison(&PROCESS_RIME.global_input);
                    let global = global_input::GlobalInput::get(
                        &mut global,
                        engine.as_ref(),
                        &dirs.user,
                        &schema_root,
                    );
                    global.english_mode.configure_with_keys(
                        mode,
                        switch_key.clone(),
                        switcher_hotkey.clone(),
                        schemas.clone(),
                    );
                    global.apply(engine.as_ref(), &schema_root)?;
                }
                english_mode.configure_with_keys(mode, switch_key, switcher_hotkey, schemas);
                if request.is_some() {
                    PROCESS_RIME.apply_switch_request(
                        &dirs.user,
                        Some(engine.as_ref()),
                        request.as_ref(),
                    )?;
                }
                Some(engine)
            } else {
                None
            };
            let usable = engine
                .is_some()
                .then(|| deployment_state::engine_loaded(&dirs.user));
            let inner = Arc::new(Mutex::new(ImeRuntimeSessionInner {
                user_data_dir: dirs.user.clone(),
                ime_host: self.0.ime_host,
                #[cfg(windows)]
                libjd_server: self.0.libjd_server,
                engine,
                usable,
                generation,
                carried_ascii_mode: None,
                carried_english_mode: None,
                english_mode,
                #[cfg(any(target_os = "android", target_os = "ios"))]
                pending_schema_id: None,
                applied_input_version: 0,
                last_input_state: None,
            }));
            let mut pending = PendingRuntimeInput::default();
            pending.prediction.settings = PredictionSettings::read(&dirs.user);
            let session = ImeRuntimeSession {
                dirs,
                inner,
                policy: Arc::new(SessionInputPolicy::new(InputContextPolicy::default())),
                context_ascii_mode: Arc::new(AtomicU8::new(0)),
                pending: Arc::new(Mutex::new(pending)),
                prediction: self.0.prediction.clone(),
            };
            PROCESS_RIME.register(&session);
            drop(rime);
            drop(barrier);
            Ok(session)
        })();
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "create_session",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                ok = result.is_ok()
            );
        }
        result
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl Default for ImeRuntime {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl ImeRuntimeSession {
    pub fn state(&self) -> ImeState {
        self.with_package_menu(|menu| menu.state())
            .or_else(|| self.prediction_state())
            .or_else(|| {
                self.with_engine_access(false, false, |engine, policy, mode, _, _| {
                    let mut state = engine.state();
                    mode.apply_to_state(&mut state);
                    self.append_composing_prediction(engine, policy, &mut state);
                    state
                })
            })
            .unwrap_or_else(ImeState::empty)
    }

    fn prediction_state(&self) -> Option<ImeState> {
        lock_ignore_poison(&self.pending).prediction.overlay.clone()
    }

    fn append_composing_prediction(
        &self,
        engine: &dyn ImeBackend,
        policy: InputContextPolicy,
        state: &mut ImeState,
    ) {
        let mut pending = lock_ignore_poison(&self.pending);
        if let Some(overlay) = &pending.prediction.composing {
            if let Some(candidates) = overlay.candidates_for(state).filter(|_| {
                policy.allows_ai_prediction()
                    && engine.raw_input().as_deref() == Some(overlay.input.as_str())
            }) {
                overlay.append_to(state, candidates);
                return;
            }
            pending.prediction.composing = None;
        }
        if !policy.allows_ai_prediction() {
            return;
        }
        match &pending.prediction.loading {
            Some(prediction::LoadingState::Composing(input))
                if state.can_request_composing()
                    && engine.raw_input().as_deref() == Some(input.as_str()) =>
            {
                state.prediction_loading = true;
            }
            Some(prediction::LoadingState::PostCommit)
                if state.preedit.is_empty() && state.candidates.is_empty() =>
            {
                state.prediction_loading = true;
                state.is_last_page = true;
                state.page = 0;
            }
            _ => {}
        }
    }

    fn observe<T>(
        &self,
        action: impl FnOnce(&mut PredictionCommits) -> T,
        state: impl FnOnce(&T) -> Option<&ImeState>,
    ) -> T {
        self.observe_input(None, action, state)
    }

    fn observe_input<T>(
        &self,
        key_presses: Option<usize>,
        action: impl FnOnce(&mut PredictionCommits) -> T,
        state: impl FnOnce(&T) -> Option<&ImeState>,
    ) -> T {
        let (generation, overlapping, composing, navigated_native_candidates) = {
            let mut pending = lock_ignore_poison(&self.pending);
            let context = &mut pending.prediction;
            let now = Instant::now();
            for _ in 0..key_presses.unwrap_or(0).min(4) {
                context.record_input(now);
            }
            // Releases can arrive in a separate batch after native candidate navigation.
            let navigated_native_candidates =
                std::mem::take(&mut context.navigated_native_candidates) && key_presses == Some(0);
            self.prediction.cancel_queued(&self.pending);
            context.active_entries += 1;
            let composing = context.composing.take();
            (
                context.advance(),
                context.active_entries > 1,
                composing,
                navigated_native_candidates,
            )
        };
        let _entry = PredictionEntry(&self.pending);
        let mut commits = PredictionCommits {
            composing: composing.map(|overlay| (generation, overlay)),
            navigated_native_candidates,
            ..PredictionCommits::default()
        };
        let result = action(&mut commits);
        let Some(state) = state(&result) else {
            return result;
        };
        let mut pending = lock_ignore_poison(&self.pending);
        let context = &mut pending.prediction;
        if context.generation != generation {
            return result;
        }
        let policy = self.input_policy();
        let mut metrics = commits.metrics;
        let committed_non_empty = state
            .committed
            .as_deref()
            .is_some_and(|text| !text.trim().is_empty());
        if policy.allows_ai_prediction() && committed_non_empty && !commits.ai_commit_recorded
        {
            metrics.word_commits = metrics.word_commits.saturating_add(1);
            if commits.had_space_press {
                metrics.space_word_commits = metrics.space_word_commits.saturating_add(1);
            } else if commits.had_tab_press {
                metrics.tab_word_commits = metrics.tab_word_commits.saturating_add(1);
            }
        }
        if !policy.allows_ai_prediction() || !context.settings.enabled {
            drop(pending);
            if !metrics.is_empty() {
                self.prediction.record_metrics(metrics);
            }
            return result;
        }
        let skip_composing_request = commits.skip_composing_request;
        if skip_composing_request {
            context.composing = commits.composing.take().map(|(_, overlay)| overlay);
        }
        if commits.edited_at.is_some() {
            context.clear();
        }
        let idle = state.preedit.is_empty() && state.candidates.is_empty();
        if !idle && !state.prediction {
            context.armed = None;
        }
        let space = commits.space;
        let navigated = commits.navigated_native_candidates;
        let has_provider = self.prediction.has_provider();
        let recorded = has_provider
            && state
                .committed
                .as_deref()
                .is_some_and(|text| commits.record(context, text));
        if recorded && key_presses.unwrap_or(0) == 0 {
            context.record_input(Instant::now());
        }
        // An earlier entry may reach the engine after this entry's snapshot.
        if overlapping {
            context.armed = None;
        } else if !skip_composing_request
            && context.settings.composing
            && has_provider
            && state.can_request_composing()
        {
            let generation = context.generation;
            context.navigated_native_candidates = navigated;
            drop(pending);
            self.request_composing_prediction(generation, navigated);
            if !metrics.is_empty() {
                self.prediction.record_metrics(metrics);
            }
            return result;
        } else if idle && space {
            self.prediction.request(&self.pending, context, state, 0);
        } else if idle && recorded {
            match context.settings.trigger {
                PredictionTrigger::Auto => {
                    self.prediction.request(
                        &self.pending,
                        context,
                        state,
                        context.delay_ms(prediction::RequestKind::PostCommit),
                    );
                }
                PredictionTrigger::Space => {
                    let mut state = state.clone();
                    state.committed = None;
                    state.delete_before = 0;
                    state.replace_original = None;
                    state.switch_hint = None;
                    context.armed = Some(state);
                }
            }
        }
        drop(pending);
        if !metrics.is_empty() {
            self.prediction.record_metrics(metrics);
        }
        result
    }

    fn request_composing_prediction(&self, generation: u64, navigated: bool) {
        let request = self
            .with_engine_access_mode(false, false, false, |engine, policy, _, _, _| {
                if !policy.allows_ai_prediction() {
                    return None;
                }
                let state = engine.state();
                if !state.can_request_composing() {
                    return None;
                }
                if PROCESS_RIME.using_libjd()
                    && !(state.candidates.is_empty()
                        && prediction::is_inline_english_composing(&state.preedit))
                {
                    return None;
                }
                let input = engine.raw_input()?;
                if !navigated && input.chars().count() < 2 {
                    return None;
                }
                let snapshot = state.composing_snapshot(input)?;
                Some((state, snapshot))
            })
            .flatten();
        if let Some((state, snapshot)) = request {
            let pending = lock_ignore_poison(&self.pending);
            let context = &pending.prediction;
            if context.generation == generation {
                let kind = if navigated {
                    prediction::RequestKind::CandidateNavigation
                } else {
                    prediction::RequestKind::Composing
                };
                self.prediction
                    .request_composing(&self.pending, context, state, snapshot, kind);
            }
        }
    }

    fn dismiss_prediction(&self) -> Option<ImeState> {
        let mut pending = lock_ignore_poison(&self.pending);
        pending.prediction.armed = None;
        pending
            .prediction
            .overlay
            .take()
            .map(Self::without_prediction)
    }

    fn without_prediction(mut state: ImeState) -> ImeState {
        state.prediction = false;
        state.prediction_loading = false;
        state.cloud_focused = false;
        state.candidates.clear();
        state.highlighted_candidate_index = 0;
        state.page_size = 0;
        state.select_keys = None;
        state
    }

    fn is_prediction_edit_key(sym: u32) -> bool {
        use key_policy::*;
        matches!(sym, XK_BACK_SPACE | XK_DELETE | XK_HOME..=XK_END)
    }

    /// Apply empty-composition bypass and invalidate predictions when the host
    /// owns the key. Use this at the point of forwarding the key to the host.
    pub fn should_bypass_key(&self, sym: u32, mods: u32) -> bool {
        if !key_policy::should_bypass_empty_composition(sym, mods, &self.state()) {
            return false;
        }
        let callback = {
            let mut pending = lock_ignore_poison(&self.pending);
            let context = &mut pending.prediction;
            if context.overlay.is_some()
                || (sym == key_policy::XK_SPACE && mods == 0 && context.armed.is_some())
            {
                return false;
            }
            let pressed = mods & RIME_RELEASE_MASK == 0;
            let had_loading = context.loading.is_some();
            if pressed {
                self.prediction.cancel_queued(&self.pending);
                context.record_input(Instant::now());
                context.navigated_native_candidates = false;
            }
            if pressed && Self::is_prediction_edit_key(sym) {
                context.clear();
            } else {
                if pressed {
                    context.armed = None;
                }
                context.advance();
            }
            (had_loading && context.loading.is_none())
                .then(|| pending.state_callback.clone())
                .flatten()
        };
        if let Some(callback) = callback {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback()));
        }
        true
    }

    fn with_package_menu<T>(&self, action: impl FnOnce(&mut switcher_model::Menu) -> T) -> Option<T> {
        let mut pending = lock_ignore_poison(&self.pending);
        if pending.package_menu.is_some()
            && self.input_policy().composing
            && engine_choice::is_enabled(&self.dirs.user)
        {
            pending.package_menu.as_mut().map(action)
        } else {
            pending.package_menu = None;
            None
        }
    }

    fn close_package_menu(&self) {
        lock_ignore_poison(&self.pending).package_menu = None;
    }

    fn decide_package_menu(
        &self,
        decide: impl FnOnce(&mut switcher_model::Menu) -> switcher_model::Decision,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> Option<KeyProcessResult> {
        let decision = {
            let mut pending = lock_ignore_poison(&self.pending);
            pending.package_menu.as_ref()?;
            if !self.input_policy().composing || !engine_choice::is_enabled(&self.dirs.user) {
                pending.package_menu = None;
                return None;
            }
            let decision = decide(pending.package_menu.as_mut()?);
            if decision != switcher_model::Decision::Stay {
                pending.package_menu = None;
            }
            decision
        };
        self.apply_package_decision(decision, raw_commit)
    }

    pub fn should_forward_consumed_shortcut(&self, key: u32, mask: u32) -> bool {
        let is_active_switcher = try_lock_ignore_poison(&self.inner).is_some_and(|inner| {
            inner.engine.as_ref().is_some_and(|engine| {
                inner
                    .english_mode
                    .switcher_hotkey
                    .effective_hotkeys(engine.switcher_hotkeys())
                    .iter()
                    .any(|hotkey| hotkey.matches_switcher(key, mask))
            })
        });
        key_policy::should_forward_consumed_shortcut(key, mask)
            && !(is_active_switcher
                && engine_choice::is_enabled(&self.dirs.user)
                && !RuntimeDirs::needs_migration(&self.dirs.user))
    }

    fn has_package_hotkey(&self, keys: &[(u32, u32)]) -> bool {
        let stale = try_lock_ignore_poison(&self.inner).is_some_and(|inner| {
            inner.ime_host
                && (inner.engine.is_none()
                    || inner.generation != PROCESS_RIME.generation.load(Ordering::SeqCst))
        });
        if stale && engine_choice::is_enabled(&self.dirs.user) {
            let _ = self.with_engine(|_| ());
        }
        try_lock_ignore_poison(&self.inner).is_some_and(|inner| {
            inner.ime_host
                && keys.iter().any(|&(key, mask)| {
                    (key == switcher_model::OPEN_PACKAGE_MENU && rime_modifier_mask(mask) == 0)
                        || inner.engine.as_ref().is_some_and(|engine| {
                            inner
                                .english_mode
                                .switcher_hotkey
                                .effective_hotkeys(engine.switcher_hotkeys())
                                .iter()
                                .any(|hotkey| hotkey.matches_switcher(key, mask))
                        })
                })
        }) && engine_choice::is_enabled(&self.dirs.user)
    }

    /// Called on the prewarm or prediction worker, without engine locks. Frontends can post
    /// their existing reload notification to refresh candidates on the UI thread.
    pub fn set_state_callback(&self, callback: Option<Arc<dyn Fn() + Send + Sync>>) {
        lock_ignore_poison(&self.pending).state_callback = callback;
    }

    /// Inspect candidates without waiting for or rebuilding a busy engine.
    pub fn peek_state(&self) -> ImeState {
        if let Some(state) = self.with_package_menu(|menu| menu.state()) {
            return state;
        }
        if let Some(state) = self.prediction_state() {
            return state;
        }
        let state =
            self.with_engine_access_mode(false, false, false, |engine, policy, mode, _, _| {
                let mut state = engine.state();
                mode.apply_to_state(&mut state);
                self.append_composing_prediction(engine, policy, &mut state);
                state
            });
        if state.is_none() && self.runtime_can_resume() {
            self.schedule_prewarm();
        }
        state.unwrap_or_else(ImeState::empty)
    }

    pub fn process_key_result(&self, keycode: u32, mask: u32) -> Option<KeyProcessResult> {
        self.process_keys_result(&[(keycode, mask)])
    }

    /// Process one client batch under a single runtime/session access.
    pub fn process_keys_result(&self, keys: &[(u32, u32)]) -> Option<KeyProcessResult> {
        let key_presses = keys
            .iter()
            .filter(|(_, mask)| mask & RIME_RELEASE_MASK == 0)
            .count();
        self.observe_input(
            (!keys.is_empty()).then_some(key_presses),
            |commits| {
                if keys.is_empty() {
                    None
                } else if !self.input_policy().composing {
                    Some(KeyProcessResult {
                        state: ImeState::empty(),
                        accepted: false,
                    })
                } else {
                    self.process_prediction_keys(keys, commits)
                }
            },
            |result| result.as_ref().map(|result| &result.state),
        )
    }

    fn process_prediction_keys(
        &self,
        keys: &[(u32, u32)],
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        for &(key, mask) in keys {
            if mask & RIME_RELEASE_MASK == 0 && (mask & !RIME_RELEASE_MASK) == 0 {
                if key == key_policy::XK_SPACE {
                    commits.had_space_press = true;
                } else if key == key_policy::XK_TAB {
                    commits.had_tab_press = true;
                }
            }
        }
        let composing_visible = commits.composing.is_some();
        let intercept = {
            let mut pending = lock_ignore_poison(&self.pending);
            let context = &mut pending.prediction;
            // Only the first press can use the previous commit's Space trigger.
            let first_press = context.armed.as_ref().and_then(|_| {
                keys.iter()
                    .copied()
                    .find(|(_, mask)| mask & RIME_RELEASE_MASK == 0)
            });
            let armed_space = first_press == Some((key_policy::XK_SPACE, 0));
            if first_press.is_some() && !armed_space {
                context.armed = None;
            }
            context.overlay.is_some() || armed_space
        };
        if !intercept && !composing_visible {
            return self.process_keys_now(keys, commits);
        }
        if let [(key, mask)] = keys {
            return self
                .process_composing_cloud_key(*key, *mask, commits)
                .or_else(|| self.process_prediction_key(*key, *mask, commits))
                .or_else(|| self.process_keys_now(keys, commits));
        }
        key_batch::process_keys(keys, |key, mask| {
            if mask & RIME_RELEASE_MASK == 0 {
                commits.space = false;
            }
            if let Some(result) = self
                .process_composing_cloud_key(key, mask, commits)
                .or_else(|| self.process_prediction_key(key, mask, commits))
            {
                commits.step(&result.state, None);
                return result;
            }
            let result = self
                .process_keys_now(&[(key, mask)], commits)
                .unwrap_or_else(|| KeyProcessResult {
                    state: self.peek_state(),
                    accepted: false,
                });
            if commits.edited_at.is_some()
                || !result.state.preedit.is_empty()
                || !result.state.candidates.is_empty()
            {
                lock_ignore_poison(&self.pending).prediction.armed = None;
            }
            result
        })
    }

    fn process_composing_cloud_key(
        &self,
        key: u32,
        mask: u32,
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        use key_policy::*;
        let release = mask == RIME_RELEASE_MASK;
        if !release {
            commits.skip_composing_request = false;
            commits.navigated_native_candidates = false;
        }
        let (generation, mut overlay) = commits.composing.take()?;
        let start = overlay.state.cloud_start?;
        let focused = overlay.state.cloud_focused;
        let highlighted = overlay.state.highlighted_candidate_index;
        let count = overlay.state.candidates.len();
        let digit_key = (0x31..=0x39).contains(&key);
        let digit = (mask == 0 && digit_key).then(|| (key - 0x31) as usize);
        let has_first_correction = overlay
            .state
            .candidates
            .get(start)
            .and_then(|candidate| candidate.replace.as_deref())
            .is_some();
        let cloud_index = digit
            .map(|index| if focused { start + index } else { index })
            .filter(|index| (start..count).contains(index))
            .or_else(|| {
                (mask == 0 && (start == 0 || has_first_correction) && key == XK_TAB)
                    .then_some(if focused { highlighted } else { start })
            })
            .or_else(|| {
                (mask == 0 && focused && (key == XK_SPACE || is_enter_key(key)))
                    .then_some(highlighted)
            });
        if let Some(index) = cloud_index {
            let source = if mask == 0 && key == XK_TAB {
                AiAcceptSource::Tab
            } else if mask == 0 && key == XK_SPACE {
                AiAcceptSource::Space
            } else {
                AiAcceptSource::Other
            };
            commits.composing = Some((generation, overlay));
            return self
                .select_composing_prediction(index, source, commits)
                .map(|state| KeyProcessResult {
                    state,
                    accepted: true,
                });
        }

        let keep_focus = focused && digit_key && (mask == 0 || release);
        let navigation = matches!(key, XK_TAB | XK_LEFT | XK_RIGHT | XK_UP | XK_DOWN);
        let dismiss = focused && key == XK_ESCAPE;
        let native_digit = digit.filter(|index| !focused && *index < start);
        if !(keep_focus
            || navigation && (mask == 0 || release)
            || mask == 0 && (dismiss || native_digit.is_some()))
        {
            return None;
        }
        let state = self
            .with_engine_and_mode(|engine, policy, mode, _, _| {
                let mut state = engine.state();
                let pending = lock_ignore_poison(&self.pending);
                if pending.prediction.generation != generation
                    || !policy.allows_ai_prediction()
                    || engine.raw_input().as_deref() != Some(overlay.input.as_str())
                    || overlay.candidates_for(&state).is_none()
                {
                    return None;
                }

                if !release {
                    match key {
                        XK_TAB => {
                            overlay.state.cloud_focused = !focused;
                            overlay.state.highlighted_candidate_index = start;
                        }
                        XK_LEFT | XK_RIGHT | XK_UP | XK_DOWN if start == 0 => {
                            overlay.state.cloud_focused = true;
                            overlay.state.highlighted_candidate_index = if !focused {
                                0
                            } else if matches!(key, XK_RIGHT | XK_DOWN) {
                                (highlighted + 1) % count
                            } else {
                                (highlighted + count - 1) % count
                            };
                        }
                        XK_UP if !focused => {
                            overlay.state.cloud_focused = true;
                            overlay.state.highlighted_candidate_index = start;
                        }
                        XK_DOWN if focused => {
                            overlay.state.cloud_focused = false;
                        }
                        XK_LEFT | XK_RIGHT | XK_UP if focused => {
                            let len = count - start;
                            let step = if key == XK_RIGHT { 1 } else { len - 1 };
                            overlay.state.highlighted_candidate_index =
                                start + (highlighted - start + step) % len;
                        }
                        XK_LEFT | XK_RIGHT | XK_DOWN => {
                            let step = if key == XK_LEFT { start - 1 } else { 1 };
                            let index = (state.highlighted_candidate_index + step) % start;
                            drop(pending);
                            let previous = state.highlighted_candidate_index;
                            state = engine.highlight_candidate_on_page(index);
                            commits.navigated_native_candidates =
                                state.highlighted_candidate_index != previous;
                            mode.apply_to_state(&mut state);
                            return Some(state);
                        }
                        XK_ESCAPE if focused => {
                            commits.skip_composing_request = true;
                            mode.apply_to_state(&mut state);
                            return Some(state);
                        }
                        _ if keep_focus => {}
                        _ => {
                            drop(pending);
                            state = engine.select_candidate_on_page(native_digit?);
                            mode.apply_to_state(&mut state);
                            return Some(state);
                        }
                    }
                }
                mode.apply_to_state(&mut state);
                overlay.append_to(&mut state, &overlay.state.candidates[start..]);
                commits.skip_composing_request = true;
                commits.composing = Some((generation, overlay));
                Some(state)
            })
            .flatten()?;
        Some(KeyProcessResult {
            state,
            accepted: !release,
        })
    }

    fn process_prediction_key(
        &self,
        key: u32,
        mask: u32,
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        use key_policy::*;
        let mut pending = lock_ignore_poison(&self.pending);
        let context = &mut pending.prediction;
        let mut state = if let Some(state) = context.overlay.take() {
            state
        } else if key == XK_SPACE && mask == 0 && self.prediction.has_provider() {
            let state = context.armed.take()?;
            commits.space = true;
            return Some(KeyProcessResult {
                state,
                accepted: true,
            });
        } else {
            return None;
        };
        if cfg!(target_os = "android")
            && key != XK_ESCAPE
            && !(matches!(key, XK_TAB | 0x31) && state.candidates[0].replace.is_some())
        {
            return None;
        }
        let arrow = match (key, CandidateArrowAction::from_keycode(key)) {
            (XK_UP | XK_LEFT, _)
            | (
                _,
                Some(CandidateArrowAction::PreviousCandidate | CandidateArrowAction::PreviousPage),
            ) => Some(false),
            (XK_DOWN | XK_RIGHT, _)
            | (_, Some(CandidateArrowAction::NextCandidate | CandidateArrowAction::NextPage)) => {
                Some(true)
            }
            _ => None,
        };
        if let Some(forward) = arrow.filter(|_| mask & !RIME_RELEASE_MASK == 0) {
            if mask == 0 {
                let count = state.candidates.len();
                let index = state.highlighted_candidate_index;
                state.highlighted_candidate_index =
                    (index + if forward { 1 } else { count - 1 }) % count;
            }
            context.overlay = Some(state.clone());
        } else if mask == 0 {
            let (index, source) = match key {
                XK_TAB => (state.highlighted_candidate_index, AiAcceptSource::Tab),
                0x31..=0x39 => ((key - 0x31) as usize, AiAcceptSource::Other),
                XK_ESCAPE => {
                    return Some(KeyProcessResult {
                        state: Self::without_prediction(state),
                        accepted: true,
                    });
                }
                _ => return None,
            };
            let is_correction = state
                .candidates
                .get(index)
                .and_then(|c| c.replace.as_deref())
                .is_some();
            state = Self::commit_prediction(context, state, index)?;
            if state.committed.is_some() {
                commits.record_ai_accept(source, is_correction);
            }
        } else {
            return None;
        }
        Some(KeyProcessResult {
            state,
            accepted: true,
        })
    }

    fn runtime_can_resume(&self) -> bool {
        try_lock_ignore_poison(&PROCESS_RIME.initialized)
            .map(|initialized| initialized.as_ref() == Some(&self.dirs))
            .unwrap_or(true)
            || PROCESS_RIME.prewarm_scheduled.load(Ordering::Acquire)
    }

    fn schedule_prewarm(&self) {
        if self.lua_reload_deferred() {
            return;
        }
        if PROCESS_RIME.prewarm_scheduled.swap(true, Ordering::AcqRel) {
            return;
        }
        let focused = self.clone();
        std::thread::spawn(move || {
            #[cfg(target_os = "macos")]
            {
                extern "C" {
                    fn pthread_set_qos_class_self_np(class: u32, priority: i32) -> i32;
                }
                const QOS_CLASS_UTILITY: u32 = 0x11;
                unsafe { pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0) };
            }
            let runtime =
                ImeRuntime::with_dirs(focused.dirs.user.clone(), focused.dirs.shared.clone());
            if let Err(error) = runtime.prewarm(Some(&focused)) {
                crate::rt_log!(Level::Info, "error", "prewarm", msg = error);
            }
        });
    }

    fn process_keys_now(
        &self,
        keys: &[(u32, u32)],
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        if self.with_package_menu(|_| ()).is_none() && !self.has_package_hotkey(keys) {
            return self.process_native_keys(keys, commits);
        }
        if RuntimeDirs::needs_migration(&self.dirs.user) {
            self.close_package_menu();
            if keys.iter().all(|&(key, _)| key != switcher_model::OPEN_PACKAGE_MENU) {
                return self.process_native_keys(keys, commits);
            }
        }
        key_batch::process_keys(keys, |key, mask| {
            let mut raw = None;
            if let Some(result) = self.process_package_key(key, mask, &mut raw) {
                commits.step(&result.state, raw);
                return result;
            }
            self.process_native_keys(&[(key, mask)], commits)
                .unwrap_or_else(|| KeyProcessResult { state: self.peek_state(), accepted: false })
        })
    }

    fn process_package_key(
        &self,
        key: u32,
        mask: u32,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> Option<KeyProcessResult> {
        if let Some(result) = self.decide_package_menu(|menu| menu.key(key, mask), raw_commit) {
            return Some(result);
        }
        if self.has_package_hotkey(&[(key, mask)]) {
            let libjd_active = PROCESS_RIME.using_libjd();
            let opened = self.with_engine_and_mode(|engine, policy, mode, _, _| {
                let mut state = engine.state();
                if !policy.composing || state.schema_id == ".default" {
                    return None;
                }
                mode.apply_to_state(&mut state);
                let active_schemas = engine.list_schemas();
                let active_switches = engine.active_switches();
                let menu = switcher_model::Menu::load(
                    &self.dirs.user,
                    Path::new(&self.dirs.shared),
                    state,
                    active_schemas,
                    active_switches,
                    libjd_active,
                )?;
                let state = menu.state();
                lock_ignore_poison(&self.pending).package_menu = Some(menu);
                Some(KeyProcessResult {
                    state,
                    accepted: true,
                })
            });
            if let Some(result) = opened.flatten() {
                return Some(result);
            }
        }
        (key == switcher_model::OPEN_PACKAGE_MENU)
            .then(|| KeyProcessResult { state: self.peek_state(), accepted: false })
    }

    fn apply_package_decision(
        &self,
        decision: switcher_model::Decision,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> Option<KeyProcessResult> {
        use switcher_model::Decision;
        match decision {
            Decision::Pass => return None,
            Decision::SelectActiveSchema(schema_id) => {
                let committed = self
                    .with_engine_and_policy(|engine, policy| {
                        if !policy.composing || !engine.is_composing() {
                            return None;
                        }
                        let raw = engine.raw_input().filter(|raw| !raw.is_empty());
                        let committed = engine.commit_composition().committed;
                        if committed.is_none() {
                            *raw_commit = raw.as_ref().map(|raw| 0..raw.len());
                        }
                        committed.or(raw)
                    })
                    .flatten();
                let mut state = match self.select_schema_now(&schema_id) {
                    Ok(state) => state,
                    Err(error) => {
                        crate::rt_log!(Level::Info, "error", "schema_switch", msg = error);
                        self.state()
                    }
                };
                if let Some(mut text) = committed {
                    if let Some(next) = state.committed.take() {
                        text.push_str(&next);
                    }
                    state.committed = Some(text);
                }
                return Some(KeyProcessResult {
                    state,
                    accepted: true,
                });
            }
            Decision::SwitchPackage {
                package_key,
                schema_id,
            } => {
                let mut result =
                    self.switch_package_selection(&package_key, schema_id.as_deref(), raw_commit);
                // Once the desktop menu handles a key, even a rejected switch consumes it.
                result.accepted = true;
                return Some(result);
            }
            Decision::ToggleSwitch {
                name,
                options,
                next_value,
            } => {
                let state = if options.is_empty() {
                    let enabled = next_value != 0;
                    let state = if name == "ascii_mode" {
                        self.with_mode_change(|engine| engine.set_ascii_mode(enabled))
                    } else {
                        self.with_mode_change(|engine| engine.set_option(&name, enabled))
                    };
                    self.with_engine(|engine| {
                        engine.persist_switch_options(&[(name.clone(), enabled)]);
                    });
                    state
                } else {
                    let pairs: Vec<_> = options
                        .iter()
                        .enumerate()
                        .map(|(index, opt)| (opt.clone(), index == next_value))
                        .collect();
                    let mut last = None;
                    for (opt, enabled) in &pairs {
                        last = self.with_mode_change(|engine| engine.set_option(opt, *enabled));
                    }
                    self.with_engine(|engine| {
                        engine.persist_switch_options(&pairs);
                    });
                    last
                };
                return Some(KeyProcessResult {
                    state: state.unwrap_or_else(|| self.state()),
                    accepted: true,
                });
            }
            Decision::Close | Decision::Stay => {}
        }
        Some(KeyProcessResult { state: self.state(), accepted: true })
    }

    fn switch_package_selection(
        &self,
        package_key: &str,
        schema_id: Option<&str>,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> KeyProcessResult {
        let runtime = ImeRuntime::with_dirs(&self.dirs.user, &self.dirs.shared).with_ime_host();
        #[cfg(windows)]
        let runtime = if lock_ignore_poison(&self.inner).libjd_server {
            runtime.with_libjd_server()
        } else {
            runtime
        };
        let mut committed = None;
        let switched = runtime.switch_package_from_ime(package_key, schema_id, || {
            committed = self
                .with_engine_and_policy(|engine, policy| {
                    if !policy.composing {
                        return None;
                    }
                    let raw = engine.raw_input().filter(|raw| !raw.is_empty());
                    let committed = engine.commit_composition().committed;
                    if committed.is_none() {
                        *raw_commit = raw.as_ref().map(|raw| 0..raw.len());
                    }
                    committed.or(raw)
                })
                .flatten();
        });
        let accepted = switched.is_ok();
        let mut state = match switched {
            Ok(()) => match schema_id {
                Some(id)
                    if !PROCESS_RIME.using_libjd()
                        && self.current_schema().as_ref().map(|s| s.id.as_str()) != Some(id) =>
                {
                    self.select_schema_now(id).unwrap_or_else(|_| self.state())
                }
                _ => self.state(),
            },
            Err(error) => {
                crate::rt_log!(Level::Info, "error", "package_switch", msg = error);
                self.state()
            }
        };
        if let Some(mut text) = committed {
            if let Some(native) = state.committed.take() {
                text.push_str(&native);
            }
            state.committed = Some(text);
        }
        KeyProcessResult { state, accepted }
    }

    fn process_native_keys(
        &self,
        keys: &[(u32, u32)],
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        // Reading the policy and handling the key happen in one critical
        // section: a context that turns sensitive between the two would
        // otherwise still hand this key to librime.
        let caps = keys
            .iter()
            .any(|&(keycode, mask)| keycode == 0xffe5 && mask & RIME_RELEASE_MASK == 0);
        if caps {
            // Physical Caps Lock supersedes a host's context-only language override.
            self.context_ascii_mode.store(0, Ordering::Release);
        }
        self.with_engine_access_mode(!caps, caps, true, |engine, _, mode, ime_host, input| {
            key_batch::process_keys(keys, |keycode, mask| {
                use key_policy::{CandidateArrowAction, XK_DOWN, XK_LEFT, XK_RIGHT};
                let navigation = mask & !RIME_MOD_LOCK == 0
                    && (matches!(keycode, XK_LEFT | XK_RIGHT | XK_DOWN)
                        || matches!(
                            CandidateArrowAction::from_keycode(keycode),
                            Some(
                                CandidateArrowAction::PreviousCandidate
                                    | CandidateArrowAction::NextCandidate
                            )
                        ));
                let previous = navigation.then(|| engine.state());
                let mut raw = None;
                let result =
                    self.process_native_key(engine, mode, ime_host, input, keycode, mask, &mut raw);
                if mask & RIME_RELEASE_MASK == 0 {
                    commits.navigated_native_candidates = previous.is_some_and(|state| {
                        state.page == result.state.page
                            && state.highlighted_candidate_index
                                != result.state.highlighted_candidate_index
                    });
                }
                commits.step(&result.state, raw);
                if !result.accepted
                    && result.state.preedit.is_empty()
                    && result.state.candidates.is_empty()
                    && mask & RIME_RELEASE_MASK == 0
                    && Self::is_prediction_edit_key(keycode)
                {
                    commits.edited_at = Some(commits.bytes);
                }
                result
            })
        })
        .flatten()
    }

    fn process_native_key(
        &self,
        engine: &dyn ImeBackend,
        mode: &mut english_mode::EnglishModeController,
        ime_host: bool,
        input: Option<&global_input::InputState>,
        keycode: u32,
        mask: u32,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> KeyProcessResult {
        // TSF may pass an unshifted accept name from a declared binding.
        let (keycode, mask) =
            if cfg!(windows) && mask != 0 && engine.has_declared_shortcut(keycode, mask) {
                (keycode, mask)
            } else {
                key_policy::normalize_key_for_modifiers(keycode, mask)
            };
        let mask = rime_modifier_mask(mask) | (mask & RIME_MOD_LOCK);
        let (policy, clear_composition) = self.policy.take_for_engine();
        if clear_composition {
            engine.discard_composition();
        }
        if policy.composing {
            if cfg!(not(any(target_os = "android", target_os = "ios")))
                && !mode.switch_key.is_schema()
            {
                if let Some(mut intercepted) = self.intercept_custom_english_switch_key(
                    engine, mode, keycode, mask, ime_host, input,
                ) {
                    mode.apply_to_state(&mut intercepted.state);
                    return intercepted;
                }
            }
            if cfg!(not(any(target_os = "android", target_os = "ios")))
                && !mode.switcher_hotkey.is_schema()
                && engine
                    .switcher_hotkeys()
                    .iter()
                    .any(|hotkey| hotkey.matches_switcher(keycode, mask))
            {
                // Suppress librime's built-in `.default` switcher menu when the
                // user disabled or overrode the switcher hotkey in KeyTao settings
                // without redeploying `default.custom.yaml`.
                let mut state = engine.state();
                mode.apply_to_state(&mut state);
                return KeyProcessResult {
                    state,
                    accepted: false,
                };
            }
            let desktop_dictionary = cfg!(not(any(target_os = "android", target_os = "ios")))
                && mode.mode == english_mode::EnglishMode::Schema
                && keycode != 0xffe5;
            if desktop_dictionary
                && matches!(keycode, 0xffe1 | 0xffe2)
                && rime_modifier_mask(mask) & !(RIME_MOD_SHIFT | RIME_RELEASE_MASK) == 0
                && mode.is_english(engine)
                && mode
                    .chinese_schema()
                    .is_some_and(|schema| engine.shift_switch_disabled(schema, keycode))
            {
                return KeyProcessResult {
                    state: engine.state(),
                    accepted: false,
                };
            }
            if keycode == key_policy::XK_KP_DECIMAL && mask & !(RIME_MOD_LOCK | RIME_MOD_SHIFT) == 0
            {
                let current = engine.state();
                if current.preedit.is_empty() && current.candidates.is_empty() {
                    return KeyProcessResult {
                        state: current,
                        accepted: false,
                    };
                }
                let raw = engine.raw_input().filter(|raw| !raw.is_empty());
                let mut committed_state = engine.commit_composition();
                if committed_state.committed.is_none() {
                    *raw_commit = raw.as_ref().map(|raw| 0..raw.len());
                }
                let mut text = committed_state.committed.take().or(raw).unwrap_or_default();
                text.push('.');
                committed_state.committed = Some(text);
                mode.apply_to_state(&mut committed_state);
                return KeyProcessResult {
                    state: committed_state,
                    accepted: true,
                };
            }
            let before = engine.is_ascii_mode();
            let mut result = if mask & !RIME_MOD_LOCK == 0 {
                key_policy::CandidateArrowAction::from_keycode(keycode)
                    .map(|action| {
                        use key_policy::CandidateArrowAction::*;
                        let state = engine.state();
                        let Some(index) = key_policy::highlighted_candidate_index(&state) else {
                            return KeyProcessResult {
                                state,
                                accepted: false,
                            };
                        };
                        let state = match action {
                            PreviousCandidate if index > 0 => {
                                engine.highlight_candidate_on_page(index - 1)
                            }
                            NextCandidate if index + 1 < state.candidates.len() => {
                                engine.highlight_candidate_on_page(index + 1)
                            }
                            PreviousCandidate | NextCandidate
                                if (action == PreviousCandidate && state.page > 0)
                                    || (action == NextCandidate && !state.is_last_page) =>
                            {
                                let backward = action == PreviousCandidate;
                                let page = engine.change_page(backward);
                                let target = if backward {
                                    page.candidates.len().saturating_sub(1)
                                } else {
                                    0
                                };
                                // Native paging may preserve the page-local offset.
                                if page.page != state.page
                                    && page.committed.is_none()
                                    && !page.candidates.is_empty()
                                    && page.highlighted_candidate_index != target
                                {
                                    engine.highlight_candidate_on_page(target)
                                } else {
                                    page
                                }
                            }
                            PreviousPage if state.page > 0 => engine.change_page(true),
                            NextPage if !state.is_last_page => engine.change_page(false),
                            _ => state,
                        };
                        KeyProcessResult {
                            state,
                            accepted: true,
                        }
                    })
                    .unwrap_or_else(|| {
                        let (result, raw) = engine.process_key_result_with_raw(keycode, mask);
                        *raw_commit = raw;
                        result
                    })
            } else {
                let (result, raw) = engine.process_key_result_with_raw(keycode, mask);
                *raw_commit = raw;
                result
            };
            if before != result.state.ascii_mode {
                self.context_ascii_mode.store(0, Ordering::Release);
            }
            // Mobile keyboards already select schemas themselves. Desktop
            // ascii_composer toggles become dictionary-mode switches only
            // when the user explicitly selected the schema preference.
            if desktop_dictionary {
                if let Err(error) = mode.reconcile_ascii_toggle(engine, before, &mut result) {
                    crate::rt_log!(Level::Info, "error", "english_mode_switch", msg = error);
                }
            }
            if let Err(error) =
                self.apply_reset_switch_request(engine, ime_host, input, &mut result.state)
            {
                crate::rt_log!(Level::Info, "error", "schema_switch_reset", msg = error);
            }
            mode.apply_to_state(&mut result.state);
            result
        } else {
            // A sensitive context never reaches librime: no composition, no
            // candidates and nothing for the user dictionary to learn.
            let mut state = engine.state();
            mode.apply_to_state(&mut state);
            KeyProcessResult {
                state,
                accepted: false,
            }
        }
    }

    fn trigger_custom_english_toggle(
        &self,
        engine: &dyn ImeBackend,
        mode: &mut english_mode::EnglishModeController,
        target_english: bool,
        accepted: bool,
        show_hint: bool,
        ime_host: bool,
        input: Option<&global_input::InputState>,
    ) -> KeyProcessResult {
        self.context_ascii_mode.store(0, Ordering::Release);
        let committed = if engine.is_composing() {
            engine.commit_composition().committed
        } else {
            None
        };
        let mut state = match mode.switch(engine, target_english) {
            Ok(state) => state,
            Err(error) => {
                crate::rt_log!(Level::Info, "error", "english_mode_switch", msg = error);
                engine.set_ascii_mode(target_english)
            }
        };
        if let Some(prefix) = committed {
            state.committed = Some(format!("{prefix}{}", state.committed.unwrap_or_default()));
        }
        if let Err(error) = self.apply_reset_switch_request(engine, ime_host, input, &mut state) {
            crate::rt_log!(Level::Info, "error", "schema_switch_reset", msg = error);
        }
        if show_hint {
            state.switch_hint = Some(if state.is_english_mode() {
                "英".into()
            } else {
                "中".into()
            });
        }
        KeyProcessResult { state, accepted }
    }

    fn intercept_custom_english_switch_key(
        &self,
        engine: &dyn ImeBackend,
        mode: &mut english_mode::EnglishModeController,
        keycode: u32,
        mask: u32,
        ime_host: bool,
        input: Option<&global_input::InputState>,
    ) -> Option<KeyProcessResult> {
        let own_modifier = match keycode {
            0xffe1 | 0xffe2 => Some(RIME_MOD_SHIFT),
            0xffe3 | 0xffe4 => Some(RIME_MOD_CONTROL),
            0xffe9 | 0xffea => Some(RIME_MOD_ALT),
            _ => None,
        };
        if let Some(own_modifier) = own_modifier {
            let other = rime_modifier_mask(mask) & !(own_modifier | RIME_RELEASE_MASK);
            let mut pending = lock_ignore_poison(&self.pending);
            if mask & RIME_RELEASE_MASK == 0 {
                pending.armed_modifier_tap = (other == 0).then_some((keycode, Instant::now()));
                return Some(KeyProcessResult {
                    state: engine.state(),
                    accepted: false,
                });
            }
            let armed = pending.armed_modifier_tap.take();
            drop(pending);
            if other == 0
                && armed.is_some_and(|(key, started)| {
                    key == keycode && started.elapsed() < Duration::from_millis(500)
                })
                && mode.switch_key.matches_modifier_tap(keycode)
            {
                let target_english = !mode.is_english(engine);
                return Some(self.trigger_custom_english_toggle(
                    engine,
                    mode,
                    target_english,
                    true,
                    false,
                    ime_host,
                    input,
                ));
            }
            return Some(KeyProcessResult {
                state: engine.state(),
                accepted: false,
            });
        }

        if keycode == 0xffe5 {
            lock_ignore_poison(&self.pending).armed_modifier_tap = None;
            if mask & RIME_RELEASE_MASK == 0 && mode.switch_key.matches_caps_lock() {
                let target_english = mask & RIME_MOD_LOCK == 0;
                return Some(self.trigger_custom_english_toggle(
                    engine,
                    mode,
                    target_english,
                    false,
                    false,
                    ime_host,
                    input,
                ));
            }
            return Some(KeyProcessResult {
                state: engine.state(),
                accepted: false,
            });
        }

        if mask & RIME_RELEASE_MASK == 0 {
            lock_ignore_poison(&self.pending).armed_modifier_tap = None;
        }
        if mode.switch_key.matches_shortcut(keycode, mask) {
            let target_english = !mode.is_english(engine);
            return Some(self.trigger_custom_english_toggle(
                engine,
                mode,
                target_english,
                true,
                true,
                ime_host,
                input,
            ));
        }
        None
    }

    /// `Return` handling shared by every frontend, see [`RimeBackend::process_enter`].
    pub fn process_enter(&self) -> Option<KeyProcessResult> {
        self.observe(
            |commits| {
                self.dismiss_prediction();
                self.process_composing_cloud_key(key_policy::XK_RETURN, 0, commits)
                    .or_else(|| self.process_enter_now(commits))
            },
            |result| result.as_ref().map(|result| &result.state),
        )
    }

    fn process_enter_now(&self, commits: &mut PredictionCommits) -> Option<KeyProcessResult> {
        if !self.input_policy().composing {
            return Some(KeyProcessResult {
                state: ImeState::empty(),
                accepted: false,
            });
        }
        let mut raw = None;
        if let Some(result) = self.process_package_key(key_policy::XK_RETURN, 0, &mut raw) {
            commits.step(&result.state, raw);
            return Some(result);
        }
        self.with_engine_access_mode(
            true,
            false,
            true,
            |engine, policy, mode, ime_host, before| {
                let mut result = if policy.composing {
                    let (mut result, raw) = engine.process_enter_with_raw();
                    if let Err(error) =
                        self.apply_reset_switch_request(engine, ime_host, before, &mut result.state)
                    {
                        crate::rt_log!(Level::Info, "error", "schema_switch_reset", msg = error);
                    }
                    commits.step(&result.state, raw);
                    result
                } else {
                    KeyProcessResult {
                        state: engine.state(),
                        accepted: false,
                    }
                };
                mode.apply_to_state(&mut result.state);
                result
            },
        )
    }

    /// What the current input context allows.
    pub fn input_policy(&self) -> InputContextPolicy {
        self.policy.current()
    }

    /// Declare what the current input context allows, e.g. on focus change.
    ///
    /// Turning composing off discards whatever was being composed, so the
    /// returned state is the one the frontend has to apply. A busy engine
    /// defers the discard, but records the policy immediately; later keys
    /// cannot pass the sensitive-context check using an older policy.
    ///
    /// The policy is recorded even when no engine can be built, otherwise a
    /// context that turned sensitive while librime was down would come back as
    /// a composing one.
    pub fn set_input_policy(&self, policy: InputContextPolicy) -> Option<ImeState> {
        {
            let mut pending = lock_ignore_poison(&self.pending);
            if self.input_policy() != policy {
                self.prediction.cancel_queued(&self.pending);
                pending.prediction.clear();
            }
            self.policy.set(policy);
        }
        if !policy.composing {
            self.close_package_menu();
        } else if let Some(state) = self
            .with_package_menu(|menu| menu.state())
            .or_else(|| self.prediction_state())
        {
            return Some(state);
        }
        self.with_engine_access_mode(false, false, false, |engine, policy, mode, _, _| {
            let mut state = if !policy.composing {
                engine.clear_composition()
            } else {
                engine.state()
            };
            mode.apply_to_state(&mut state);
            state
        })
    }

    fn select_prediction_with_kind(&self, index: usize) -> Option<(ImeState, bool)> {
        let mut pending = lock_ignore_poison(&self.pending);
        let state = pending.prediction.overlay.as_ref()?;
        let Some(candidate) = state.candidates.get(index) else {
            return Some((state.clone(), false));
        };
        let is_correction = candidate.replace.is_some();
        let state = pending.prediction.overlay.take()?;
        Self::commit_prediction(&mut pending.prediction, state, index)
            .map(|committed| (committed, is_correction))
    }

    fn commit_prediction(
        context: &mut prediction::Context,
        mut state: ImeState,
        index: usize,
    ) -> Option<ImeState> {
        if index >= state.candidates.len() {
            return None;
        }
        let candidate = state.candidates.swap_remove(index);
        let mut state = Self::without_prediction(state);
        if let (Some(count), Some(tail), Some(commit)) = (
            candidate.delete_chars,
            candidate.replace_tail,
            candidate.commit_text,
        ) {
            if context.remove_tail(&tail, count) {
                state.delete_before = count;
                state.replace_original = Some(tail);
                state.committed = Some(commit);
            }
        } else {
            state.committed = Some(candidate.text);
        }
        Some(state)
    }

    fn select_composing_prediction(
        &self,
        index: usize,
        source: AiAcceptSource,
        commits: &mut PredictionCommits,
    ) -> Option<ImeState> {
        let (generation, overlay) = commits.composing.take()?;
        let candidate = overlay.state.candidates.get(index)?;
        let is_correction = candidate.replace.is_some();
        let state = self
            .with_engine_and_mode(|engine, policy, mode, _, _| {
                let pending = lock_ignore_poison(&self.pending);
                if pending.prediction.generation != generation
                    || !policy.allows_ai_prediction()
                    || engine.raw_input().as_deref() != Some(overlay.input.as_str())
                    || overlay.candidates_for(&engine.state()).is_none()
                {
                    return None;
                }
                let commit = candidate
                    .commit_text
                    .as_deref()
                    .unwrap_or(&candidate.text)
                    .to_owned();
                let mut state = engine.clear_composition();
                state.committed = Some(commit);
                mode.apply_to_state(&mut state);
                Some(state)
            })
            .flatten()?;
        if state.committed.is_some() {
            commits.record_ai_accept(source, is_correction);
        }
        Some(state)
    }

    pub fn select_candidate_on_page(&self, index: usize) -> Option<ImeState> {
        self.observe(
            |commits| self.select_candidate(index, false, commits),
            Option::as_ref,
        )
    }

    pub fn select_candidate_global(&self, index: usize) -> Option<ImeState> {
        self.observe(
            |commits| self.select_candidate(index, true, commits),
            Option::as_ref,
        )
    }

    fn select_candidate(
        &self,
        index: usize,
        global: bool,
        commits: &mut PredictionCommits,
    ) -> Option<ImeState> {
        // iOS uses page indices for cloud chips and global indices for expanded native candidates.
        let select_cloud = !cfg!(target_os = "ios") || !global;
        if select_cloud && commits.composing_candidate(index).is_some() {
            commits.space = cfg!(target_os = "ios");
            return self.select_composing_prediction(index, AiAcceptSource::Other, commits);
        }
        if select_cloud {
            if let Some((state, is_correction)) = self.select_prediction_with_kind(index) {
                if state.committed.is_some() {
                    commits.record_ai_accept(AiAcceptSource::Other, is_correction);
                }
                commits.space = cfg!(target_os = "ios");
                return Some(state);
            }
        }
        let mut raw = None;
        if let Some(result) = self.decide_package_menu(
            |menu| {
                if global {
                    menu.select(index)
                } else {
                    menu.page_index(index)
                        .map_or(switcher_model::Decision::Stay, |index| menu.select(index))
                }
            },
            &mut raw,
        ) {
            commits.step(&result.state, raw);
            return Some(result.state);
        }
        self.with_engine_and_mode(|engine, _, _, ime_host, before| {
            let mut state = if global {
                engine.select_candidate_global(index)
            } else {
                engine.select_candidate_on_page(index)
            };
            if let Err(error) =
                self.apply_reset_switch_request(engine, ime_host, before, &mut state)
            {
                crate::rt_log!(Level::Info, "error", "schema_switch_reset", msg = error);
            }
            state
        })
    }

    /// Expanded panels use native global indices, which can overlap cloud page indices.
    #[cfg(target_os = "android")]
    pub fn select_native_candidate_global(&self, index: usize) -> Option<ImeState> {
        self.observe(
            |commits| {
                commits.composing = None;
                self.dismiss_prediction();
                self.select_candidate(index, true, commits)
            },
            Option::as_ref,
        )
    }

    /// A soft Space key can trigger an armed prediction before falling back to editor input.
    #[cfg(target_os = "android")]
    pub fn trigger_armed_prediction(&self) -> bool {
        let mut pending = lock_ignore_poison(&self.pending);
        let policy = self.input_policy();
        let context = &mut pending.prediction;
        if !policy.allows_ai_prediction() || !self.prediction.has_provider() {
            return false;
        }
        let Some(state) = context.armed.take() else {
            return false;
        };
        self.prediction.request(&self.pending, context, &state, 0);
        true
    }

    #[cfg(target_os = "android")]
    pub fn invalidate_prediction_context(&self) {
        let mut pending = lock_ignore_poison(&self.pending);
        self.prediction.cancel_queued(&self.pending);
        pending.prediction.clear();
    }

    pub fn highlight_candidate_on_page(&self, index: usize) -> Option<ImeState> {
        self.observe(
            |_| {
                {
                    let mut pending = lock_ignore_poison(&self.pending);
                    if let Some(state) = pending.prediction.overlay.as_mut() {
                        if index < state.candidates.len() {
                            state.highlighted_candidate_index = index;
                        }
                        return Some(state.clone());
                    }
                }
                self.with_package_menu(|menu| {
                    menu.highlight(index);
                    menu.state()
                })
                .or_else(|| self.with_engine(|engine| engine.highlight_candidate_on_page(index)))
            },
            Option::as_ref,
        )
    }

    pub fn candidate_is_user_phrase_on_page(&self, index: usize) -> Option<bool> {
        if self.with_package_menu(|_| ()).is_some() || self.prediction_state().is_some() {
            return Some(false);
        }
        self.with_engine(|engine| engine.candidate_is_user_phrase_on_page(index))
    }

    pub fn delete_candidate_on_page_result(&self, index: usize) -> Option<(ImeState, bool)> {
        self.observe(
            |_| {
                self.with_package_menu(|menu| menu.state())
                    .or_else(|| self.prediction_state())
                    .map(|state| (state, false))
                    .or_else(|| {
                        self.with_engine(|engine| engine.delete_candidate_on_page_result(index))
                    })
            },
            |result| result.as_ref().map(|(state, _)| state),
        )
    }

    /// Commit whatever is being composed; the path a frontend takes when the
    /// input context ends and the composition must not be lost.
    pub fn commit_composition(&self) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction()
                    .or_else(|| self.with_input_change(|engine| engine.commit_composition()))
            },
            Option::as_ref,
        )
    }

    /// Discard whatever is being composed; the path a frontend takes when the
    /// input context ends and the composition must not reach the client.
    pub fn clear_composition(&self) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction()
                    .or_else(|| self.with_input_change(|engine| engine.clear_composition()))
            },
            Option::as_ref,
        )
    }

    pub fn commit_raw_input(&self) -> Option<ImeState> {
        self.observe(
            |commits| {
                self.dismiss_prediction().or_else(|| {
                    self.with_input_change(|engine| {
                        let (state, raw) = engine.commit_raw_input_with_raw();
                        commits.step(&state, raw);
                        state
                    })
                })
            },
            Option::as_ref,
        )
    }

    pub fn raw_input(&self) -> Option<String> {
        self.with_engine(|engine| engine.raw_input()).flatten()
    }

    /// The package backing the live candidates can differ from the next package on disk.
    pub fn loaded_package_key(&self) -> Option<String> {
        self.with_engine(|_| Self::current_engine_package()).flatten()
    }

    fn current_engine_package() -> Option<String> {
        if let Some(jd) = lock_ignore_poison(&PROCESS_RIME.libjd).as_ref() {
            jd.package_key.clone()
        } else {
            rime::loaded_runtime()?.active_package_key
        }
    }

    /// Capture a visible candidate and its origin together before opening its editor.
    pub fn candidate_word_action(&self, index: usize) -> Option<lua_action::LuaActionRequest> {
        self.capture_candidate_word_action(index, false)
    }

    /// Capture a row from an expanded candidate list, whose indices start on page zero.
    pub fn candidate_word_action_global(&self, index: usize) -> Option<lua_action::LuaActionRequest> {
        self.capture_candidate_word_action(index, true)
    }

    fn capture_candidate_word_action(&self, index: usize, global: bool) -> Option<lua_action::LuaActionRequest> {
        if self.with_package_menu(|_| ()).is_some() || self.prediction_state().is_some() {
            return None;
        }
        self.with_engine_access_mode(false, false, false, |engine, policy, _, _, _| {
            if !policy.allows_candidate_word_actions() {
                return None;
            }
            let state = engine.state();
            if state.ascii_mode || state.schema_id.is_empty() || state.is_package_switcher() {
                return None;
            }
            let page_index = if global {
                index.checked_sub(state.page.checked_mul(state.page_size)?)
            } else {
                Some(index)
            };
            let word = match page_index.and_then(|i| state.candidates.get(i)) {
                Some(candidate) => candidate.text.clone(),
                // The mobile expanded list requests the first 96 candidates.
                None if global && index < 96 => engine.all_candidates_limited(index + 1).into_iter().nth(index)?.text,
                None => return None,
            };
            let code = engine.raw_input()?;
            if code.trim().is_empty() || code.chars().any(char::is_control) || word.is_empty() {
                return None;
            }
            Some(lua_action::LuaActionRequest {
                action: "edit_code_order".into(),
                package_key: Self::current_engine_package(),
                schema: Some(state.schema_id),
                word: Some(word),
                code: Some(code),
            })
        }).flatten()
    }

    pub fn all_candidates_limited(&self, max_count: usize) -> Option<Vec<Candidate>> {
        if let Some(candidates) = self.with_package_menu(|menu| menu.candidates(max_count)) {
            return Some(candidates);
        }
        if let Some(mut state) = self.prediction_state() {
            state.candidates.truncate(max_count);
            return Some(state.candidates);
        }
        self.with_engine(|engine| engine.all_candidates_limited(max_count))
    }

    pub fn list_schemas(&self) -> Option<Vec<SchemaInfo>> {
        self.with_engine(|engine| engine.list_schemas())
    }

    pub fn list_switcher_packages(&self) -> Vec<switcher_model::Package> {
        if !self.can_use_mobile_package_switcher() {
            return Vec::new();
        }
        switcher_model::mobile_packages(
            &self.dirs.user,
            Path::new(&self.dirs.shared),
            PROCESS_RIME.using_libjd(),
        )
    }

    pub fn select_package_schema(
        &self,
        package_key: &str,
        schema_id: &str,
    ) -> Option<KeyProcessResult> {
        self.observe(
            |commits| {
                if schema_id.is_empty() || !self.can_use_mobile_package_switcher() {
                    return None;
                }
                self.dismiss_prediction();
                self.close_package_menu();
                let mut raw = None;
                let result = self.switch_package_selection(package_key, Some(schema_id), &mut raw);
                commits.step(&result.state, raw);
                Some(result)
            },
            |result| result.as_ref().map(|result| &result.state),
        )
    }

    fn can_use_mobile_package_switcher(&self) -> bool {
        self.policy.current().composing
            && try_lock_ignore_poison(&self.inner).is_some_and(|inner| inner.ime_host)
            && engine_choice::is_enabled(&self.dirs.user)
    }

    pub fn current_schema(&self) -> Option<SchemaInfo> {
        self.with_engine(|engine| engine.current_schema()).flatten()
    }

    pub fn schema_switches(&self) -> Option<Vec<SchemaSwitch>> {
        self.with_engine(|engine| engine.schema_switches())
    }

    pub fn select_schema(&self, schema_id: &str) -> Result<ImeState, String> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.select_schema_now(schema_id)
            },
            |result| result.as_ref().ok(),
        )
    }

    fn select_schema_now(&self, schema_id: &str) -> Result<ImeState, String> {
        self.close_package_menu();
        self.context_ascii_mode.store(0, Ordering::Release);
        self.with_engine_and_mode(|engine, _, mode, ime_host, before| {
            let mut state = match engine.select_schema(schema_id) {
                Ok(state) => state,
                Err(error) => {
                    if let Some(before) = before {
                        before.restore(engine, &PROCESS_RIME.schema_root(&self.dirs.user))?;
                    }
                    return Err(error);
                }
            };
            let schema_root = PROCESS_RIME.schema_root(&self.dirs.user);
            if schema_root != self.dirs.user {
                persist_selected_schema(&schema_root, schema_id)?;
                write_current_schema(&schema_root, schema_id)?;
            }
            self.apply_reset_switch_request(engine, ime_host, before, &mut state)?;
            #[cfg(any(target_os = "android", target_os = "ios"))]
            {
                engine.apply_ascii_mode(false);
                state.ascii_mode = false;
            }
            mode.apply_to_state(&mut state);
            Ok(state)
        })
        .ok_or_else(|| "Rime session is unavailable".to_string())?
    }

    pub fn change_page(&self, backward: bool) -> Option<ImeState> {
        self.observe(
            |_| {
                self.with_package_menu(|menu| {
                    menu.change_page(backward);
                    menu.state()
                })
                .or_else(|| self.prediction_state())
                .or_else(|| self.with_input_change(|engine| engine.change_page(backward)))
            },
            Option::as_ref,
        )
    }

    pub fn reset(&self) -> Option<ImeState> {
        self.observe(
            |_| {
                lock_ignore_poison(&self.pending).armed_modifier_tap = None;
                let overlay = self.dismiss_prediction();
                self.with_input_change(|engine| engine.reset()).or(overlay)
            },
            Option::as_ref,
        )
    }

    pub fn is_ascii_mode(&self) -> bool {
        self.with_engine(|engine| engine.is_ascii_mode()).unwrap_or(false)
    }

    pub fn set_ascii_mode(&self, enabled: bool) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.with_mode_change(|engine| engine.set_ascii_mode(enabled))
            },
            Option::as_ref,
        )
    }

    /// Host conversion compartments are local to a context, until its next focus.
    pub fn set_context_ascii_mode(&self, enabled: Option<bool>) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.context_ascii_mode.store(
                    enabled.map_or(0, |enabled| 1 + u8::from(enabled)),
                    Ordering::Release,
                );
                self.with_engine(|engine| {
                    enabled.map_or_else(|| engine.state(), |enabled| engine.set_ascii_mode(enabled))
                })
            },
            Option::as_ref,
        )
    }

    /// Logical English mode, including a dictionary schema with ASCII off.
    /// Keep `is_ascii_mode` for deciding whether keys should pass through.
    pub fn is_english_mode(&self) -> bool {
        self.with_engine_access(false, false, |engine, _, mode, _, _| {
            mode.is_english(engine)
        })
        .unwrap_or(false)
    }

    /// Switch desktop input using the saved ASCII/dictionary preference.
    /// Mobile clients that manage schemas themselves keep using set_ascii_mode.
    pub fn set_english_mode(&self, enabled: bool) -> Result<ImeState, String> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.context_ascii_mode.store(0, Ordering::Release);
                self.with_engine_and_mode(|engine, _, mode, ime_host, before| {
                    let mut state = mode.switch(engine, enabled)?;
                    self.apply_reset_switch_request(engine, ime_host, before, &mut state)?;
                    mode.apply_to_state(&mut state);
                    Ok(state)
                })
                .ok_or_else(|| "Rime session is unavailable".to_string())?
            },
            |result| result.as_ref().ok(),
        )
    }

    fn apply_reset_switch_request(
        &self,
        engine: &dyn ImeBackend,
        ime_host: bool,
        before: Option<&global_input::InputState>,
        state: &mut ImeState,
    ) -> Result<(), String> {
        if ime_host
            && state.schema_id != ".default"
            && before.is_none_or(|before| before.schema_id != state.schema_id)
        {
            engine.apply_reset_switch_request(&PROCESS_RIME.schema_root(&self.dirs.user))?;
            let committed = state.committed.take();
            *state = engine.state();
            state.committed = committed;
        }
        Ok(())
    }

    pub fn get_option(&self, option_name: &str) -> bool {
        self.with_engine(|engine| engine.get_option(option_name))
            .unwrap_or(false)
    }

    pub fn set_option(&self, option_name: &str, enabled: bool) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.with_mode_change(|engine| engine.set_option(option_name, enabled))
            },
            Option::as_ref,
        )
    }

    fn with_mode_change(
        &self,
        action: impl FnOnce(&dyn ImeBackend) -> ImeState,
    ) -> Option<ImeState> {
        self.context_ascii_mode.store(0, Ordering::Release);
        self.with_input_change(action)
    }

    /// What the linked librime can do natively, see [`EngineCapabilities`].
    pub fn capabilities(&self) -> EngineCapabilities {
        self.with_engine(|engine| engine.capabilities())
            .unwrap_or_else(EngineCapabilities::none)
    }

    /// Run `action` on an engine that matches the current generation,
    /// rebuilding it first when a reload invalidated the previous one.
    /// Lock order: reload barrier → session → librime.
    fn with_engine<T>(&self, action: impl FnOnce(&dyn ImeBackend) -> T) -> Option<T> {
        self.with_engine_and_policy(|engine, _| action(engine))
    }

    fn with_input_change(&self, action: impl FnOnce(&dyn ImeBackend) -> ImeState) -> Option<ImeState> {
        self.close_package_menu();
        self.with_engine_and_mode(|engine, _, mode, _, _| {
            let mut state = action(engine);
            mode.apply_to_state(&mut state);
            state
        })
    }

    /// Same as [`ImeRuntimeSession::with_engine`], but the action also sees the
    /// input context policy, so that policy checks and the librime call they
    /// guard cannot be split by another thread.
    fn with_engine_and_policy<T>(
        &self,
        action: impl FnOnce(&dyn ImeBackend, InputContextPolicy) -> T,
    ) -> Option<T> {
        self.with_engine_access(false, false, |engine, policy, _, _, _| {
            action(engine, policy)
        })
    }

    fn with_engine_and_mode<T>(
        &self,
        action: impl FnOnce(
            &dyn ImeBackend,
            InputContextPolicy,
            &mut english_mode::EnglishModeController,
            bool,
            Option<&global_input::InputState>,
        ) -> T,
    ) -> Option<T> {
        self.with_engine_access(true, false, action)
    }

    fn with_engine_access<T>(
        &self,
        publish: bool,
        invalidate_peers: bool,
        action: impl FnOnce(
            &dyn ImeBackend,
            InputContextPolicy,
            &mut english_mode::EnglishModeController,
            bool,
            Option<&global_input::InputState>,
        ) -> T,
    ) -> Option<T> {
        self.with_engine_access_mode(publish, invalidate_peers, true, action)
    }

    fn with_engine_access_mode<T>(
        &self,
        publish: bool,
        invalidate_peers: bool,
        rebuild: bool,
        action: impl FnOnce(
            &dyn ImeBackend,
            InputContextPolicy,
            &mut english_mode::EnglishModeController,
            bool,
            Option<&global_input::InputState>,
        ) -> T,
    ) -> Option<T> {
        #[cfg(all(
            test,
            any(target_os = "windows", target_os = "macos", target_os = "linux")
        ))]
        if !runtime_access_tests::allow_engine_access() {
            return None;
        }
        // Wait before taking any lock needed by the builder.
        // Keep the loaded schema usable while another process compiles its replacement.
        let use_loaded_schema = deployment_state::cached_deployment_in_progress(&self.dirs.user)
            && try_lock_ignore_poison(&self.inner).is_some_and(|inner| {
                inner.engine.is_some()
                    && inner.generation == PROCESS_RIME.generation.load(Ordering::SeqCst)
            });
        let _build = if rebuild && !use_loaded_schema {
            Some(PROCESS_RIME.build.acquire()?)
        } else {
            None
        };
        let ime_host = try_lock_ignore_poison(&self.inner)?.ime_host && !PROCESS_RIME.using_libjd();
        let pending_lua = !rebuild && ime_host && self.lua_reload_needed();
        let lua_ready = !ime_host
            || if rebuild {
                self.try_finish_lua_reload()
            } else {
                !deployment_state::cached_deployment_in_progress(&self.dirs.user)
                    && !self.lua_reload_deferred()
                    && (!pending_lua || self.try_finish_lua_reload_mode(false))
            };
        if pending_lua && !lua_ready {
            self.schedule_prewarm();
            return None;
        }
        let result =
            self.with_engine_access_inner(publish, invalidate_peers, lua_ready, rebuild, action);
        // F4 and mobile selection publish while holding session locks.
        if ime_host && rebuild {
            self.try_finish_lua_reload();
        }
        result
    }

    fn lua_reload_needed(&self) -> bool {
        if deployment_state::cached_deployment_in_progress(&self.dirs.user)
            || self.lua_reload_deferred()
            || rime::loaded_schema_root(&self.dirs.user) != self.dirs.user
        {
            return false;
        }
        rime_lua::RELOAD_PENDING.load(Ordering::Acquire)
            || schema_switch_request::pending_for_process(&self.dirs.user)
                .ok()
                .flatten()
                .is_some_and(|request| request.schema_id.is_some())
            || !rime::loaded_lua_is_current(&self.dirs.user)
    }

    fn lua_reload_deferred(&self) -> bool {
        if PROCESS_RIME.using_libjd() {
            return false;
        }
        lock_ignore_poison(&PROCESS_RIME.lua_retry_after)
            .as_ref()
            .is_some_and(|(root, after)| root == &self.dirs.user && Instant::now() < *after)
    }

    fn try_finish_lua_reload(&self) -> bool {
        self.try_finish_lua_reload_mode(true)
    }

    fn try_finish_lua_reload_mode(&self, reinitialize: bool) -> bool {
        if deployment_state::cached_deployment_in_progress(&self.dirs.user) {
            return false;
        }
        let Some(initialized) = try_lock_ignore_poison(&PROCESS_RIME.initialized) else {
            return false;
        };
        if initialized.as_ref() != Some(&self.dirs) {
            return false;
        }
        if PROCESS_RIME.using_libjd() {
            return true;
        }
        if rime::loaded_schema_root(&self.dirs.user) != self.dirs.user {
            return true;
        }
        drop(initialized);
        if lock_ignore_poison(&PROCESS_RIME.lua_retry_after)
            .as_ref()
            .is_some_and(|(root, after)| root == &self.dirs.user && Instant::now() < *after)
        {
            return false;
        }
        let result =
            schema_switch_request::pending_for_process(&self.dirs.user).and_then(|request| {
                self.finish_lua_reload(request.and_then(|r| r.schema_id).as_deref(), reinitialize)
            });
        match result {
            Ok(()) => {
                let ready = !rime_lua::RELOAD_PENDING.load(Ordering::Acquire);
                if ready {
                    *lock_ignore_poison(&PROCESS_RIME.lua_retry_after) = None;
                }
                ready
            }
            Err(error) => {
                if reinitialize
                    && try_lock_ignore_poison(&PROCESS_RIME.initialized)
                        .is_some_and(|initialized| initialized.as_ref() == Some(&self.dirs))
                {
                    defer_rime_lua_reload(&self.dirs.user, &error);
                }
                false
            }
        }
    }

    fn finish_lua_reload(&self, requested: Option<&str>, reinitialize: bool) -> Result<(), String> {
        let mut initialized =
            try_lock_ignore_poison(&PROCESS_RIME.initialized).ok_or("Rime is busy")?;
        if initialized.as_ref() != Some(&self.dirs) {
            return Err("Rime session belongs to another user directory".into());
        }
        if requested.is_none()
            && !rime_lua::RELOAD_PENDING.load(Ordering::Acquire)
            && rime::loaded_lua_is_current(&self.dirs.user)
        {
            return Ok(());
        }
        let _barrier = PROCESS_RIME
            .reload_barrier
            .try_write()
            .map_err(|_| "Rime is busy")?;
        if deployment_in_progress(&self.dirs.user) {
            return Err("Rime deployment is busy".into());
        }
        let retry = lock_ignore_poison(&rime_lua::SAVE_RETRY).clone();
        let retry = retry.filter(|(root, _)| root == &self.dirs.user);
        let save_error = retry.as_ref().and_then(|(root, id)| {
            match persist_selected_schema(root, id).and_then(|()| write_current_schema(root, id)) {
                Ok(()) => {
                    *lock_ignore_poison(&rime_lua::SAVE_RETRY) = None;
                    None
                }
                Err(error) => Some(error),
            }
        });
        let requested = if save_error.is_some() {
            retry.as_ref().map(|(_, id)| id.as_str())
        } else {
            requested
        };
        match requested {
            Some(id) => {
                rime_lua::select(&self.dirs.user, id)?;
            }
            None => regenerate_active_rime_lua(&self.dirs.user)?,
        }
        if !rime::loaded_lua_is_current(&self.dirs.user) {
            if !reinitialize {
                return Err("Rime Lua reload requires background rebuilding".into());
            }
            PROCESS_RIME.drop_live_engines();
            let result = rime::reinitialize_rime(
                self.dirs.user.to_string_lossy().into_owned(),
                self.dirs.shared.clone(),
            );
            PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
            *initialized = result.is_ok().then(|| self.dirs.clone());
            result?;
            if save_error.is_none() {
                PROCESS_RIME.apply_pending_switch_request(&self.dirs.user)?;
            }
        }
        // Consume under the directory lock and write barrier, excluding publishers.
        if let Some(error) = save_error {
            defer_rime_lua_reload(&self.dirs.user, &error);
        } else {
            rime_lua::RELOAD_PENDING.store(false, Ordering::Release);
        }
        Ok(())
    }

    fn with_engine_access_inner<T>(
        &self,
        publish: bool,
        invalidate_peers: bool,
        lua_ready: bool,
        rebuild: bool,
        action: impl FnOnce(
            &dyn ImeBackend,
            InputContextPolicy,
            &mut english_mode::EnglishModeController,
            bool,
            Option<&global_input::InputState>,
        ) -> T,
    ) -> Option<T> {
        // A surviving session must not rebuild against another runtime's
        // deployment. Take locks in the same order as initialization, and keep
        // the read barrier pinned before releasing the directory check.
        let initialized = try_lock_ignore_poison(&PROCESS_RIME.initialized)?;
        if initialized.as_ref() != Some(&self.dirs) {
            return None;
        }
        let libjd = PROCESS_RIME.using_libjd();
        let schema_root = PROCESS_RIME.schema_root(&self.dirs.user);
        if !libjd && lua_ready
            && self
                .inner
                .try_lock()
                .ok()
                .is_some_and(|inner| inner.ime_host)
            && schema_switch_request::pending_for_process(&schema_root)
                .ok()
                .flatten()
                .is_some()
        {
            if let Ok(_barrier) = PROCESS_RIME.reload_barrier.try_write() {
                if !rebuild {
                    let generation = PROCESS_RIME.generation.load(Ordering::SeqCst);
                    let sessions = try_lock_ignore_poison(&PROCESS_RIME.sessions)?;
                    let current = sessions
                        .iter()
                        .filter_map(|session| session.inner.upgrade())
                        .all(|session| {
                            try_lock_ignore_poison(&session).is_some_and(|inner| {
                                inner.user_data_dir != self.dirs.user
                                    || (inner.generation == generation && inner.engine.is_some())
                            })
                        });
                    if !current {
                        self.schedule_prewarm();
                        return None;
                    }
                }
                let _rime = rime::try_rime_api_lock()?;
                PROCESS_RIME
                    .apply_pending_switch_request(&self.dirs.user)
                    .ok()?;
            }
        }
        // Builds have already been awaited without holding runtime locks.
        let _barrier = try_read_ignore_poison(&PROCESS_RIME.reload_barrier)?;
        drop(initialized);
        let mut inner = try_lock_ignore_poison(&self.inner)?;
        let _rime = if libjd { None } else { Some(rime::try_rime_api_lock()?) };
        if !rebuild
            && (inner.engine.is_none()
                || inner.generation != PROCESS_RIME.generation.load(Ordering::SeqCst))
        {
            return None;
        }
        self.refresh_if_needed(&mut inner).ok()?;
        #[cfg(any(target_os = "android", target_os = "ios"))]
        if let Some(id) = inner.pending_schema_id.clone() {
            let engine = inner.engine.as_deref()?;
            if !engine.is_composing() {
                engine.select_schema(&id).ok()?;
                engine.apply_reset_switch_request(&schema_root).ok()?;
                publish_current_schema(&schema_root, &id);
                inner.pending_schema_id = None;
            }
        }
        let ime_host = inner.ime_host;
        let (policy, clear_composition) = self.policy.take_for_engine();
        let ImeRuntimeSessionInner {
            engine,
            english_mode,
            applied_input_version,
            last_input_state,
            #[cfg(any(target_os = "android", target_os = "ios"))]
            pending_schema_id,
            ..
        } = &mut *inner;
        let engine = engine.as_deref()?;
        let first_input = last_input_state.is_none();
        if clear_composition {
            engine.discard_composition();
        }
        let context_ascii_mode = self.context_ascii_mode.load(Ordering::Acquire);
        if context_ascii_mode != 0 {
            engine.apply_ascii_mode(context_ascii_mode == 2);
        }
        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        if ime_host {
            let mut global = lock_ignore_poison(&PROCESS_RIME.global_input);
            let global =
                global_input::GlobalInput::get(&mut global, engine, &self.dirs.user, &schema_root);
            if policy.composing && context_ascii_mode == 0 {
                if *applied_input_version != global.version && !engine.is_composing() {
                    global.apply(engine, &schema_root).ok()?;
                    *applied_input_version = global.version;
                }
                let before = publish
                    .then(|| global_input::InputState::read(engine))
                    .and_then(|state| {
                        if state.is_switcher() {
                            last_input_state.clone()
                        } else {
                            Some(state)
                        }
                    });
                if let Some(before) = &before {
                    *last_input_state = Some(before.clone());
                }
                let result = action(
                    engine,
                    policy,
                    &mut global.english_mode,
                    ime_host,
                    before.as_ref(),
                );
                if let Some(before) = before {
                    let after = global_input::InputState::read(engine);
                    let changed = global.publish(&before, &after);
                    if (changed || first_input) && policy.learning && !libjd {
                        PROCESS_RIME.publish_live_switches(&self.dirs.user, &schema_root, global.state());
                    }
                    if !after.is_switcher() {
                        *last_input_state = Some(after.clone());
                    }
                    if global.matches(&after) {
                        *applied_input_version = global.version;
                    }
                } else if invalidate_peers {
                    // Caps Lock's ASCII state belongs to this composer's internal toggle.
                    // Invalidate peers without turning it into a global language preference.
                    global.version += 1;
                    *applied_input_version = global.version;
                }
                return Some(result);
            }
            *applied_input_version = 0;
        }
        #[cfg(any(target_os = "android", target_os = "ios"))]
        let _ = (publish, invalidate_peers, applied_input_version);
        let before = (ime_host && publish)
            .then(|| global_input::InputState::read(engine))
            .and_then(|state| {
                if state.is_switcher() {
                    last_input_state.clone()
                } else {
                    Some(state)
                }
            });
        if let Some(before) = &before {
            *last_input_state = Some(before.clone());
        }
        let result = action(engine, policy, english_mode, ime_host, before.as_ref());
        #[cfg(any(target_os = "android", target_os = "ios"))]
        if let Some(before) = before {
            let after = global_input::InputState::read(engine);
            if !after.is_switcher() {
                if before.schema_id != after.schema_id {
                    *pending_schema_id = None;
                    publish_current_schema(&schema_root, &after.schema_id);
                }
                if policy == InputContextPolicy::default()
                    && context_ascii_mode == 0
                    && !libjd
                    && (first_input || before != after)
                {
                    PROCESS_RIME.publish_live_switches(&self.dirs.user, &schema_root, &after);
                }
                *last_input_state = Some(after);
            }
        }
        Some(result)
    }

    fn refresh_if_needed(&self, inner: &mut ImeRuntimeSessionInner) -> Result<(), String> {
        Self::rebuild_engine(inner, &self.dirs.user, &self.pending)
    }

    fn rebuild_engine(
        inner: &mut ImeRuntimeSessionInner,
        root: &Path,
        pending: &Mutex<PendingRuntimeInput>,
    ) -> Result<(), String> {
        let current = PROCESS_RIME.generation.load(Ordering::SeqCst);
        if inner.generation == current && inner.engine.is_some() {
            return Ok(());
        }
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let result = (|| {
            // Drop the previous engine before creating the replacement: librime
            // hands a new session the cached config and dictionaries as long as any
            // other session still references them.
            inner.usable = None;
            if let Some(engine) = inner.engine.take() {
                inner.carried_ascii_mode = Some(engine.is_ascii_mode());
                inner.carried_english_mode = Some(inner.english_mode.is_english(engine.as_ref()));
            }
            let engine = PROCESS_RIME.create_backend(root)?;
            let schema_root = PROCESS_RIME.schema_root(root);
            let mode = english_mode::read_english_mode(root);
            let switch_key = english_mode::read_english_switch_key(root);
            let switcher_hotkey = switcher_model::read_switcher_hotkey(root);
            let settings = PredictionSettings::read(root);
            {
                let mut pending = lock_ignore_poison(pending);
                if pending.prediction.settings != settings {
                    pending.prediction.clear();
                    pending.prediction.settings = settings;
                }
            }
            let schemas = engine.list_schemas();
            inner.english_mode.configure_with_keys(
                mode,
                switch_key.clone(),
                switcher_hotkey.clone(),
                schemas.clone(),
            );
            #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
            if inner.ime_host {
                let mut global = lock_ignore_poison(&PROCESS_RIME.global_input);
                let global =
                    global_input::GlobalInput::get(&mut global, engine.as_ref(), root, &schema_root);
                global.english_mode.configure_with_keys(
                    mode,
                    switch_key,
                    switcher_hotkey,
                    schemas,
                );
                global.apply(engine.as_ref(), &schema_root)?;
                inner.carried_ascii_mode = None;
                inner.carried_english_mode = None;
            }
            // Restore live language state before applying any new app request.
            let carried_ascii = inner.carried_ascii_mode.take();
            if let Some(ascii_mode) = carried_ascii {
                engine.apply_ascii_mode(ascii_mode);
            }
            if cfg!(not(any(target_os = "android", target_os = "ios"))) {
                if let Some(english) = inner.carried_english_mode.take() {
                    if let Err(error) = inner.english_mode.restore(engine.as_ref(), english) {
                        // A removed or broken optional dictionary must not
                        // prevent the rebuilt session from accepting input.
                        engine.apply_ascii_mode(english);
                        crate::rt_log!(Level::Info, "error", "english_mode_restore", msg = error);
                    }
                }
            }
            if inner.ime_host {
                engine.apply_reset_switch_request(&schema_root)?;
            }
            #[cfg(any(target_os = "android", target_os = "ios"))]
            if carried_ascii.is_none() {
                engine.apply_ascii_mode(false);
            }
            inner.engine = Some(engine);
            inner.generation = current;
            inner.applied_input_version = 0;
            inner.last_input_state = None;
            inner.usable = Some(deployment_state::engine_loaded(root));
            Ok(())
        })();
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "engine_rebuild",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                ok = result.is_ok()
            );
        }
        result
    }
}
