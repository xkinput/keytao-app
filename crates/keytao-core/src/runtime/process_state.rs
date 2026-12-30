use super::*;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::Instant;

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
    pub(super) fn drop_live_engines(&self) {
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
        if let Some(dirs) = rime::loaded_runtime().filter(|dirs| dirs.user_data_dir == schema_root)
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
