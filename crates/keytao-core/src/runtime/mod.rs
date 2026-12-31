use super::*;
use crate::runtime_log::Level;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU8, Ordering};
use std::sync::{Arc, Mutex, PoisonError, Weak};
use std::time::Instant;

pub fn record_external_input_activity() {
    PROCESS_RIME.record_input_activity();
}

mod process_state;
mod session;

pub(crate) use process_state::*;

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Clone)]
pub struct ImeRuntime(pub(crate) Arc<ImeRuntimeState>);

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
    pub(crate) dirs: RimeDataDirs,
    pub(crate) inner: Arc<Mutex<ImeRuntimeSessionInner>>,
    pub(crate) policy: Arc<SessionInputPolicy>,
    pub(crate) context_ascii_mode: Arc<AtomicU8>,
    pub(crate) voice_available: Arc<AtomicBool>,
    pub(crate) pending: Arc<Mutex<PendingRuntimeInput>>,
    pub(crate) prediction: Arc<prediction::PredictionRuntime>,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Default)]
pub(crate) struct PendingRuntimeInput {
    pub(crate) state_callback: Option<Arc<dyn Fn() + Send + Sync>>,
    package_menu: Option<switcher_model::Menu>,
    armed_modifier_tap: Option<(u32, Instant)>,
    pub(crate) prediction: prediction::Context,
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
    selection_explicit: bool,
    skip_composing_request: bool,
    navigated_native_candidates: bool,
    bytes: usize,
    raw: Vec<std::ops::Range<usize>>,
    edited_at: Option<usize>,
    deleted: bool,
    break_habit_chain: bool,
    space: bool,
    had_space_press: bool,
    had_tab_press: bool,
    had_enter_press: bool,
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

    fn record_segments(&self, text: &str) -> Vec<(usize, usize)> {
        let mut start = self.edited_at.unwrap_or(0);
        let mut segments = Vec::new();
        for raw in &self.raw {
            if raw.end <= start {
                continue;
            }
            if start < raw.start {
                segments.push((start, raw.start));
            }
            start = raw.end;
        }
        if start < text.len() {
            segments.push((start, text.len()));
        }
        segments
    }

