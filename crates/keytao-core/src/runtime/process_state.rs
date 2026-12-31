use super::*;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, LazyLock, Mutex, OnceLock, RwLock};
use std::time::{Duration, Instant, SystemTime};

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
const DEFAULT_SPARE_IDLE_TIMEOUT_MS: u64 = 5 * 60 * 1000;
#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
const DEFAULT_SPARE_FILL_DELAY_MS: u64 = 120;
const MAX_STAMP_CONTENT_BYTES: u64 = 64 * 1024;

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct SettingsFileStamp {
    len: u64,
    modified: Option<SystemTime>,
    #[cfg(unix)]
    identity: (u64, u64, i64, i64),
    #[cfg(windows)]
    win_times: (u64, u64),
    content: Option<Vec<u8>>,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl SettingsFileStamp {
    fn read_meta(path: &Path, include_content: bool) -> Option<Self> {
        let meta = std::fs::symlink_metadata(path).ok()?;
        if !meta.is_file() {
            return None;
        }
        #[cfg(unix)]
        let identity = {
            use std::os::unix::fs::MetadataExt;
            (meta.dev(), meta.ino(), meta.ctime(), meta.ctime_nsec())
        };
        #[cfg(windows)]
        let win_times = {
            use std::os::windows::fs::MetadataExt;
            (meta.creation_time(), meta.last_write_time())
        };
        let content = if include_content && meta.len() <= MAX_STAMP_CONTENT_BYTES {
            std::fs::read(path).ok()
        } else {
            None
        };
        Some(Self {
            len: meta.len(),
            modified: meta.modified().ok(),
            #[cfg(unix)]
            identity,
            #[cfg(windows)]
            win_times,
            content,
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
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct SessionConfigStamp {
    settings: Option<SettingsFileStamp>,
    staging_default: Option<SettingsFileStamp>,
    user_default_custom: Option<SettingsFileStamp>,
    user_default: Option<SettingsFileStamp>,
    active_schema_id: Option<String>,
    staging_schema: Option<SettingsFileStamp>,
    user_schema: Option<SettingsFileStamp>,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl SessionConfigStamp {
    pub(crate) fn read(root: &Path, schema_root: &Path) -> Self {
        let staging_dir = rime::loaded_runtime()
            .filter(|dirs| dirs.active_package_key.is_some() || dirs.user_data_dir == root)
            .map(|dirs| dirs.staging_dir)
            .unwrap_or_else(|| schema_root.join("build"));
        let active_schema_id = current_schema_id_from_dir(root)
            .or_else(|| current_schema_id_from_dir(schema_root))
            .or_else(|| {
                std::fs::read_to_string(schema_root.join(".keytao-current-schema"))
                    .ok()
                    .map(|s| s.trim().to_owned())
                    .filter(|s| !s.is_empty())
            });
        let (staging_schema, user_schema) = match active_schema_id.as_deref() {
            Some(id) => (
                SettingsFileStamp::read_meta(&staging_dir.join(format!("{id}.schema.yaml")), false),
                SettingsFileStamp::read_meta(&schema_root.join(format!("{id}.schema.yaml")), false),
            ),
            None => (None, None),
        };
        Self {
            settings: SettingsFileStamp::read_meta(&root.join(english_mode::SETTINGS_FILE), true),
            staging_default: SettingsFileStamp::read_meta(&staging_dir.join("default.yaml"), true),
            user_default_custom: SettingsFileStamp::read_meta(
                &schema_root.join("default.custom.yaml"),
                true,
            ),
            user_default: SettingsFileStamp::read_meta(&schema_root.join("default.yaml"), true),
            active_schema_id,
            staging_schema,
            user_schema,
        }
    }
}

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
pub(super) struct SpareBackend {
    pub(super) root: PathBuf,
    pub(super) schema_root: PathBuf,
    pub(super) generation: u64,
    pub(super) schema_id: String,
    pub(super) config_stamp: SessionConfigStamp,
    pub(super) backend: Box<dyn ImeBackend>,
}

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
#[derive(Clone)]
struct SpareFillTarget {
    dirs: RimeDataDirs,
    generation: u64,
    due_ms: u64,
}

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
struct SpareWorkerState {
    pending_fill: Option<SpareFillTarget>,
    cancel_epoch: u64,
    creating: bool,
    started: bool,
}

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
struct SpareSessionWorker {
    state: Mutex<SpareWorkerState>,
    wake: Condvar,
}

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
static SPARE_WORKER: LazyLock<SpareSessionWorker> = LazyLock::new(|| SpareSessionWorker {
    state: Mutex::new(SpareWorkerState {
        pending_fill: None,
        cancel_epoch: 0,
        creating: false,
        started: false,
    }),
    wake: Condvar::new(),
});

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
fn monotonic_now_ms() -> u64 {
    static START: OnceLock<Instant> = OnceLock::new();
    let base = START.get_or_init(Instant::now);
    Instant::now().saturating_duration_since(*base).as_millis() as u64
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Clone)]
pub(crate) struct CachedSessionConfig {
    pub(crate) root: PathBuf,
    pub(crate) schema_root: PathBuf,
    pub(crate) generation: u64,
    pub(crate) platform: ai_shortcuts::AiShortcutPlatform,
    pub(crate) config_stamp: SessionConfigStamp,
    pub(crate) mode: english_mode::EnglishMode,
    pub(crate) switch_key: english_mode::EnglishSwitchKey,
    pub(crate) switcher_hotkey: switcher_model::SwitcherHotkey,
    pub(crate) ai_shortcuts: ai_shortcuts::AiShortcuts,
    pub(crate) schema_english: Vec<SchemaShortcut>,
    pub(crate) prediction_settings: PredictionSettings,
    pub(crate) habits_settings: InputHabitsSettings,
    pub(crate) schemas: Vec<SchemaInfo>,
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
pub(crate) struct ProcessRimeState {
    /// The directories librime is initialized for, `None` while it is down.
    pub(crate) initialized: Mutex<Option<RimeDataDirs>>,
    pub(crate) libjd: Mutex<Option<runtime_libjd::ActiveJd>>,
    /// Bumped whenever librime was torn down; a session whose generation is
    /// behind rebuilds its engine before its next call.
    pub(crate) generation: AtomicU64,
    /// Held for reading while a session touches its engine and for writing
    /// while librime is torn down, so that no session call can race a
    /// finalize/initialize cycle.
    pub(crate) reload_barrier: RwLock<()>,
    /// Every session handed out in this process. A teardown must drop their
    /// engines before finalizing librime; entries die with their session.
    pub(crate) sessions: Mutex<Vec<WeakRuntimeSession>>,
    pub(crate) build: EngineBuildLock,
    pub(super) prewarm_pass: EngineBuildLock,
    pub(super) package_reload: Mutex<Option<(PathBuf, String, u64)>>,
    pub(crate) prewarm_scheduled: AtomicBool,
    pub(crate) lua_retry_after: Mutex<Option<(PathBuf, Instant)>>,
    pub(crate) session_config_cache: Mutex<Option<CachedSessionConfig>>,
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(super) spare_backend: Mutex<Option<SpareBackend>>,
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) last_activity_ms: AtomicU64,
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) spare_idle_timeout_ms: AtomicU64,
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) spare_fill_delay_ms: AtomicU64,
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) pool_enabled: AtomicBool,
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) pool_hits: AtomicU64,
    pub(crate) session_config_loads: AtomicU64,
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(super) global_input: Mutex<Option<global_input::GlobalInput>>,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) static PROCESS_RIME: ProcessRimeState = ProcessRimeState {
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
    session_config_cache: Mutex::new(None),
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    spare_backend: Mutex::new(None),
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    last_activity_ms: AtomicU64::new(0),
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    spare_idle_timeout_ms: AtomicU64::new(DEFAULT_SPARE_IDLE_TIMEOUT_MS),
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    spare_fill_delay_ms: AtomicU64::new(DEFAULT_SPARE_FILL_DELAY_MS),
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pool_enabled: AtomicBool::new(true),
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pool_hits: AtomicU64::new(0),
    session_config_loads: AtomicU64::new(0),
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
    /// Cancel any queued background spare build and drop any stored spare
    /// outside the spare mutex. Callers that already hold `reload_barrier`
    /// (e.g. `drop_live_engines`, `finalize_rime`) use this directly.
    pub(crate) fn clear_backend_pool(&self) {
        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        {
            {
                let mut state = lock_ignore_poison(&SPARE_WORKER.state);
                state.pending_fill = None;
                state.cancel_epoch = state.cancel_epoch.wrapping_add(1);
                SPARE_WORKER.wake.notify_all();
            }
            let drained = lock_ignore_poison(&self.spare_backend).take();
            drop(drained);
        }
        *lock_ignore_poison(&self.session_config_cache) = None;
    }

    /// Release any held spare session safely from an external lifecycle hook
    /// (e.g., before system sleep) while respecting `reload_barrier`.
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) fn release_spare_session(&self) {
        {
            let mut state = lock_ignore_poison(&SPARE_WORKER.state);
            state.pending_fill = None;
            state.cancel_epoch = state.cancel_epoch.wrapping_add(1);
            SPARE_WORKER.wake.notify_all();
            while state.creating {
                state = SPARE_WORKER
                    .wake
                    .wait(state)
                    .unwrap_or_else(PoisonError::into_inner);
            }
        }
        let _barrier = self
            .reload_barrier
            .read()
            .unwrap_or_else(PoisonError::into_inner);
        let drained = lock_ignore_poison(&self.spare_backend).take();
        drop(drained);
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) fn record_input_activity(&self) {
        self.last_activity_ms
            .store(monotonic_now_ms(), Ordering::Relaxed);
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    fn is_spare_idle_expired(&self) -> bool {
        let last = self.last_activity_ms.load(Ordering::Relaxed);
        let timeout = self.spare_idle_timeout_ms.load(Ordering::Acquire);
        monotonic_now_ms().saturating_sub(last) >= timeout
    }

    /// Take the fresh, never-used spare backend if it still matches the current
    /// runtime generation, settings/schema stamp, active schema, and idle window.
    /// Any stale spare is dropped outside the `spare_backend` mutex.
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) fn take_spare_backend(
        &self,
        root: &Path,
        schema_root: &Path,
        generation: u64,
        config_stamp: &SessionConfigStamp,
    ) -> Option<Box<dyn ImeBackend>> {
        let candidate = lock_ignore_poison(&self.spare_backend).take()?;
        let schema_matches = lock_ignore_poison(&self.global_input)
            .as_ref()
            .filter(|global| global.root() == schema_root)
            .is_none_or(|global| global.schema_id() == candidate.schema_id);
        let valid = self.pool_enabled.load(Ordering::Acquire)
            && !rime::user_config_needs_flush()
            && !self.is_spare_idle_expired()
            && schema_matches
            && candidate.root == root
            && candidate.schema_root == schema_root
            && candidate.generation == generation
            && candidate.config_stamp == *config_stamp;
        if valid {
            self.pool_hits.fetch_add(1, Ordering::Relaxed);
            Some(candidate.backend)
        } else {
            drop(candidate);
            None
        }
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) fn pooled_backend_count(&self, root: &Path, generation: u64) -> usize {
        usize::from(
            lock_ignore_poison(&self.spare_backend)
                .as_ref()
                .is_some_and(|spare| spare.root == root && spare.generation == generation),
        )
    }

    /// Schedule background creation of one fresh, never-used spare session off
    /// the key path after `delay`.
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) fn schedule_spare_session(&self, dirs: RimeDataDirs, delay: Duration) {
        if self.using_libjd() || !self.pool_enabled.load(Ordering::Acquire) {
            return;
        }
        let generation = self.generation.load(Ordering::SeqCst);
        if lock_ignore_poison(&self.spare_backend)
            .as_ref()
            .is_some_and(|spare| spare.root == dirs.user && spare.generation == generation)
        {
            return;
        }
        let due_ms = monotonic_now_ms().saturating_add(delay.as_millis() as u64);
        let mut state = lock_ignore_poison(&SPARE_WORKER.state);
        state.pending_fill = Some(SpareFillTarget {
            dirs,
            generation,
            due_ms,
        });
        if !state.started {
            state.started = true;
            let _ = std::thread::Builder::new()
                .name("keytao-spare".into())
                .spawn(spare_worker_loop);
        }
        SPARE_WORKER.wake.notify_all();
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) fn set_spare_idle_timeout_ms(&self, ms: u64) {
        self.spare_idle_timeout_ms.store(ms, Ordering::Release);
        let _state = lock_ignore_poison(&SPARE_WORKER.state);
        SPARE_WORKER.wake.notify_all();
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) fn set_spare_fill_delay_ms(&self, ms: u64) {
        self.spare_fill_delay_ms.store(ms, Ordering::Release);
        let _state = lock_ignore_poison(&SPARE_WORKER.state);
        SPARE_WORKER.wake.notify_all();
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) fn wait_for_spare_session_for_test(&self, root: &Path, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        let generation = self.generation.load(Ordering::SeqCst);
        let mut state = lock_ignore_poison(&SPARE_WORKER.state);
        loop {
            if lock_ignore_poison(&self.spare_backend)
                .as_ref()
                .is_some_and(|spare| spare.root == root && spare.generation == generation)
            {
                return true;
            }
            let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                return false;
            };
            let wait = remaining.min(Duration::from_millis(50));
            let (guard, _) = SPARE_WORKER
                .wake
                .wait_timeout(state, wait)
                .unwrap_or_else(PoisonError::into_inner);
            state = guard;
        }
    }

    pub(crate) fn session_config(
        &self,
        root: &Path,
        schema_root: &Path,
        generation: u64,
        platform: ai_shortcuts::AiShortcutPlatform,
        engine: &dyn ImeBackend,
    ) -> CachedSessionConfig {
        let config_stamp = SessionConfigStamp::read(root, schema_root);
        self.session_config_with_stamp(root, schema_root, generation, platform, config_stamp, engine)
    }

    pub(crate) fn session_config_with_stamp(
        &self,
        root: &Path,
        schema_root: &Path,
        generation: u64,
        platform: ai_shortcuts::AiShortcutPlatform,
        config_stamp: SessionConfigStamp,
        engine: &dyn ImeBackend,
    ) -> CachedSessionConfig {
        {
            let cache = lock_ignore_poison(&self.session_config_cache);
            if let Some(cached) = cache.as_ref() {
                if cached.root == root
                    && cached.schema_root == schema_root
                    && cached.generation == generation
                    && cached.platform == platform
                    && cached.config_stamp == config_stamp
                {
                    return cached.clone();
                }
            }
        }
        let config = CachedSessionConfig {
            root: root.to_path_buf(),
            schema_root: schema_root.to_path_buf(),
            generation,
            platform,
            config_stamp,
            mode: english_mode::read_english_mode(root),
            switch_key: english_mode::read_english_switch_key(root),
            switcher_hotkey: switcher_model::read_switcher_hotkey(root),
            ai_shortcuts: ai_shortcuts::read_ai_shortcuts_for_platform(root, platform),
            schema_english: ai_shortcuts::read_schema_english_switch_shortcuts(schema_root),
            prediction_settings: PredictionSettings::read(root),
            habits_settings: InputHabitsSettings::read(root),
            schemas: engine.list_schemas(),
        };
        self.session_config_loads.fetch_add(1, Ordering::Relaxed);
        *lock_ignore_poison(&self.session_config_cache) = Some(config.clone());
        config
    }

    /// Drop the engine of every live session so that librime is left without a
    /// single strong reference to its cached config, tables and prisms.
    /// The ascii_mode of each engine is carried over to its replacement.
    /// Callers hold the reload barrier for writing.
    pub(super) fn drop_live_engines(&self) {
        self.clear_backend_pool();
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

    pub(super) fn register(&self, session: &ImeRuntimeSession) {
        let mut sessions = lock_ignore_poison(&self.sessions);
        sessions.retain(|session| session.inner.strong_count() > 0);
        sessions.push(WeakRuntimeSession {
            dirs: session.dirs.clone(),
            inner: Arc::downgrade(&session.inner),
            policy: Arc::downgrade(&session.policy),
            context_ascii_mode: Arc::downgrade(&session.context_ascii_mode),
            voice_available: Arc::downgrade(&session.voice_available),
            pending: Arc::downgrade(&session.pending),
            prediction: Arc::downgrade(&session.prediction),
        });
    }

    pub(super) fn refresh_prediction_settings(&self, root: &Path) {
        let settings = PredictionSettings::read(root);
        let habits_settings = InputHabitsSettings::read(root);
        for session in lock_ignore_poison(&self.sessions).iter() {
            if session.dirs.user == root {
                let prediction = session.prediction.upgrade();
                if let Some(prediction) = &prediction {
                    prediction.set_habits_enabled(habits_settings.enabled);
                }
                let externally_cleared = prediction
                    .as_ref()
                    .is_some_and(|prediction| prediction.sync_habits_now());
                if let Some(pending_arc) = session.pending.upgrade() {
                    let mut pending = lock_ignore_poison(&pending_arc);
                    if externally_cleared {
                        if let Some(prediction) = &prediction {
                            prediction.cancel_queued(&pending_arc);
                        }
                        pending.prediction.habit_chain.discard_and_break();
                        pending.prediction.clear();
                    }
                    if pending.prediction.settings != settings
                        || pending.prediction.habits_settings != habits_settings
                    {
                        if let Some(prediction) = &prediction {
                            prediction.cancel_queued(&pending_arc);
                        }
                        if !externally_cleared {
                            if let Some(pair) = pending.prediction.habit_chain.finalize_and_break() {
                                if let Some(prediction) = &prediction {
                                    prediction.learn_pending_habit(pair);
                                    prediction.schedule_habit_flush(true);
                                }
                            }
                        }
                        pending.prediction.clear();
                        pending.prediction.settings = settings.clone();
                        pending.prediction.habits_settings = habits_settings.clone();
                    }
                }
            }
        }
    }

    pub(crate) fn notify_input_habits_cleared(&self, habits_dir: &Path) {
        let mut seen = Vec::new();
        let mut callbacks = Vec::new();
        for session in lock_ignore_poison(&self.sessions).iter() {
            let Some(prediction) = session.prediction.upgrade() else {
                continue;
            };
            if prediction.habits_root().as_deref() != Some(habits_dir) {
                continue;
            }
            let ptr = Arc::as_ptr(&prediction) as usize;
            if !seen.contains(&ptr) {
                seen.push(ptr);
                prediction.cancel_all();
                prediction.apply_external_clear_in_process();
            }
            if let Some(pending) = session.pending.upgrade() {
                let mut pending = lock_ignore_poison(&pending);
                let had_ui =
                    pending.prediction.loading.is_some() || pending.prediction.overlay.is_some();
                pending.prediction.habit_chain.discard_and_break();
                pending.prediction.clear();
                if had_ui {
                    if let Some(cb) = pending.state_callback.clone() {
                        callbacks.push(cb);
                    }
                }
            }
        }
        for cb in callbacks {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| cb()));
        }
    }

    /// Callers hold the reload barrier; acknowledge only after every live
    /// session has been rebuilt and received the same request.
    pub(super) fn apply_switch_request(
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
            ImeRuntimeSession::rebuild_engine(
                &mut inner,
                root,
                &session.pending,
                &session.prediction,
            )?;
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

    pub(super) fn apply_pending_switch_request(&self, root: &Path) -> Result<(), String> {
        let request = RimeBackend::prepare_switch_request(root)?;
        self.apply_switch_request(root, None, request.as_ref())
    }

    pub(super) fn publish_live_switches(
        &self,
        root: &Path,
        schema_root: &Path,
        state: &global_input::InputState,
    ) {
        if let Some(dirs) =
            rime::loaded_runtime().filter(|dirs| rime::schema_root_for(root, dirs) == schema_root)
        {
            schema_switch_request::publish_live_state(root, &dirs, state);
        }
    }

    /// Tear librime down when it is up for different directories, so that the
    /// caller can bring it back up for the ones it wants. Every live engine is
    /// dropped first, exactly like a reload.
    /// The caller holds the reload barrier for writing through initialization.
    pub(crate) fn shutdown_for_dir_change(
        &self,
        initialized: &mut Option<RimeDataDirs>,
        wanted: &RimeDataDirs,
        package_changed: bool,
    ) -> Result<(), String> {
        match initialized.as_ref() {
            None if !rime::is_initialized() => return Ok(()),
            Some(current) if current == wanted && !package_changed => return Ok(()),
            _ => {}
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

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
fn spare_worker_loop() {
    #[cfg(target_os = "macos")]
    {
        extern "C" {
            fn pthread_set_qos_class_self_np(class: u32, priority: i32) -> i32;
        }
        const QOS_CLASS_UTILITY: u32 = 0x11;
        unsafe { pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0) };
    }
    loop {
        let (target, epoch, should_evict_idle) = {
            let mut state = lock_ignore_poison(&SPARE_WORKER.state);
            loop {
                let now = monotonic_now_ms();
                let has_spare = lock_ignore_poison(&PROCESS_RIME.spare_backend).is_some();
                if has_spare {
                    let last = PROCESS_RIME.last_activity_ms.load(Ordering::Relaxed);
                    let timeout = PROCESS_RIME.spare_idle_timeout_ms.load(Ordering::Acquire);
                    let elapsed = now.saturating_sub(last);
                    if elapsed >= timeout {
                        break (None, state.cancel_epoch, true);
                    }
                    let wait_ms = timeout.saturating_sub(elapsed).max(1);
                    let (guard, _) = SPARE_WORKER
                        .wake
                        .wait_timeout(state, Duration::from_millis(wait_ms))
                        .unwrap_or_else(PoisonError::into_inner);
                    state = guard;
                    continue;
                }
                if let Some(fill) = state.pending_fill.clone() {
                    let last = PROCESS_RIME.last_activity_ms.load(Ordering::Relaxed);
                    let delay = PROCESS_RIME.spare_fill_delay_ms.load(Ordering::Acquire);
                    let quiet_due = last.saturating_add(delay);
                    let effective_due = fill.due_ms.max(quiet_due);
                    if now < effective_due {
                        let wait_ms = effective_due.saturating_sub(now).max(1);
                        let (guard, _) = SPARE_WORKER
                            .wake
                            .wait_timeout(state, Duration::from_millis(wait_ms))
                            .unwrap_or_else(PoisonError::into_inner);
                        state = guard;
                        continue;
                    }
                    state.pending_fill = None;
                    state.creating = true;
                    break (Some(fill), state.cancel_epoch, false);
                }
                state = SPARE_WORKER
                    .wake
                    .wait(state)
                    .unwrap_or_else(PoisonError::into_inner);
            }
        };

        if should_evict_idle {
            let _barrier = PROCESS_RIME
                .reload_barrier
                .read()
                .unwrap_or_else(PoisonError::into_inner);
            let expired = if PROCESS_RIME.is_spare_idle_expired() {
                lock_ignore_poison(&PROCESS_RIME.spare_backend).take()
            } else {
                None
            };
            drop(expired);
            continue;
        }

        if let Some(fill) = target {
            let outcome = create_spare_backend_off_key_path(&fill, epoch);
            let mut state = lock_ignore_poison(&SPARE_WORKER.state);
            state.creating = false;
            if outcome == SpareFillOutcome::RetryBusy
                && state.cancel_epoch == epoch
                && state.pending_fill.is_none()
                && PROCESS_RIME.pool_enabled.load(Ordering::Acquire)
                && PROCESS_RIME.generation.load(Ordering::SeqCst) == fill.generation
                && lock_ignore_poison(&PROCESS_RIME.spare_backend).is_none()
            {
                let retry_ms = PROCESS_RIME
                    .spare_fill_delay_ms
                    .load(Ordering::Acquire)
                    .max(10);
                state.pending_fill = Some(SpareFillTarget {
                    dirs: fill.dirs,
                    generation: fill.generation,
                    due_ms: monotonic_now_ms().saturating_add(retry_ms),
                });
            }
            SPARE_WORKER.wake.notify_all();
        }
    }
}

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
#[derive(Clone, Copy, PartialEq, Eq)]
enum SpareFillOutcome {
    Done,
    RetryBusy,
}

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
fn create_spare_backend_off_key_path(target: &SpareFillTarget, epoch: u64) -> SpareFillOutcome {
    if !PROCESS_RIME.pool_enabled.load(Ordering::Acquire)
        || PROCESS_RIME.using_libjd()
        || rime::user_config_needs_flush()
        || deployment_in_progress(&target.dirs.user)
        || !engine_choice::is_enabled(&target.dirs.user)
    {
        return SpareFillOutcome::Done;
    }
    let Some(_build) = PROCESS_RIME.build.try_acquire_background() else {
        return SpareFillOutcome::RetryBusy;
    };
    let Some(initialized) = try_lock_ignore_poison(&PROCESS_RIME.initialized) else {
        return SpareFillOutcome::RetryBusy;
    };
    if initialized.as_ref() != Some(&target.dirs) {
        return SpareFillOutcome::Done;
    }
    let Some(_barrier) = try_read_ignore_poison(&PROCESS_RIME.reload_barrier) else {
        return SpareFillOutcome::RetryBusy;
    };
    drop(initialized);
    if PROCESS_RIME.generation.load(Ordering::SeqCst) != target.generation
        || PROCESS_RIME.using_libjd()
        || !PROCESS_RIME.pool_enabled.load(Ordering::Acquire)
        || rime::user_config_needs_flush()
        || lock_ignore_poison(&SPARE_WORKER.state).cancel_epoch != epoch
    {
        return SpareFillOutcome::Done;
    }
    let schema_root = PROCESS_RIME.schema_root(&target.dirs.user);
    let config_stamp = SessionConfigStamp::read(&target.dirs.user, &schema_root);
    let Some(_rime) = rime::try_rime_api_lock() else {
        return SpareFillOutcome::RetryBusy;
    };
    let Ok(backend) = PROCESS_RIME.create_backend(&target.dirs.user) else {
        return SpareFillOutcome::Done;
    };
    let schema_id = backend.input_state().schema_id;
    let still_valid = PROCESS_RIME.generation.load(Ordering::SeqCst) == target.generation
        && PROCESS_RIME.pool_enabled.load(Ordering::Acquire)
        && !rime::user_config_needs_flush()
        && lock_ignore_poison(&SPARE_WORKER.state).cancel_epoch == epoch;
    if !still_valid {
        drop(backend);
        return SpareFillOutcome::Done;
    }
    let replaced = lock_ignore_poison(&PROCESS_RIME.spare_backend).replace(SpareBackend {
        root: target.dirs.user.clone(),
        schema_root,
        generation: target.generation,
        schema_id,
        config_stamp,
        backend,
    });
    drop(replaced);
    SpareFillOutcome::Done
}
