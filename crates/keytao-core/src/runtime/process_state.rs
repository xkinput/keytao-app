use super::*;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Instant, SystemTime};

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
const MAX_POOLED_BACKENDS: usize = 2;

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
    identity: (u64, u64),
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl SettingsFileStamp {
    fn read(path: &Path) -> Option<Self> {
        let meta = std::fs::symlink_metadata(path).ok()?;
        if !meta.is_file() {
            return None;
        }
        #[cfg(unix)]
        let identity = {
            use std::os::unix::fs::MetadataExt;
            (meta.dev(), meta.ino())
        };
        Some(Self {
            len: meta.len(),
            modified: meta.modified().ok(),
            #[cfg(unix)]
            identity,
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
pub(crate) struct CachedSessionConfig {
    pub(crate) root: PathBuf,
    pub(crate) schema_root: PathBuf,
    pub(crate) generation: u64,
    pub(crate) platform: ai_shortcuts::AiShortcutPlatform,
    pub(crate) settings_stamp: Option<SettingsFileStamp>,
    pub(crate) mode: english_mode::EnglishMode,
    pub(crate) switch_key: english_mode::EnglishSwitchKey,
    pub(crate) switcher_hotkey: switcher_model::SwitcherHotkey,
    pub(crate) ai_shortcuts: ai_shortcuts::AiShortcuts,
    pub(crate) schema_english: Vec<SchemaShortcut>,
    pub(crate) prediction_settings: PredictionSettings,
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
    pub(super) backend_pool: Mutex<Vec<(PathBuf, u64, Box<dyn ImeBackend>)>>,
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) warmed_generation: AtomicU64,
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
    backend_pool: Mutex::new(Vec::new()),
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    warmed_generation: AtomicU64::new(u64::MAX),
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
    pub(crate) fn clear_backend_pool(&self) {
        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        {
            let drained = std::mem::take(&mut *lock_ignore_poison(&self.backend_pool));
            drop(drained);
        }
        *lock_ignore_poison(&self.session_config_cache) = None;
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) fn take_pooled_backend(
        &self,
        root: &Path,
        generation: u64,
    ) -> Option<Box<dyn ImeBackend>> {
        if !self.pool_enabled.load(Ordering::Acquire) || rime::user_config_needs_flush() {
            return None;
        }
        let mut pool = lock_ignore_poison(&self.backend_pool);
        while let Some((pooled_root, pooled_gen, backend)) = pool.pop() {
            if pooled_root == root && pooled_gen == generation {
                self.pool_hits.fetch_add(1, Ordering::Relaxed);
                return Some(backend);
            }
        }
        None
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) fn return_pooled_backend(
        &self,
        root: PathBuf,
        generation: u64,
        backend: Box<dyn ImeBackend>,
    ) {
        if !self.pool_enabled.load(Ordering::Acquire) {
            return;
        }
        let mut pool = lock_ignore_poison(&self.backend_pool);
        pool.retain(|(pooled_root, pooled_gen, _)| *pooled_root == root && *pooled_gen == generation);
        if pool.len() < MAX_POOLED_BACKENDS {
            pool.push((root, generation, backend));
        }
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) fn pooled_backend_count(&self, root: &Path, generation: u64) -> usize {
        lock_ignore_poison(&self.backend_pool)
            .iter()
            .filter(|(pooled_root, pooled_gen, _)| pooled_root == root && *pooled_gen == generation)
            .count()
    }

    pub(crate) fn session_config(
        &self,
        root: &Path,
        schema_root: &Path,
        generation: u64,
        platform: ai_shortcuts::AiShortcutPlatform,
        engine: &dyn ImeBackend,
    ) -> CachedSessionConfig {
        let settings_stamp = SettingsFileStamp::read(&root.join(english_mode::SETTINGS_FILE));
        {
            let cache = lock_ignore_poison(&self.session_config_cache);
            if let Some(cached) = cache.as_ref() {
                if cached.root == root
                    && cached.schema_root == schema_root
                    && cached.generation == generation
                    && cached.platform == platform
                    && cached.settings_stamp == settings_stamp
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
            settings_stamp,
            mode: english_mode::read_english_mode(root),
            switch_key: english_mode::read_english_switch_key(root),
            switcher_hotkey: switcher_model::read_switcher_hotkey(root),
            ai_shortcuts: ai_shortcuts::read_ai_shortcuts_for_platform(root, platform),
            schema_english: ai_shortcuts::read_schema_english_switch_shortcuts(schema_root),
            prediction_settings: PredictionSettings::read(root),
            schemas: engine.list_schemas(),
        };
        self.session_config_loads.fetch_add(1, Ordering::Relaxed);
        *lock_ignore_poison(&self.session_config_cache) = Some(config.clone());
        config
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(crate) fn schedule_background_warm(&self, _dirs: RimeDataDirs) {
        if self.using_libjd() || !self.pool_enabled.load(Ordering::Acquire) {
            return;
        }
        let generation = self.generation.load(Ordering::SeqCst);
        if self.warmed_generation.swap(generation, Ordering::AcqRel) == generation {
            return;
        }
        let _ = std::thread::Builder::new()
            .name("keytao-warm".into())
            .spawn(move || {
                #[cfg(target_os = "macos")]
                {
                    extern "C" {
                        fn pthread_set_qos_class_self_np(class: u32, priority: i32) -> i32;
                    }
                    const QOS_CLASS_UTILITY: u32 = 0x11;
                    unsafe { pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0) };
                }
                // Pure read-only mmap + MADV_WILLNEED page-cache warming: holds
                // zero locks so UI/key threads never contend with warming.
                warm_dictionary_pages_in_staging();
            });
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

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
fn warm_dictionary_pages_in_staging() {
    let Some(dirs) = rime::loaded_runtime() else {
        return;
    };
    const MAX_WARM_FILE_BYTES: u64 = 32 * 1024 * 1024;
    const MAX_WARM_TOTAL_BYTES: u64 = 64 * 1024 * 1024;
    let Ok(entries) = std::fs::read_dir(&dirs.staging_dir) else {
        return;
    };
    let mut warmed: u64 = 0;
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if !(name.ends_with(".table.bin")
            || name.ends_with(".prism.bin")
            || name.ends_with(".reverse.bin"))
        {
            continue;
        }
        let Ok(meta) = std::fs::metadata(&path) else {
            continue;
        };
        if !meta.is_file() || meta.len() == 0 || meta.len() > MAX_WARM_FILE_BYTES {
            continue;
        }
        if warmed.saturating_add(meta.len()) > MAX_WARM_TOTAL_BYTES {
            break;
        }
        #[cfg(unix)]
        {
            use std::os::unix::io::AsRawFd;
            if let Ok(file) = std::fs::File::open(&path) {
                let len = meta.len() as usize;
                let ptr = unsafe {
                    libc::mmap(
                        std::ptr::null_mut(),
                        len,
                        libc::PROT_READ,
                        libc::MAP_SHARED,
                        file.as_raw_fd(),
                        0,
                    )
                };
                if ptr != libc::MAP_FAILED {
                    unsafe {
                        libc::madvise(ptr, len, libc::MADV_WILLNEED);
                        libc::munmap(ptr, len);
                    }
                    warmed = warmed.saturating_add(meta.len());
                }
            }
        }
        #[cfg(not(unix))]
        {
            use std::io::Read;
            if let Ok(mut file) = std::fs::File::open(&path) {
                let mut buf = [0u8; 64 * 1024];
                while let Ok(n) = file.read(&mut buf) {
                    if n == 0 {
                        break;
                    }
                }
                warmed = warmed.saturating_add(meta.len());
            }
        }
    }
}