    fn record(&self, context: &mut prediction::Context, text: &str) -> bool {
        let segments = self.record_segments(text);
        for &(start, end) in &segments {
            context.record(&text[start..end]);
        }
        !segments.is_empty()
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) struct WeakRuntimeSession {
    dirs: RimeDataDirs,
    pub(crate) inner: Weak<Mutex<ImeRuntimeSessionInner>>,
    policy: Weak<SessionInputPolicy>,
    context_ascii_mode: Weak<AtomicU8>,
    voice_available: Weak<AtomicBool>,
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
            voice_available: self.voice_available.upgrade()?,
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
pub(crate) struct ImeRuntimeState {
    user_data_dir: Option<PathBuf>,
    shared_data_dir: Option<String>,
    pub(crate) ime_host: bool,
    pub(crate) ai_shortcut_platform: ai_shortcuts::AiShortcutPlatform,
    pub(crate) prediction: Arc<prediction::PredictionRuntime>,
    #[cfg(windows)]
    pub(crate) libjd_server: bool,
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
pub(crate) struct RimeDataDirs {
    pub(crate) user: PathBuf,
    pub(crate) shared: String,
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
/// Notify any live in-process runtimes/sessions using `habits_dir` that habits
/// were cleared on disk so held-back pairs and overlays are immediately dropped.
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub fn notify_input_habits_cleared(habits_dir: &Path) {
    PROCESS_RIME.notify_input_habits_cleared(habits_dir);
}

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
    ImeRuntime::start_live_runtime(&mut initialized, &dirs, &runtime, changed, |chosen| {
        rime::reinitialize_resolved_runtime(&dirs.user, chosen)
    })
    .map(|_| ())
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[doc(hidden)]
pub fn with_rime_finalized(action: impl FnOnce() -> Result<(), String>) -> Result<(), String> {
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
pub(crate) struct ImeRuntimeSessionInner {
    pub(crate) user_data_dir: PathBuf,
    pub(crate) ime_host: bool,
    pub(crate) ai_shortcut_platform: ai_shortcuts::AiShortcutPlatform,
    #[cfg(windows)]
    pub(crate) libjd_server: bool,
    /// `None` after teardown. Pending switch requests rebuild all live engines
    /// before acknowledgment; other reloads rebuild lazily on the next access.
    pub(crate) engine: Option<Box<dyn ImeBackend>>,
    pub(crate) usable: Option<Arc<()>>,
    pub(crate) generation: u64,
    /// ascii_mode of the engine that was dropped, restored on the rebuilt one.
    pub(crate) carried_input_state: Option<global_input::InputState>,
    pub(crate) carried_ascii_mode: Option<bool>,
    pub(crate) carried_english_mode: Option<bool>,
    pub(crate) english_mode: english_mode::EnglishModeController,
    #[cfg(any(target_os = "android", target_os = "ios"))]
    pending_schema_id: Option<String>,
    pub(crate) applied_input_version: u64,
    pub(crate) last_input_state: Option<global_input::InputState>,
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
        let habits_root = user_data_dir.clone().or_else(default_user_data_dir);
        let habits_enabled = habits_root
            .as_deref()
            .is_none_or(|root| input_habits::InputHabitsSettings::read(root).enabled);
        Self(Arc::new(ImeRuntimeState {
            user_data_dir,
            shared_data_dir,
            ime_host: false,
            ai_shortcut_platform: ai_shortcuts::AiShortcutPlatform::current(),
            prediction: Arc::new(prediction::PredictionRuntime::for_root(
                habits_root,
                habits_enabled,
            )),
            #[cfg(windows)]
            libjd_server: false,
        }))
    }

    pub fn with_habits_dir(self, dir: impl Into<PathBuf>) -> Self {
        self.set_habits_dir(Some(dir.into()));
        self
    }

    /// Override the folder storing `.keytao-input-habits` (Small 6). Passing
    /// `None` reverts to the runtime's user data directory.
    pub fn set_habits_dir(&self, dir: Option<PathBuf>) {
        let resolved = dir
            .or_else(|| self.0.user_data_dir.clone())
            .or_else(default_user_data_dir);
        if let Some(root) = resolved {
            self.0.prediction.set_habits_root(root);
        }
    }

    pub fn set_prediction_provider(&self, provider: Option<Arc<dyn PredictionProvider>>) {
        self.0.prediction.set_provider(provider);
        self.clear_prediction_context();
    }

    pub fn input_habits_count(&self) -> usize {
        self.0.prediction.habits_pair_count()
    }

    pub fn memory_reminder_step(&self) -> Option<u32> {
        let root = self.0.user_data_dir.clone().or_else(default_user_data_dir)?;
        let live_habits = self.input_habits_count().min(u32::MAX as usize) as u32;
        memory_notice::keyboard_reminder_step(&root, live_habits)
    }

    pub fn mark_memory_reminder_shown(&self, step: u32) -> bool {
        let Some(root) = self.0.user_data_dir.clone().or_else(default_user_data_dir) else {
            return false;
        };
        memory_notice::mark_keyboard_reminder_shown(&root, step)
    }

    /// Compare the in-memory habit store with the file on disk (off the key path)
    /// and carry out any waiting learned-word clear at focus/keyboard appear.
    pub fn sync_input_habits(&self) {
        if self.0.prediction.sync_habits_now() {
            self.discard_all_sessions_after_clear();
        }
        if let Some(root) = self.0.user_data_dir.clone().or_else(default_user_data_dir) {
            PROCESS_RIME.execute_pending_clear_now(&root, true);
        }
    }

    /// Forget every learned pair — both stored and held-back across all live
    /// sessions and on disk (M4).
    pub fn clear_input_habits(&self) -> Result<(), String> {
        self.0.prediction.cancel_all();
        let callbacks = self.discard_all_sessions_after_clear();
        self.0.prediction.clear_habits()?;
        for callback in callbacks {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback()));
        }
        Ok(())
    }

    fn discard_all_sessions_after_clear(&self) -> Vec<Arc<dyn Fn() + Send + Sync>> {
        let target_root = self.0.prediction.habits_root();
        let mut callbacks = Vec::new();
        for session in lock_ignore_poison(&PROCESS_RIME.sessions).iter() {
            let same_runtime = session.prediction.as_ptr() == Arc::as_ptr(&self.0.prediction);
            let same_root = target_root.is_some()
                && session
                    .prediction
                    .upgrade()
                    .and_then(|p| p.habits_root())
                    == target_root;
            if same_runtime || same_root {
                if let Some(pending) = session.pending.upgrade() {
                    let mut pending = lock_ignore_poison(&pending);
                    let had_ui = pending.prediction.has_visible_ui();
                    pending.prediction.habit_chain.discard_and_break();
                    pending.prediction.clear();
                    if had_ui {
                        if let Some(callback) = pending.state_callback.clone() {
                            callbacks.push(callback);
                        }
                    }
                }
            }
        }
        callbacks
    }

    pub fn flush_input_habits(&self) {
        for session in lock_ignore_poison(&PROCESS_RIME.sessions).iter() {
            if session.prediction.as_ptr() == Arc::as_ptr(&self.0.prediction) {
                if let Some(pending) = session.pending.upgrade() {
                    let finalized = lock_ignore_poison(&pending)
                        .prediction
                        .habit_chain
                        .take_pending();
                    if let Some(pair) = finalized {
                        self.0.prediction.learn_pending_habit(pair);
                    }
                }
            }
        }
        self.0.prediction.flush_habits_now();
    }

    pub fn clear_prediction_context(&self) {
        // R2: Zero disk I/O here (also called from key-press paths on macOS/iOS).
        // Finalized pairs flush asynchronously on the background worker.
        self.0.prediction.cancel_all();
        let mut callbacks = Vec::new();
        let mut finalized_pairs = Vec::new();
        let mut dismissed_ui = false;
        for session in lock_ignore_poison(&PROCESS_RIME.sessions).iter() {
            if session.prediction.as_ptr() == Arc::as_ptr(&self.0.prediction) {
                if let Some(pending) = session.pending.upgrade() {
                    let mut pending = lock_ignore_poison(&pending);
                    let had_ui = pending.prediction.has_visible_ui();
                    if let Some(pair) = pending.prediction.habit_chain.finalize_and_break() {
                        finalized_pairs.push(pair);
                    }
                    pending.prediction.clear();
                    if had_ui {
                        dismissed_ui = true;
                        if let Some(callback) = pending.state_callback.clone() {
                            callbacks.push(callback);
                        }
                    }
                }
            }
        }
        if dismissed_ui {
            PROCESS_RIME.arm_memory_idle_timer();
        }
        let had_pairs = !finalized_pairs.is_empty();
        for pair in finalized_pairs {
            self.0.prediction.learn_pending_habit(pair);
        }
        if had_pairs {
            self.0.prediction.schedule_habit_flush(true);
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

    pub fn with_ai_shortcut_platform(
        mut self,
        platform: ai_shortcuts::AiShortcutPlatform,
    ) -> Self {
        Arc::make_mut(&mut self.0).ai_shortcut_platform = platform;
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
        if !PROCESS_RIME.using_libjd()
            && rime::loaded_runtime()
                .and_then(|loaded| loaded.active_package_key)
                .as_deref()
                != Some(key)
        {
            return Err(PACKAGE_SWITCH_PENDING.into());
        }
        let matched = PROCESS_RIME.using_libjd()
            || RuntimeDirs::isolated_user_data_dir(&dirs.user, key)
                .is_some_and(|dir| rime::loaded_runtime().is_some_and(|l| l.user_data_dir == dir));
        *applied = matched
            .then_some(signature)
            .flatten()
            .map(|s| (dirs.user, s, self.generation()));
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

    /// Run the mailbox idle step directly (for tests; production runs from the
    /// core one-shot timer and at engine start). The timer shares one worker with the
    /// spare session, so end that work first: from here both could want the build lock.
    pub fn memory_idle_step(&self) {
        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        self.release_spare_session();
        if let Ok(dirs) = self.data_dirs() {
            PROCESS_RIME.memory_idle_step(&dirs.user);
        }
    }

    #[doc(hidden)]
    pub fn set_memory_idle_ms(&self, ms: u64) {
        PROCESS_RIME.memory_idle_ms.store(ms, Ordering::Release);
    }

    #[doc(hidden)]
    pub fn set_memory_snapshot_interval_ms(&self, ms: u64) {
        PROCESS_RIME
            .memory_snapshot_interval_ms
            .store(ms, Ordering::Release);
    }

    #[doc(hidden)]
    pub fn memory_timer_wakeups() -> u64 {
        PROCESS_RIME.memory_timer_wakeups.load(Ordering::Relaxed)
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    fn apply_pending_user_data_sync(
        &self,
        root: &Path,
        runtime_root: &Path,
    ) -> Result<bool, String> {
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
        PROCESS_RIME.set_memory_host_root(None);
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

    fn stop_live_runtime(
        initialized: &mut Option<RimeDataDirs>,
        dirs: &RimeDataDirs,
        package_changed: bool,
    ) -> Result<(), String> {
        if package_changed || initialized.as_ref() != Some(dirs) {
            PROCESS_RIME.shutdown_for_dir_change(initialized, dirs, package_changed)?;
        } else if initialized.is_some() || rime::is_initialized() || PROCESS_RIME.using_libjd() {
            PROCESS_RIME.drop_live_engines();
            *initialized = None;
            PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
            PROCESS_RIME.finalize_backend()?;
        }
        Ok(())
    }

    /// Single entry point for starting librime on a live runtime:
    /// finalize -> move sibling learned data -> choose runtime folders -> clear the
    /// input memory if the App asked for it -> start librime.
    pub(crate) fn start_live_runtime(
        initialized: &mut Option<RimeDataDirs>,
        dirs: &RimeDataDirs,
        runtime: &RuntimeDirs,
        package_changed: bool,
        mut start: impl FnMut(&RuntimeDirs) -> Result<(), String>,
    ) -> Result<RuntimeDirs, String> {
        Self::stop_live_runtime(initialized, dirs, package_changed)?;
        let fallback = match isolated_deploy::reconcile_sibling_learned_data(&dirs.user, runtime) {
            Ok(()) => None,
            Err(error) => {
                crate::rt_log!(
                    Level::Info,
                    "rime",
                    "sibling_learned_move_deferred",
                    severity = "warn",
                    msg = &error
                );
                let target_has_db =
                    isolated_deploy::collect_learned_runtime_entries(&runtime.user_data_dir)
                        .is_ok_and(|es| {
                            es.iter().any(|r| {
                                r.file_name()
                                    .and_then(|n| n.to_str())
                                    .is_some_and(isolated_deploy::is_learned_db_name)
                            })
                        });
                (!target_has_db)
                    .then(|| {
                        isolated_deploy::sibling_key_for(
                            runtime.active_package_key.as_deref().unwrap_or_default(),
                        )
                    })
                    .flatten()
                    .and_then(|sib_key| {
                        let sib_dir = RuntimeDirs::isolated_user_data_dir(&dirs.user, sib_key)?;
                        std::fs::symlink_metadata(&sib_dir)
                            .is_ok_and(|m| m.is_dir() && !m.file_type().is_symlink())
                            .then(|| {
                                match RuntimeDirs::for_package(
                                    &dirs.user,
                                    Path::new(&dirs.shared),
                                    sib_key,
                                ) {
                                    Some(sib)
                                        if !resolved_schema_install_state(runtime).deployed
                                            && resolved_schema_install_state(&sib).deployed =>
                                    {
                                        RuntimeDirs {
                                            active_package_key: runtime.active_package_key.clone(),
                                            ..sib
                                        }
                                    }
                                    _ => RuntimeDirs {
                                        user_data_dir: sib_dir,
                                        ..runtime.clone()
                                    },
                                }
                            })
                    })
            }
        };
        PROCESS_RIME.memory_prepare_before_start(&dirs.user, fallback.as_ref().unwrap_or(runtime));
        if let Some(chosen) = fallback {
            match start(&chosen) {
                Ok(()) => {
                    *initialized = Some(dirs.clone());
                    PROCESS_RIME.arm_memory_idle_timer();
                    return Ok(chosen);
                }
                Err(error) => crate::rt_log!(
                    Level::Info,
                    "rime",
                    "sibling_fallback_failed",
                    severity = "warn",
                    msg = &error
                ),
            }
            let _ = PROCESS_RIME.finalize_backend();
        }
        start(runtime)?;
        *initialized = Some(dirs.clone());
        PROCESS_RIME.arm_memory_idle_timer();
        Ok(runtime.clone())
    }

    /// Deploy the active package, then start librime on the folders that hold
    /// its learned words. Only another package resets the input state.
    fn deploy_and_start_live(
        initialized: &mut Option<RimeDataDirs>,
        dirs: &RimeDataDirs,
        runtime: &RuntimeDirs,
    ) -> Result<RuntimeDirs, String> {
        let changed = PROCESS_RIME.using_libjd() || rime::loaded_package_changed(runtime);
        Self::stop_live_runtime(initialized, dirs, changed)?;
        deploy(
            dirs.user.to_string_lossy().into_owned(),
            dirs.shared.clone(),
        )?;
        *initialized = Some(dirs.clone());
        Self::start_live_runtime(initialized, dirs, runtime, false, |chosen| {
            rime::reinitialize_resolved_runtime(&dirs.user, chosen)
        })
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
            if initialized.as_ref() == Some(&dirs)
                && !changed
                && rime::loaded_user_dir_matches(&runtime)
            {
                return Ok(());
            }

            let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
            if deployment_in_progress(&dirs.user)
                && !deployment_state::failed_deployment_owned_by_process(&dirs.user)
            {
                return Err("Rime deployment is busy".into());
            }
            PROCESS_RIME.set_memory_host_root(self.0.ime_host.then(|| dirs.user.clone()));
            Self::deploy_and_start_live(&mut initialized, &dirs, &runtime)?;
            deployed = true;
            drop(_barrier);
            drop(initialized);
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
            if initialized.as_ref() == Some(&dirs)
                && !changed
                && rime::loaded_user_dir_matches(&runtime)
            {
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
            if windows_rime_build_repair_required(&dirs.user) {
                return Err(
                    "Windows RIME build repair is pending; open the KeyTao app to finish it".into(),
                );
            }

            let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
            PROCESS_RIME.set_memory_host_root(self.0.ime_host.then(|| dirs.user.clone()));
            Self::start_live_runtime(&mut initialized, &dirs, &runtime, changed, |chosen| {
                #[cfg(target_os = "windows")]
                patch_windows_lua_compatibility(&chosen.user_data_dir)?;
                rime::setup_resolved_runtime(&dirs.user, chosen, DeployProcess::InProcess)
            })?;
            drop(_barrier);
            drop(initialized);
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
                applied
                    .as_ref()
                    .is_none_or(|(root, signature, generation)| {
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
        if applied
            .as_ref()
            .is_some_and(|(root, signature, generation)| {
                *generation == self.generation()
                    && self.data_dirs().is_ok_and(|dirs| dirs.user == *root)
                    && ReloadStamp::current_signature(root).as_deref() == Some(signature.as_str())
            })
        {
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
            let package_changed =
                PROCESS_RIME.using_libjd() || rime::loaded_package_changed(&runtime);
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
                if schema_stamp
                    || (request.schema_id.is_some()
                        && schema_switch_request::pending_for_process(&schema_root)?.is_some())
                {
                    self.apply_pending_switch_request(&dirs.user)?;
                    return Ok(request.schema_id.is_some());
                }
            }
            PROCESS_RIME.set_memory_host_root(self.0.ime_host.then(|| dirs.user.clone()));
            let result = Self::start_live_runtime(
                &mut initialized,
                &dirs,
                &runtime,
                package_changed,
                |chosen| rime::reinitialize_resolved_runtime(&dirs.user, chosen),
            )
            .and_then(|chosen| {
                self.apply_pending_switch_request(&dirs.user)?;
                #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
                self.apply_pending_user_data_sync(&dirs.user, &chosen.user_data_dir)?;
                Ok(())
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
                            &session.prediction,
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
        let runtime = RuntimeDirs::resolve(&dirs.user, Path::new(&dirs.shared))?;
        let generation_before = PROCESS_RIME.generation.load(Ordering::SeqCst);
        let result = Self::deploy_and_start_live(&mut initialized, &dirs, &runtime);
        if PROCESS_RIME.generation.load(Ordering::SeqCst) == generation_before {
            PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
        }
        let result = result.and_then(|_| self.apply_pending_switch_request(&dirs.user));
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

    pub(crate) fn data_dirs(&self) -> Result<RimeDataDirs, String> {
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
            let mut cached_settings = None;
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
                let config_stamp = SessionConfigStamp::read(&dirs.user, &schema_root);
                #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
                let engine = if self.0.ime_host && !libjd && !spare {
                    PROCESS_RIME.record_input_activity();
                    if let Some(spare_backend) = PROCESS_RIME.take_spare_backend(
                        &dirs.user,
                        &schema_root,
                        generation,
                        &config_stamp,
                    ) {
                        spare_backend
                    } else {
                        PROCESS_RIME.create_backend(&dirs.user)?
                    }
                } else {
                    PROCESS_RIME.create_backend(&dirs.user)?
                };
                #[cfg(not(any(target_os = "linux", target_os = "windows", target_os = "macos")))]
                let engine = PROCESS_RIME.create_backend(&dirs.user)?;
                let config = PROCESS_RIME.session_config_with_stamp(
                    &dirs.user,
                    &schema_root,
                    generation,
                    self.0.ai_shortcut_platform,
                    config_stamp,
                    engine.as_ref(),
                );
                cached_settings =
                    Some((config.prediction_settings.clone(), config.habits_settings.clone()));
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
                        config.mode,
                        config.switch_key.clone(),
                        config.switcher_hotkey.clone(),
                        config.ai_shortcuts.clone(),
                        config.schema_english.clone(),
                        config.schemas.clone(),
                    );
                    global.apply(engine.as_ref(), &schema_root)?;
                }
                english_mode.configure_with_keys(
                    config.mode,
                    config.switch_key,
                    config.switcher_hotkey,
                    config.ai_shortcuts,
                    config.schema_english,
                    config.schemas,
                );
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
                ai_shortcut_platform: self.0.ai_shortcut_platform,
                #[cfg(windows)]
                libjd_server: self.0.libjd_server,
                engine,
                usable,
                generation,
                carried_input_state: None,
                carried_ascii_mode: None,
                carried_english_mode: None,
                english_mode,
                #[cfg(any(target_os = "android", target_os = "ios"))]
                pending_schema_id: None,
                applied_input_version: 0,
                last_input_state: None,
            }));
            let mut pending = PendingRuntimeInput::default();
            let (settings, habits_settings) = cached_settings.unwrap_or_else(|| {
                (PredictionSettings::read(&dirs.user), InputHabitsSettings::read(&dirs.user))
            });
            pending.prediction.settings = settings;
            pending.prediction.habits_settings = habits_settings;
            self.0.prediction.set_habits_root(dirs.user.clone());
            let session = ImeRuntimeSession {
                dirs,
                inner,
                policy: Arc::new(SessionInputPolicy::new(InputContextPolicy::default())),
                context_ascii_mode: Arc::new(AtomicU8::new(0)),
                voice_available: Arc::new(AtomicBool::new(false)),
                pending: Arc::new(Mutex::new(pending)),
                prediction: self.0.prediction.clone(),
            };
            PROCESS_RIME.register(&session);
            #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
            let refill_dirs = (self.0.ime_host && has_backend && !libjd && !spare)
                .then(|| session.dirs.clone());
            drop(rime);
            drop(barrier);
            #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
            if let Some(refill_dirs) = refill_dirs {
                let delay = std::time::Duration::from_millis(
                    PROCESS_RIME.spare_fill_delay_ms.load(Ordering::Acquire),
                );
                PROCESS_RIME.schedule_spare_session(refill_dirs, delay);
            }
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

    /// Release any idle background spare session (for example before sleep).
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub fn release_spare_session(&self) {
        PROCESS_RIME.release_spare_session();
    }

    #[doc(hidden)]
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub fn set_warm_pool_enabled_for_test(enabled: bool) {
        PROCESS_RIME.pool_enabled.store(enabled, Ordering::Release);
        if !enabled {
            PROCESS_RIME.clear_backend_pool();
        }
    }

    #[doc(hidden)]
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub fn set_spare_idle_timeout_for_test(timeout: std::time::Duration) {
        PROCESS_RIME.set_spare_idle_timeout_ms(timeout.as_millis() as u64);
    }

    #[doc(hidden)]
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub fn set_spare_fill_delay_for_test(delay: std::time::Duration) {
        PROCESS_RIME.set_spare_fill_delay_ms(delay.as_millis() as u64);
    }

    #[doc(hidden)]
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub fn wait_for_spare_session_for_test(&self, timeout: std::time::Duration) -> bool {
        self.data_dirs()
            .is_ok_and(|dirs| PROCESS_RIME.wait_for_spare_session_for_test(&dirs.user, timeout))
    }

    #[doc(hidden)]
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub fn clear_warm_caches_for_test() {
        PROCESS_RIME.clear_backend_pool();
        PROCESS_RIME.pool_hits.store(0, Ordering::Relaxed);
        PROCESS_RIME.session_config_loads.store(0, Ordering::Relaxed);
    }

    #[doc(hidden)]
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub fn warm_pool_stats_for_test(&self) -> (usize, u64, u64) {
        let len = self
            .data_dirs()
            .map(|dirs| {
                PROCESS_RIME.pooled_backend_count(
                    &dirs.user,
                    PROCESS_RIME.generation.load(Ordering::SeqCst),
                )
            })
            .unwrap_or(0);
        (
            len,
            PROCESS_RIME.pool_hits.load(Ordering::Relaxed),
            PROCESS_RIME.session_config_loads.load(Ordering::Relaxed),
        )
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
