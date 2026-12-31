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

struct SpareWorkerState {
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pending_fill: Option<SpareFillTarget>,
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    cancel_epoch: u64,
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    creating: bool,
    memory_idle_pending: bool,
    memory_armed_at_ms: u64,
    memory_root: Option<PathBuf>,
    started: bool,
}

struct SpareSessionWorker {
    state: Mutex<SpareWorkerState>,
    wake: Condvar,
}

static SPARE_WORKER: LazyLock<SpareSessionWorker> = LazyLock::new(|| SpareSessionWorker {
    state: Mutex::new(SpareWorkerState {
        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        pending_fill: None,
        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        cancel_epoch: 0,
        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        creating: false,
        memory_idle_pending: false,
        memory_armed_at_ms: 0,
        memory_root: None,
        started: false,
    }),
    wake: Condvar::new(),
});

pub(crate) const DEFAULT_MEMORY_IDLE_MS: u64 = 2_000;
pub(crate) const DEFAULT_MEMORY_SNAPSHOT_INTERVAL_MS: u64 = 10 * 60 * 1000;

pub(crate) fn monotonic_now_ms() -> u64 {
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
    pub(crate) last_activity_ms: AtomicU64,
    pub(crate) input_activity_seq: AtomicU64,
    pub(crate) word_mutation_seq: AtomicU64,
    pub(crate) last_snapshot_mutation_seq: AtomicU64,
    pub(crate) last_snapshot_monotonic_ms: AtomicU64,
    pub(crate) memory_idle_ms: AtomicU64,
    pub(crate) memory_snapshot_interval_ms: AtomicU64,
    pub(crate) memory_timer_armed: AtomicBool,
    pub(crate) memory_timer_wakeups: AtomicU64,
    pub(crate) memory_step_lock: Mutex<()>,
    pub(crate) ime_host_active: AtomicBool,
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
    last_activity_ms: AtomicU64::new(0),
    input_activity_seq: AtomicU64::new(0),
    word_mutation_seq: AtomicU64::new(0),
    last_snapshot_mutation_seq: AtomicU64::new(0),
    last_snapshot_monotonic_ms: AtomicU64::new(0),
    memory_idle_ms: AtomicU64::new(DEFAULT_MEMORY_IDLE_MS),
    memory_snapshot_interval_ms: AtomicU64::new(DEFAULT_MEMORY_SNAPSHOT_INTERVAL_MS),
    memory_timer_armed: AtomicBool::new(false),
    memory_timer_wakeups: AtomicU64::new(0),
    memory_step_lock: Mutex::new(()),
    ime_host_active: AtomicBool::new(false),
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

    /// Record user input activity and arm the one-shot memory idle timer.
    pub(crate) fn record_input_activity(&self) {
        let now = monotonic_now_ms().max(1);
        self.last_activity_ms.store(now, Ordering::Release);
        self.input_activity_seq.fetch_add(1, Ordering::Release);
        if self.ime_host_active.load(Ordering::Relaxed)
            && !self.memory_timer_armed.load(Ordering::Acquire)
        {
            self.arm_memory_idle_timer();
        }
    }

    pub(crate) fn record_word_mutation(&self) {
        self.word_mutation_seq.fetch_add(1, Ordering::Release);
    }

    pub(crate) fn set_memory_host_root(&self, root: Option<PathBuf>) {
        self.ime_host_active
            .store(root.is_some(), Ordering::Release);
        let mut state = lock_ignore_poison(&SPARE_WORKER.state);
        state.memory_root = root;
        if state.memory_root.is_none() {
            state.memory_idle_pending = false;
            self.memory_timer_armed.store(false, Ordering::Release);
        }
    }

    pub(crate) fn arm_memory_idle_timer(&self) {
        if !self.ime_host_active.load(Ordering::Acquire) || self.using_libjd() {
            return;
        }
        let mut state = lock_ignore_poison(&SPARE_WORKER.state);
        if state.memory_root.is_none() {
            return;
        }
        self.memory_timer_armed.store(true, Ordering::Release);
        state.memory_idle_pending = true;
        state.memory_armed_at_ms = monotonic_now_ms();
        if !state.started {
            state.started = true;
            let _ = std::thread::Builder::new()
                .name("keytao-spare".into())
                .spawn(spare_worker_loop);
        }
        SPARE_WORKER.wake.notify_all();
    }

    fn is_idle_time_elapsed(&self) -> bool {
        let last = self.last_activity_ms.load(Ordering::Relaxed);
        last == 0
            || monotonic_now_ms().saturating_sub(last)
                >= self.memory_idle_ms.load(Ordering::Acquire)
    }

    fn any_session_busy_for_memory(&self, user_dir: &Path) -> bool {
        lock_ignore_poison(&self.sessions).iter().any(|session| {
            let Some(inner_arc) = session.inner.upgrade() else {
                return false;
            };
            let Some(inner) = try_lock_ignore_poison(&inner_arc) else {
                return true;
            };
            if inner.user_data_dir != user_dir {
                return false;
            }
            if inner
                .engine
                .as_deref()
                .is_some_and(ImeBackend::is_composing)
            {
                return true;
            }
            drop(inner);
            if let Some(p_arc) = session.pending.upgrade() {
                let Some(p) = try_lock_ignore_poison(&p_arc) else {
                    return true;
                };
                if p.prediction.overlay.is_some()
                    || p.prediction.loading.is_some()
                    || p.package_menu.is_some()
                {
                    return true;
                }
            }
            session
                .prediction
                .upgrade()
                .is_some_and(|pred| pred.has_active_or_queued_request())
        })
    }

    fn drop_live_engines_for_memory(&self, root: &Path) -> bool {
        self.clear_backend_pool();
        let mut dropped = false;
        let mut sessions = lock_ignore_poison(&self.sessions);
        sessions.retain(|session| {
            let Some(inner_arc) = session.inner.upgrade() else {
                return false;
            };
            let mut inner = lock_ignore_poison(&inner_arc);
            if inner.user_data_dir == root {
                if let Some(engine) = inner.engine.take() {
                    inner.carried_input_state =
                        Some(global_input::InputState::read(engine.as_ref()));
                    inner.carried_ascii_mode = Some(engine.is_ascii_mode());
                    inner.carried_english_mode =
                        Some(inner.english_mode.is_english(engine.as_ref()));
                    dropped = true;
                }
            }
            true
        });
        dropped
    }

    fn warm_up_live_engines_silently(&self, root: &Path, seq_start: u64) {
        let sessions: Vec<_> = lock_ignore_poison(&self.sessions)
            .iter()
            .filter_map(WeakRuntimeSession::upgrade)
            .filter(|s| s.dirs.user == root)
            .collect();
        for session in sessions {
            if self.input_activity_seq.load(Ordering::Acquire) != seq_start
                || deployment_in_progress(root)
            {
                break;
            }
            let Some(_build) = self.build.try_acquire_background() else {
                break;
            };
            let Some(initialized) = try_lock_ignore_poison(&self.initialized) else {
                break;
            };
            if initialized.as_ref().is_none_or(|d| d.user != root) {
                break;
            }
            let barrier = self
                .reload_barrier
                .read()
                .unwrap_or_else(PoisonError::into_inner);
            drop(initialized);
            let mut inner = lock_ignore_poison(&session.inner);
            if inner.engine.is_none() {
                let _rime = rime::rime_api_lock();
                let _ = ImeRuntimeSession::rebuild_engine(
                    &mut inner,
                    root,
                    &session.pending,
                    &session.prediction,
                );
            }
            drop(inner);
            drop(barrier);
        }
    }

    fn any_session_composing(&self, user_dir: &Path) -> bool {
        lock_ignore_poison(&self.sessions).iter().any(|session| {
            let Some(inner_arc) = session.inner.upgrade() else {
                return false;
            };
            let Some(inner) = try_lock_ignore_poison(&inner_arc) else {
                return true;
            };
            inner.user_data_dir == user_dir
                && inner
                    .engine
                    .as_deref()
                    .is_some_and(ImeBackend::is_composing)
        })
    }

    fn needs_memory_snapshot(&self, root: &Path, runtime_key: &str, runtime_root: &Path) -> bool {
        if !memory_mailbox::is_enabled(root) || memory_mailbox::clear_exists(root) {
            return false;
        }
        let Some(snap_mtime) = memory_mailbox::snapshot_mtime(root, runtime_key) else {
            return memory_mailbox::has_any_userdb_dir(runtime_root);
        };
        let mutated_in_process = self.word_mutation_seq.load(Ordering::Acquire)
            != self.last_snapshot_mutation_seq.load(Ordering::Acquire);
        let interval = self.memory_snapshot_interval_ms.load(Ordering::Acquire);
        let interval_elapsed = |last_mono: u64| {
            if interval == 0 {
                return true;
            }
            if last_mono != 0 {
                return monotonic_now_ms().saturating_sub(last_mono) >= interval;
            }
            SystemTime::now()
                .duration_since(snap_mtime)
                .map_or(true, |age| age.as_millis() as u64 >= interval)
        };
        if mutated_in_process {
            return interval_elapsed(self.last_snapshot_monotonic_ms.load(Ordering::Acquire));
        }
        // Fresh process (no in-process mutations or snapshots yet): snapshot when
        // actual userdb data files are newer than the existing snapshot (after the
        // usual interval), without triggering on LevelDB open/close bookkeeping.
        if self.last_snapshot_monotonic_ms.load(Ordering::Acquire) == 0 {
            let Some(data_mtime) = memory_mailbox::newest_userdb_data_mtime(runtime_root) else {
                return false;
            };
            if data_mtime > snap_mtime && interval_elapsed(0) {
                return true;
            }
        }
        false
    }

    pub(crate) fn memory_prepare_before_start(&self, root: &Path, runtime: &RuntimeDirs) {
        if !self.ime_host_active.load(Ordering::Acquire)
            || deployment_in_progress(root)
            || !memory_mailbox::is_writable(root)
        {
            return;
        }
        if memory_mailbox::clear_exists(root) {
            self.execute_mailbox_clear(root, runtime.user_data_dir.as_path());
        } else if memory_mailbox::has_pending_clear_dirs(root) {
            self.retry_pending_clear_dirs(root);
        }
    }

    fn clear_active_runtime_dir_locked(&self, root: &Path, runtime_root: &Path) -> bool {
        if memory_mailbox::any_userdb_locked_by_other_process(runtime_root)
            || rime::clear_userdbs_in_dir(runtime_root).is_err()
        {
            return false;
        }
        rime::clear_user_dictionary_cache_entries(runtime_root);
        memory_mailbox::empty_all_mailboxes(root);
        self.last_snapshot_mutation_seq.store(
            self.word_mutation_seq.load(Ordering::Acquire),
            Ordering::Release,
        );
        true
    }

    fn execute_mailbox_clear(&self, root: &Path, runtime_root: &Path) {
        let Some(token) = memory_mailbox::read_clear_token(root) else {
            return;
        };
        if !self.clear_active_runtime_dir_locked(root, runtime_root) {
            return;
        }
        memory_mailbox::clear_migration_backup_userdbs(root);

        let mut remaining = Vec::new();
        let mut candidates = memory_mailbox::discover_all_runtime_dirs(root, runtime_root);
        for prev in memory_mailbox::read_pending_clear_dirs(root) {
            if !candidates.contains(&prev) {
                candidates.push(prev);
            }
        }
        for dir in candidates {
            if dir == runtime_root {
                continue;
            }
            if matches!(
                std::fs::symlink_metadata(&dir),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound
            ) {
                continue;
            }
            if memory_mailbox::any_userdb_locked_by_other_process(&dir)
                || rime::clear_userdbs_in_dir(&dir).is_err()
            {
                remaining.push(dir);
            }
        }
        let _ = memory_mailbox::write_pending_clear_dirs(root, &remaining);
        memory_mailbox::remove_clear_if_matches(root, &token);
    }

    /// Retry clearing runtime directories that could not be cleared during an
    /// earlier clear (used before startup when no engines are live yet).
    fn retry_pending_clear_dirs(&self, root: &Path) {
        let pending = memory_mailbox::read_pending_clear_dirs(root);
        if pending.is_empty() {
            return;
        }
        let mut remaining = Vec::new();
        for dir in pending {
            if matches!(
                std::fs::symlink_metadata(&dir),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound
            ) {
                continue;
            }
            if memory_mailbox::any_userdb_locked_by_other_process(&dir)
                || rime::clear_userdbs_in_dir(&dir).is_err()
            {
                remaining.push(dir);
            }
        }
        let _ = memory_mailbox::write_pending_clear_dirs(root, &remaining);
    }

    /// Execute a waiting mailbox clear right away (called at focus/keyboard appear
    /// and before a key that arrives while nothing is being composed).
    pub(crate) fn execute_pending_clear_now(&self, root: &Path, warm_up: bool) {
        if !self.ime_host_active.load(Ordering::Acquire)
            || self.using_libjd()
            || !memory_mailbox::clear_exists(root)
            || deployment_in_progress(root)
        {
            return;
        }
        let _step_guard = lock_ignore_poison(&self.memory_step_lock);
        if !self.ime_host_active.load(Ordering::Acquire)
            || self.using_libjd()
            || deployment_in_progress(root)
            || !memory_mailbox::clear_exists(root)
            || !memory_mailbox::is_writable(root)
        {
            return;
        }
        let seq_start = self.input_activity_seq.load(Ordering::Acquire);
        let dropped_any = {
            let Some(_build) = self.build.acquire() else {
                return;
            };
            let initialized = lock_ignore_poison(&self.initialized);
            if initialized.as_ref().is_none_or(|d| d.user != root) {
                return;
            }
            let _barrier = self
                .reload_barrier
                .write()
                .unwrap_or_else(PoisonError::into_inner);
            if deployment_in_progress(root)
                || !memory_mailbox::clear_exists(root)
                || self.any_session_composing(root)
            {
                return;
            }
            let Some(loaded) = rime::loaded_runtime() else {
                return;
            };
            rime::flush_last_commit_session();
            let dropped = self.drop_live_engines_for_memory(root);
            self.execute_mailbox_clear(root, &loaded.user_data_dir);
            dropped
        };
        if warm_up && dropped_any {
            self.warm_up_live_engines_silently(root, seq_start);
        }
    }

    fn run_memory_idle_step_from_timer(&self) {
        let root = { lock_ignore_poison(&SPARE_WORKER.state).memory_root.clone() };
        if let Some(root) = root {
            self.memory_idle_step(&root);
        }
    }

    fn run_locked_memory_step<R>(
        &self,
        root: &Path,
        seq_start: u64,
        dropped_any: &mut bool,
        action: impl FnOnce() -> R,
    ) -> Option<R> {
        let _build = self.build.try_acquire_background()?;
        let initialized = try_lock_ignore_poison(&self.initialized)?;
        if initialized.as_ref().is_none_or(|d| d.user != root) {
            return None;
        }
        let _barrier = self.reload_barrier.try_write().ok()?;
        if deployment_in_progress(root)
            || self.input_activity_seq.load(Ordering::Acquire) != seq_start
            || !self.is_idle_time_elapsed()
            || self.any_session_busy_for_memory(root)
        {
            return None;
        }
        rime::flush_last_commit_session();
        *dropped_any |= self.drop_live_engines_for_memory(root);
        Some(action())
    }

    /// Single core mailbox worker: clear -> take in (part by part) -> snapshot -> warm up.
    pub(crate) fn memory_idle_step(&self, root: &Path) {
        let ready = || {
            self.ime_host_active.load(Ordering::Acquire)
                && !self.using_libjd()
                && !deployment_in_progress(root)
                && self.is_idle_time_elapsed()
        };
        if !ready() {
            return;
        }
        let _step_guard = lock_ignore_poison(&self.memory_step_lock);
        if !ready() {
            return;
        }
        let Some(loaded) = rime::loaded_runtime() else {
            return;
        };
        let runtime_key =
            memory_mailbox::runtime_key_for_active(loaded.active_package_key.as_deref()).to_owned();
        let runtime_root = loaded.user_data_dir;

        let has_clear = memory_mailbox::clear_exists(root);
        let has_pending_dirs = memory_mailbox::has_pending_clear_dirs(root);
        if (!has_clear
            && !has_pending_dirs
            && !memory_mailbox::has_import_parts(root, &runtime_key)
            && !self.needs_memory_snapshot(root, &runtime_key, &runtime_root))
            || !memory_mailbox::is_writable(root)
        {
            return;
        }

        let seq_start = self.input_activity_seq.load(Ordering::Acquire);
        let mut dropped_any = false;

        // 1. Clear
        if has_clear
            && self
                .run_locked_memory_step(root, seq_start, &mut dropped_any, || {
                    self.execute_mailbox_clear(root, &runtime_root);
                })
                .is_none()
        {
            return;
        }

        // 1b. Retry any runtime folders left over from an earlier clear.
        if memory_mailbox::has_pending_clear_dirs(root) {
            let pending = memory_mailbox::read_pending_clear_dirs(root);
            let mut remaining = Vec::new();
            for dir in pending {
                if matches!(
                    std::fs::symlink_metadata(&dir),
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound
                ) {
                    continue;
                }
                if dir == runtime_root {
                    let cleared = self
                        .run_locked_memory_step(root, seq_start, &mut dropped_any, || {
                            self.clear_active_runtime_dir_locked(root, &runtime_root)
                        })
                        .unwrap_or(false);
                    if !cleared {
                        remaining.push(dir);
                    }
                } else if memory_mailbox::any_userdb_locked_by_other_process(&dir)
                    || rime::clear_userdbs_in_dir(&dir).is_err()
                {
                    remaining.push(dir);
                }
            }
            let _ = memory_mailbox::write_pending_clear_dirs(root, &remaining);
        }

        // 2. Take in (part after part, releasing locks and checking for keys before each one)
        if !memory_mailbox::clear_exists(root) {
            let active_dicts = rime::active_package_user_dictionaries(&runtime_root);
            while let Some(part) = memory_mailbox::list_import_parts(root, &runtime_key)
                .into_iter()
                .next()
            {
                if memory_mailbox::clear_exists(root) {
                    break;
                }
                let keep = self.run_locked_memory_step(root, seq_start, &mut dropped_any, || {
                    if memory_mailbox::clear_exists(root)
                        || memory_mailbox::any_userdb_locked_by_other_process(&runtime_root)
                    {
                        return false;
                    }
                    match rime::import_user_dict_part_in_ime(&runtime_root, &part, &active_dicts) {
                        Ok(()) => {
                            let _ = std::fs::remove_file(&part);
                            memory_mailbox::clear_part_failure(root, &runtime_key, &part);
                            self.record_word_mutation();
                            true
                        }
                        Err(_) if !part.exists() => false,
                        Err(_) => {
                            !memory_mailbox::any_userdb_locked_by_other_process(&runtime_root)
                                && memory_mailbox::record_part_failure(root, &runtime_key, &part)
                                    .unwrap_or(false)
                        }
                    }
                });
                if keep != Some(true) {
                    break;
                }
            }
        }

        // 3. Snapshot
        let mut snapshot_mut_seq = None;
        if self.needs_memory_snapshot(root, &runtime_key, &runtime_root) {
            let _ = self.run_locked_memory_step(root, seq_start, &mut dropped_any, || {
                if !self.needs_memory_snapshot(root, &runtime_key, &runtime_root)
                    || memory_mailbox::any_userdb_locked_by_other_process(&runtime_root)
                {
                    return;
                }
                let mut_seq = self.word_mutation_seq.load(Ordering::Acquire);
                let count = rime::cached_user_dictionary_word_count(&runtime_root);
                if memory_mailbox::write_snapshot(root, &runtime_key, &runtime_root, count).is_ok()
                {
                    self.last_snapshot_mutation_seq
                        .store(mut_seq, Ordering::Release);
                    self.last_snapshot_monotonic_ms
                        .store(monotonic_now_ms().max(1), Ordering::Release);
                    snapshot_mut_seq = Some(mut_seq);
                }
            });
        }

        // 4. Warm up live sessions silently (same schema, options, ascii_mode, generation).
        if dropped_any {
            self.warm_up_live_engines_silently(root, seq_start);
        }
        // If reopening LevelDB during warm-up compacted its pre-snapshot WAL into an
        // `.ldb` with no new word mutations, align snapshot `.meta` mtime past it so
        // the next process restart does not take a redundant snapshot.
        if let Some(mut_seq) = snapshot_mut_seq {
            if self.word_mutation_seq.load(Ordering::Acquire) == mut_seq {
                if let (Some(data_mtime), Some(snap_mtime)) = (
                    memory_mailbox::newest_userdb_data_mtime(&runtime_root),
                    memory_mailbox::snapshot_mtime(root, &runtime_key),
                ) {
                    if data_mtime > snap_mtime {
                        memory_mailbox::advance_snapshot_meta_mtime(
                            root,
                            &runtime_key,
                            data_mtime,
                        );
                    }
                }
            }
        }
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

    pub(crate) fn drop_live_engines(&self) {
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

enum WorkerAction {
    MemoryIdle,
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    EvictSpare,
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    FillSpare(SpareFillTarget, u64),
}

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
        let action = {
            let mut state = lock_ignore_poison(&SPARE_WORKER.state);
            loop {
                let now = monotonic_now_ms();
                let last = PROCESS_RIME.last_activity_ms.load(Ordering::Relaxed);
                let mut next_wait_ms: Option<u64> = None;

                if state.memory_idle_pending {
                    let idle_ms = PROCESS_RIME.memory_idle_ms.load(Ordering::Acquire);
                    let due = last.max(state.memory_armed_at_ms).saturating_add(idle_ms);
                    if now >= due {
                        state.memory_idle_pending = false;
                        PROCESS_RIME
                            .memory_timer_armed
                            .store(false, Ordering::Release);
                        break WorkerAction::MemoryIdle;
                    }
                    let wait = due.saturating_sub(now).max(1);
                    next_wait_ms = Some(next_wait_ms.map_or(wait, |w| w.min(wait)));
                }

                #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
                {
                    let has_spare = lock_ignore_poison(&PROCESS_RIME.spare_backend).is_some();
                    if has_spare {
                        let timeout = PROCESS_RIME.spare_idle_timeout_ms.load(Ordering::Acquire);
                        let elapsed = now.saturating_sub(last);
                        if elapsed >= timeout {
                            break WorkerAction::EvictSpare;
                        }
                        let wait = timeout.saturating_sub(elapsed).max(1);
                        next_wait_ms = Some(next_wait_ms.map_or(wait, |w| w.min(wait)));
                    } else if let Some(fill) = state.pending_fill.clone() {
                        let delay = PROCESS_RIME.spare_fill_delay_ms.load(Ordering::Acquire);
                        let effective_due = fill.due_ms.max(last.saturating_add(delay));
                        if now >= effective_due {
                            state.pending_fill = None;
                            state.creating = true;
                            break WorkerAction::FillSpare(fill, state.cancel_epoch);
                        }
                        let wait = effective_due.saturating_sub(now).max(1);
                        next_wait_ms = Some(next_wait_ms.map_or(wait, |w| w.min(wait)));
                    }
                }

                state = match next_wait_ms {
                    Some(wait_ms) => {
                        let (guard, _) = SPARE_WORKER
                            .wake
                            .wait_timeout(state, Duration::from_millis(wait_ms))
                            .unwrap_or_else(PoisonError::into_inner);
                        guard
                    }
                    None => SPARE_WORKER
                        .wake
                        .wait(state)
                        .unwrap_or_else(PoisonError::into_inner),
                };
            }
        };

        match action {
            WorkerAction::MemoryIdle => {
                PROCESS_RIME
                    .memory_timer_wakeups
                    .fetch_add(1, Ordering::Relaxed);
                PROCESS_RIME.run_memory_idle_step_from_timer();
            }
            #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
            WorkerAction::EvictSpare => {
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
            }
            #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
            WorkerAction::FillSpare(fill, epoch) => {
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
