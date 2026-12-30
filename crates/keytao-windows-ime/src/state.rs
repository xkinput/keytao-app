//! Shared state between all TSF COM objects.

use keytao_core::{
    default_user_data_dir,
    runtime_log::{self, Level},
    DeploymentState, ImeState, InputContextPolicy,
};
use std::cell::RefCell;
use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::rc::{Rc, Weak};
use std::sync::{atomic::AtomicIsize, Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};
use windows::{
    core::{Interface, GUID},
    Win32::{
        Foundation::HWND,
        System::Threading::GetCurrentProcess,
        UI::Input::KeyboardAndMouse::{GetAsyncKeyState, GetFocus, GetKeyboardLayout, HKL},
        UI::TextServices::{
            GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION, GUID_COMPARTMENT_KEYBOARD_OPENCLOSE,
            ITfActiveLanguageProfileNotifySink, ITfCompartmentMgr, ITfComposition, ITfContext,
            ITfDocumentMgr, ITfKeyEventSink, ITfKeystrokeMgr, ITfSource, ITfTextLayoutSink,
            ITfThreadFocusSink, ITfThreadMgr, ITfThreadMgrEventSink, TF_CONVERSIONMODE_NATIVE,
            TF_PRESERVEDKEY, TF_TMAE_UIELEMENTENABLEDONLY, TF_TMF_UIELEMENTENABLEDONLY,
        },
    },
};

use crate::{
    candidate_ui::CandidateUiManager,
    candidate_win::value_signature,
    engine_backend::{stamp_changed, EngineHandle, ImeEngineBackend},
    engine_status,
    globals::DllActivityGuard,
    input_context::{
        inspect_context, merge_probe_failed_state, ContextInputState, ContextProbe,
        InputBlockReason,
    },
    key_event_sink::{
        should_arm_caret_reprobe, CaretSource, PendingCommitRetry, PendingWindowUpdate,
    },
    language_bar::LanguageBarItem,
    panel_anchor::PanelAnchor,
};

/// How often the key path may stat the reload stamp. Focus changes always
/// force a fresh read, so a schema update is still picked up before the first
/// key of the next focus; this only keeps typing off the file system.
const RELOAD_STAMP_POLL_INTERVAL: Duration = Duration::from_millis(250);
/// How soon a context with an unanswered probe may be inspected again from the
/// key path. `Unknown` fails closed; unavailable optional scopes and refused
/// password edit sessions keep a known answer or stay open on the first attempt.
/// All need bounded retries,
/// but a host that never grants the session must not get one request per key.
const INPUT_CONTEXT_RETRY_INTERVAL: Duration = Duration::from_millis(250);
const INPUT_CONTEXT_SYNC_BACKOFF: Duration = Duration::from_secs(1);
const THEME_POLL_INTERVAL: Duration = Duration::from_millis(250);
static THEME_CACHE: OnceLock<Mutex<ThemeCache>> = OnceLock::new();
static HOST_EXECUTABLE_BASENAME: OnceLock<Option<String>> = OnceLock::new();

struct ThemeCache {
    resolver: keytao_theme::ThemeResolver,
    fonts_dir: Option<PathBuf>,
    fonts_dir_stamp: Option<std::time::SystemTime>,
    font_generation: u64,
    theme: Arc<keytao_theme::ResolvedImeTheme>,
    signature: u64,
    checked_at: Instant,
}

fn fonts_dir_stamp(dir: &Path) -> Option<std::time::SystemTime> {
    std::fs::metadata(dir).ok().and_then(|meta| meta.modified().ok())
}

#[derive(Default)]
struct InputContextRetry {
    last_attempt: Option<Instant>,
    last_context: Option<usize>,
    consecutive_sync_refusals: u8,
    retry_pending: bool,
}

impl InputContextRetry {
    fn due(&self, context: Option<usize>, client_id: u32, now: Instant) -> bool {
        if client_id == 0 {
            return false;
        }
        // Never throttle a different context because of an older context's retry
        // deadline; otherwise switching inputs can stall in `Unknown` pass-through.
        if self.last_context != context {
            return true;
        }
        let interval = if self.consecutive_sync_refusals >= 3 {
            INPUT_CONTEXT_SYNC_BACKOFF
        } else {
            INPUT_CONTEXT_RETRY_INTERVAL
        };
        !self.retry_pending
            || self
                .last_attempt
                .is_none_or(|attempt| now.saturating_duration_since(attempt) >= interval)
    }

    fn begin_attempt(&mut self, context: Option<usize>, now: Instant) {
        if self.last_context != context {
            self.consecutive_sync_refusals = 0;
        }
        self.last_context = context;
        self.last_attempt = Some(now);
        self.retry_pending = true;
    }

    fn finish_attempt(&mut self, needs_retry: bool, sync_refused: bool) {
        self.retry_pending = needs_retry;
        self.consecutive_sync_refusals = if sync_refused {
            self.consecutive_sync_refusals.saturating_add(1)
        } else {
            0
        };
    }
}

// ── Shared TsfState ───────────────────────────────────────────────────────────

pub struct TsfState {
    pub runtime: Option<Arc<dyn ImeEngineBackend>>,
    pub session: Option<EngineHandle>,
    private_engine: bool,
    pub engine_building: bool,
    pub engine_error: Option<String>,
    engine_retry_after: Option<Instant>,
    engine_failures: u32,
    pub thread_mgr: Option<ITfThreadMgr>,
    pub thread_mgr_sink: Option<ITfThreadMgrEventSink>,
    pub thread_mgr_sink_cookie: Option<u32>,
    pub thread_focus_sink: Option<ITfThreadFocusSink>,
    pub thread_focus_sink_cookie: Option<u32>,
    pub lang_profile_sink: Option<ITfActiveLanguageProfileNotifySink>,
    pub lang_profile_sink_cookie: Option<u32>,
    pub client_id: u32,
    pub activation_flags: u32,
    pub thread_mgr_flags: u32,
    /// Cached `pbShow` result from the host's `ITfUIElementMgr::BeginUIElement`.
    /// Hosts that omit `TF_TMAE_UIELEMENTENABLEDONLY` / `TF_TMF_UIELEMENTENABLEDONLY`
    /// (such as fullscreen/borderless Unity or DirectX games using an `ITfUIElementSink`)
    /// still disable TIP-owned candidate windows via `pbShow = FALSE`; when false,
    /// treat the host as UILess so preedit is written inline into the composition.
    pub host_allows_ui_window: bool,
    pub display_attribute_atom: Option<u32>,
    pub converted_display_attribute_atom: Option<u32>,
    pub key_sink: Option<ITfKeyEventSink>,
    pub(crate) language_bar: Option<LanguageBarItem>,
    pub(crate) language_bar_enabled: bool,
    pub(crate) language_bar_refreshing: bool,
    language_bar_add_error: Option<windows::core::HRESULT>,
    pub composition: Option<ITfComposition>,
    pub composition_context: Option<ITfContext>,
    pub panel_anchor: Option<PanelAnchor>,
    pub input_generation: u64,
    pub(crate) ime_update_generation: u64,
    pub panel_context: Option<ITfContext>,
    pub embedded_mode_cached: bool,
    pub layout_reposition_pending: bool,
    pub(crate) prediction_poll_ticks: u16,
    pub(crate) prediction_context: Option<ITfContext>,
    pub ime_state: Option<ImeState>,
    /// Last complete (`!schema_id.is_empty()`) shortcut snapshot; survives
    /// `ime_state = None` so key callbacks and `PreserveKey` never need an RPC
    /// or disk read to know active shortcuts.
    pub known_shortcuts: Option<ImeState>,
    deployment_state: DeploymentState,
    pub(crate) deployment_hint: Option<String>,
    pub candidate_win: Option<crate::candidate_win::CandidateWindow>,
    pub mode_hint_win: Option<crate::candidate_win::CandidateWindow>,
    pub(crate) voice: crate::voice_state::VoiceController,
    pub(crate) voice_worker: Option<crate::voice_runtime::VoiceWorker>,
    pub(crate) voice_result_hwnd: Arc<AtomicIsize>,
    pub(crate) voice_mailbox:
        Arc<Mutex<VecDeque<(u64, crate::voice_state::VoiceRpcResult)>>>,
    pub(crate) voice_win: crate::voice_runtime::DetachedWindowSlot<crate::voice_win::VoiceWindow>,
    /// Strong COM reference to the `ITfContext` where the active dictation
    /// started, kept alive for the lifetime of the dictation so its address
    /// cannot be reused and identity is always compared via `IUnknown`.
    pub(crate) voice_context: Option<ITfContext>,
    pub(crate) voice_hwnd: Option<isize>,
    pub(crate) voice_focus_cancelled_at: Option<Instant>,
    pub(crate) pending_voice_menu_start: Option<crate::voice_state::PendingVoiceMenuStart>,
    pub(crate) last_logged_voice_phase: Option<keytao_ime_ipc::VoicePhase>,
    pub(crate) preserved_keys: crate::preserved_keys::PreservedKeyRegistry,
    pub(crate) preserved_repeat: crate::preserved_keys::ChordRepeatGuard,
    pub(crate) preserved_keys_hkl: isize,
    pub(crate) preserved_keys_sync_pending: bool,
    preserved_keys_syncing: bool,
    pub(crate) engine_wake: Arc<crate::candidate_win::EngineWakeHandle>,
    pub(crate) probe_failed_retry: crate::preserved_keys::ProbeFailedRetry,
    applied_font_generation: u64,
    pub windows_dirty: bool,
    pub windows_hide_pending: bool,
    pub(crate) pending_window_update: Option<PendingWindowUpdate>,
    pub(crate) pending_commit_retry: Option<PendingCommitRetry>,
    pub(crate) pending_ime_apply: Option<crate::key_event_sink::PendingImeApply>,
    pub(crate) written_preedits: Vec<(usize, ITfContext, String)>,
    pub(crate) deferred_keys: crate::deferred_keys::DeferredKeys,
    pub(crate) deferred_context: Option<ITfContext>,
    pub(crate) deferred_replaying: bool,
    pub(crate) claimed_key: Option<(u16, isize)>,
    pub(crate) pending_composition_ends: Vec<crate::key_event_sink::PendingCompositionEnd>,
    pub(crate) composition_end_flush_in_progress: bool,
    pub candidate_ui: Option<CandidateUiManager>,
    pub ascii_mode: bool,
    /// UI language: English can use a candidate schema while raw ASCII is off.
    pub english_mode: bool,
    /// True once `english_mode` has been synchronized from the engine or an
    /// explicit mode change rather than the cold-start default.
    pub(crate) mode_synced: bool,
    /// Guard against re-entrant `GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION`
    /// callbacks caused by KeyTao's own compartment writes.
    writing_conversion_mode: bool,
    /// Host-requested ASCII override scoped to the focused `ITfContext` identity
    /// (`Some(None)` if requested before a context is attached).
    host_ascii_override: Option<Option<usize>>,
    /// True when a host-requested ASCII override could not yet be pushed to the
    /// engine (warming up or pipe busy) and must be applied once ready.
    host_ascii_override_pending: bool,
    // Retained across failed reloads and for callers that seed a stamp before warmup.
    pub reload_stamp_path: Option<PathBuf>,
    pub reload_stamp_signature: Option<String>,
    pub reload_in_progress: bool,
    pub reload_clear_pending: bool,
    reload_retry_after: Option<Instant>,
    reload_stamp_checked_at: Option<Instant>,
    reload_stamp_changed: bool,
    deployment_loaded_checked_at: Option<Instant>,
    input_engine_enabled_checked_at: Option<Instant>,
    pub(crate) input_engine_enabled: bool,
    pub(crate) modifier_tap_press: Option<(u32, Instant)>,
    session_reset_pending: bool,
    focus_state_refresh_pending: bool,
    engine_install_sync_pending: bool,
    /// What TSF says about the focused context (password field, disabled
    /// keyboard, empty context). Refreshed on focus changes.
    pub input_context: ContextInputState,
    /// Strong reference used to scope cached probe answers to one live context.
    input_context_source: Option<ITfContext>,
    /// Retained while the context is attached, so Pop/Uninit notifications can
    /// still be attributed after TSF detaches it from its document manager.
    input_context_document_mgr: Option<ITfDocumentMgr>,
    /// Cached `GUID_COMPARTMENT_KEYBOARD_OPENCLOSE`. A closed keyboard passes
    /// every keystroke through unaltered.
    pub keyboard_open: bool,
    observed_keyboard_open: bool,
    observed_conversion_mode: Option<u32>,
    /// The policy acknowledged by the running session;
    /// `None` after an engine (re)build, so the policy is pushed again.
    input_policy_applied: Option<InputContextPolicy>,
    /// Last actual input-scope attempt; focus and compartment notifications
    /// cannot reset its deadline. Sync refusal counts belong to one context.
    input_context_retry: InputContextRetry,
    input_context_retry_source: Option<ITfContext>,
    /// Context of the last key event, used by candidate-window clicks which
    /// arrive outside any TSF callback.
    pub key_context: Option<ITfContext>,
    /// Last caret position the host reported. Reused while the layout is not
    /// computed yet (`TF_E_NOLAYOUT`) so the panel never jumps to a corner.
    pub last_caret: Option<CaretPosition>,
    pub last_shown_caret: Option<CaretPosition>,
    pub(crate) last_shown_caret_source: Option<CaretSource>,
    pub(crate) shown_correction_anchor: Option<crate::panel_placement::ShownCorrectionAnchor>,
    pub(crate) pending_accessible_correction: Option<crate::key_event_sink::PendingAccessibleCorrection>,
    pub(crate) prediction_gate: crate::panel_placement::PredictionNotificationGate,
    pub caret_retry_attempts: u8,
    pub caret_retry_armed: bool,
    pub caret_retry_active: bool,
    pub caret_retry_mode_hint: bool,
    caret_rearm_pending: bool,
    pub ime_write_session_active: bool,
    pub caret_probe_session_in_progress: bool,
    pub voice_edit_session_active: bool,
    /// COM identity of the composition temporarily owned by the active write
    /// session while `st.composition` is taken out of shared state.
    pub composition_in_flight: Option<usize>,
    pub composition_clear_pending: bool,
    layout_sink: Option<LayoutSinkRegistration>,
    compartment_sinks: Vec<CompartmentSinkRegistration>,
    /// Sinks on the focused context's `KEYBOARD_DISABLED` / `EMPTYCONTEXT`
    /// compartments. Unlike the thread-manager ones these live on the context,
    /// so they are re-advised whenever the focus moves.
    context_compartment_sinks: Vec<CompartmentSinkRegistration>,
    /// The context `context_compartment_sinks` are advised on.
    context_sink_context: Option<ITfContext>,
    engine_build_mailbox: Arc<EngineBuildMailbox>,
    reload_mailbox: Arc<EngineBuildMailbox>,
}

/// Caret position in screen coordinates plus the window the candidate popup is
/// owned by.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct CaretPosition {
    pub x: i32,
    pub y: i32,
    pub top: i32,
    pub owner_hwnd: HWND,
}

pub(crate) struct LayoutSinkRegistration {
    pub(crate) source: ITfSource,
    pub(crate) cookie: u32,
    pub(crate) sink: ITfTextLayoutSink,
    pub(crate) context: ITfContext,
}

pub(crate) struct CompartmentSinkRegistration {
    pub(crate) source: ITfSource,
    pub(crate) cookie: u32,
}

pub(crate) struct EngineBundle {
    runtime: Arc<dyn ImeEngineBackend>,
    session: EngineHandle,
    private: bool,
    reload_stamp_path: Option<PathBuf>,
    reload_stamp_signature: Option<String>,
}

struct EngineBuildMailbox {
    result: Mutex<Option<(bool, Result<EngineBundle, String>)>>,
}

impl EngineBuildMailbox {
    fn new() -> Self {
        Self {
            result: Mutex::new(None),
        }
    }

    fn store(&self, private: bool, result: Result<EngineBundle, String>) {
        *self
            .result
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some((private, result));
    }

    fn take_if(
        &self,
        predicate: impl FnOnce(bool, &Result<EngineBundle, String>) -> bool,
    ) -> Option<(bool, Result<EngineBundle, String>)> {
        let mut slot = self
            .result
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let matches = slot
            .as_ref()
            .is_some_and(|(private, result)| predicate(*private, result));
        matches.then(|| slot.take()).flatten()
    }
}

impl TsfState {
    pub fn new() -> Self {
        let engine_wake = Arc::new(crate::candidate_win::EngineWakeHandle::new());
        let mut candidate_win = crate::candidate_win::CandidateWindow::new();
        candidate_win.set_engine_wake(Arc::clone(&engine_wake));
        Self {
            runtime: None,
            session: None,
            private_engine: false,
            engine_building: false,
            engine_error: None,
            engine_retry_after: None,
            engine_failures: 0,
            thread_mgr: None,
            thread_mgr_sink: None,
            thread_mgr_sink_cookie: None,
            thread_focus_sink: None,
            thread_focus_sink_cookie: None,
            lang_profile_sink: None,
            lang_profile_sink_cookie: None,
            client_id: 0,
            activation_flags: 0,
            thread_mgr_flags: 0,
            host_allows_ui_window: true,
            display_attribute_atom: None,
            converted_display_attribute_atom: None,
            key_sink: None,
            language_bar: None,
            language_bar_enabled: false,
            language_bar_refreshing: false,
            language_bar_add_error: None,
            composition: None,
            composition_context: None,
            panel_anchor: None,
            input_generation: 0,
            ime_update_generation: 0,
            panel_context: None,
            embedded_mode_cached: false,
            layout_reposition_pending: false,
            prediction_poll_ticks: 0,
            prediction_context: None,
            ime_state: None,
            known_shortcuts: None,
            deployment_state: DeploymentState::default(),
            deployment_hint: None,
            candidate_win: Some(candidate_win),
            mode_hint_win: Some(crate::candidate_win::CandidateWindow::new_mode_hint()),
            voice: crate::voice_state::VoiceController::default(),
            voice_worker: None,
            voice_result_hwnd: Arc::new(AtomicIsize::new(0)),
            voice_mailbox: Arc::new(Mutex::new(VecDeque::new())),
            voice_win: crate::voice_runtime::DetachedWindowSlot::default(),
            voice_context: None,
            voice_hwnd: None,
            voice_focus_cancelled_at: None,
            pending_voice_menu_start: None,
            last_logged_voice_phase: None,
            preserved_keys: crate::preserved_keys::PreservedKeyRegistry::default(),
            preserved_repeat: crate::preserved_keys::ChordRepeatGuard::default(),
            preserved_keys_hkl: 0,
            preserved_keys_sync_pending: false,
            preserved_keys_syncing: false,
            engine_wake,
            probe_failed_retry: crate::preserved_keys::ProbeFailedRetry::default(),
            applied_font_generation: 0,
            windows_dirty: false,
            windows_hide_pending: false,
            pending_window_update: None,
            pending_commit_retry: None,
            deferred_keys: crate::deferred_keys::DeferredKeys::default(),
            deferred_context: None,
            deferred_replaying: false,
            claimed_key: None,
            pending_composition_ends: Vec::new(),
            pending_ime_apply: None,
            written_preedits: Vec::new(),
            composition_end_flush_in_progress: false,
            candidate_ui: Some(CandidateUiManager::new()),
            ascii_mode: false,
            english_mode: false,
            mode_synced: false,
            writing_conversion_mode: false,
            host_ascii_override: None,
            host_ascii_override_pending: false,
            reload_stamp_path: None,
            reload_stamp_signature: None,
            reload_in_progress: false,
            reload_clear_pending: false,
            reload_retry_after: None,
            reload_stamp_checked_at: None,
            reload_stamp_changed: false,
            deployment_loaded_checked_at: None,
            input_engine_enabled_checked_at: None,
            input_engine_enabled: true,
            modifier_tap_press: None,
            session_reset_pending: false,
            focus_state_refresh_pending: false,
            engine_install_sync_pending: false,
            input_context: ContextInputState::default(),
            input_context_source: None,
            input_context_document_mgr: None,
            keyboard_open: true,
            observed_keyboard_open: true,
            observed_conversion_mode: None,
            input_policy_applied: None,
            input_context_retry: InputContextRetry::default(),
            input_context_retry_source: None,
            key_context: None,
            last_caret: None,
            last_shown_caret: None,
            last_shown_caret_source: None,
            shown_correction_anchor: None,
            pending_accessible_correction: None,
            prediction_gate: crate::panel_placement::PredictionNotificationGate::default(),
            caret_retry_attempts: 0,
            caret_retry_armed: false,
            caret_retry_active: false,
            caret_retry_mode_hint: false,
            caret_rearm_pending: false,
            ime_write_session_active: false,
            caret_probe_session_in_progress: false,
            voice_edit_session_active: false,
            composition_in_flight: None,
            composition_clear_pending: false,
            layout_sink: None,
            compartment_sinks: Vec::new(),
            context_compartment_sinks: Vec::new(),
            context_sink_context: None,
            engine_build_mailbox: Arc::new(EngineBuildMailbox::new()),
            reload_mailbox: Arc::new(EngineBuildMailbox::new()),
        }
    }

    pub(crate) fn build_engine(private: bool) -> Result<EngineBundle, String> {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            Self::try_build_engine(private).map(|bundle| {
                let schema = bundle.session.schema_id.clone();
                (bundle, schema)
            })
        }))
        .unwrap_or_else(|_| Err("engine initialization panicked".into()));
        let schema = result.as_ref().ok().map(|(_, schema)| schema.as_str());
        let error = match &result {
            Ok((bundle, _)) => bundle.runtime.status_error(),
            Err(error) => Some(error.as_str()),
        };
        if !private {
            record_engine_status(error, schema);
        }
        result.map(|(bundle, _)| bundle)
    }

    fn try_build_engine(private: bool) -> Result<EngineBundle, String> {
        let (runtime, session, reload_stamp_path, reload_stamp_signature) =
            crate::engine_backend::build_backend(private)?;
        Ok(EngineBundle {
            runtime,
            session,
            private,
            reload_stamp_path,
            reload_stamp_signature,
        })
    }

    fn install_engine_core(&mut self, bundle: EngineBundle) {
        let wake = Arc::clone(&self.engine_wake);
        bundle.runtime.set_reload_wake(Arc::new(move || {
            let _ = wake.notify();
        }));
        self.private_engine = bundle.private;
        self.runtime = Some(bundle.runtime);
        self.session = Some(bundle.session);
        self.reload_stamp_signature = bundle.reload_stamp_signature;
        self.reload_stamp_path = bundle.reload_stamp_path;
        self.invalidate_reload_stamp_cache();
        self.voice.reset_unsupported();
        // A fresh session starts with the default policy, so the sensitive
        // policy of the focused context has to be pushed again.
        self.input_policy_applied = None;
        self.engine_building = false;
        self.engine_error = None;
        self.engine_retry_after = None;
        self.engine_failures = 0;
        self.reload_retry_after = None;
        self.engine_install_sync_pending = true;
    }

    pub(crate) fn remember_shortcuts(&mut self, ime: &ImeState) -> bool {
        if ime.schema_id.is_empty() {
            return false;
        }
        let changed = self.known_shortcuts.as_ref().is_none_or(|prev| {
            prev.schema_shortcuts != ime.schema_shortcuts
                || prev.ai_shortcuts != ime.ai_shortcuts
                || prev.ai_bindings != ime.ai_bindings
                || prev.voice_shortcut != ime.voice_shortcut
        });
        if changed {
            self.known_shortcuts = Some(ImeState {
                schema_id: ime.schema_id.clone(),
                schema_shortcuts: ime.schema_shortcuts.clone(),
                ai_shortcuts: ime.ai_shortcuts.clone(),
                ai_bindings: ime.ai_bindings.clone(),
                voice_shortcut: ime.voice_shortcut,
                ..ImeState::empty()
            });
        }
        changed
    }

    pub(crate) fn store_ime_state(&mut self, ime: ImeState) -> bool {
        let changed = self.remember_shortcuts(&ime);
        self.ime_state = Some(ime);
        changed
    }

    pub(crate) fn shortcut_state(&self) -> Option<&ImeState> {
        self.ime_state
            .as_ref()
            .filter(|ime| !ime.schema_id.is_empty())
            .or(self.known_shortcuts.as_ref())
    }

    fn finish_pending_engine_install(&mut self) -> bool {
        if !self.engine_install_sync_pending {
            return false;
        }
        self.engine_install_sync_pending = false;
        if let Some(session) = self.session() {
            let ime_state = session.state();
            if !ime_state.schema_id.is_empty() {
                self.mode_synced = true;
                if self.host_ascii_override.is_none() {
                    self.ascii_mode = ime_state.ascii_mode;
                    self.english_mode = ime_state.is_english_mode();
                }
            }
            self.store_ime_state(ime_state);
            self.deployment_loaded();
            true
        } else {
            false
        }
    }

    #[cfg(test)]
    pub(crate) fn install_engine(&mut self, bundle: EngineBundle) {
        self.install_engine_core(bundle);
        self.finish_pending_engine_install();
    }

    fn deployment_loaded(&mut self) {
        self.deployment_loaded_checked_at = Some(Instant::now());
        if let Some(root) = user_data_dir() {
            self.deployment_state.loaded(root);
        }
    }

    pub(crate) fn deployment_loaded_cached(&mut self) {
        if self
            .deployment_loaded_checked_at
            .is_none_or(|checked_at| checked_at.elapsed() >= RELOAD_STAMP_POLL_INTERVAL)
        {
            self.deployment_loaded();
        }
    }

    pub(crate) fn clear_host_ascii_override_fields(&mut self) {
        self.host_ascii_override = None;
        self.host_ascii_override_pending = false;
    }

    fn current_input_context_identity(&self) -> Option<usize> {
        self.input_context_source
            .as_ref()
            .map(|context| context.as_raw() as usize)
    }

    fn reconcile_host_ascii_override(&mut self) {
        let current = self.current_input_context_identity();
        match self.host_ascii_override {
            None => {}
            Some(None) => {
                // Host requested ASCII before a context was attached (e.g.
                // uTools Alt+Space before focusing its input). Bind it once the
                // context arrives instead of wiping it on the follow-up focus.
                if let Some(id) = current {
                    self.host_ascii_override = Some(Some(id));
                }
            }
            Some(Some(bound)) => {
                if current != Some(bound) {
                    self.clear_host_ascii_override_fields();
                }
            }
        }
    }

    /// Marks `context` as the one in use with its policy already applied, so a
    /// test key is not a focus change and keeps the seeded `ime_state`.
    #[cfg(test)]
    pub(crate) fn adopt_input_context(&mut self, context: &ITfContext) {
        self.input_context_source = Some(context.clone());
        self.input_policy_applied = Some(self.input_context.input_policy());
    }

    pub(crate) fn supports_voice(&self) -> bool {
        if !current_process_allows_voice() || host_is_uiless(self) {
            return false;
        }
        let engine_supports = self
            .runtime
            .as_ref()
            .is_some_and(|runtime| runtime.supports_voice());
        crate::voice_state::voice_shortcut_enabled(engine_supports, self.voice.is_unsupported())
    }

    /// True only while a deployment keeps the user from typing. A deployment
    /// next to a usable session does not count: typing goes on, and nothing
    /// wakes this thread at its end, so shortcuts dropped here would stay dead
    /// until the next ordinary key.
    pub(crate) fn deployment_blocks_typing(&self) -> bool {
        self.deployment_hint
            .as_deref()
            .is_some_and(|hint| hint.starts_with("正在部署"))
            || user_data_dir().is_some_and(|root| self.deployment_state.blocks_input(root))
    }

    pub(crate) fn engine_ready(&self) -> bool {
        self.session.is_some()
            && self.private_engine == self.input_context.uses_private_runtime()
    }

    pub(crate) fn begin_engine_build(&mut self) -> bool {
        if self.engine_ready() || self.engine_building || self.reload_in_progress {
            return false;
        }
        if self
            .engine_retry_after
            .is_some_and(|retry_after| Instant::now() < retry_after)
        {
            return false;
        }
        // The old route cannot service the new context. Release its runtime
        // before the build, because librime is process-global in InProc mode.
        if let Some(runtime) = self.runtime.take() {
            runtime.drop_session();
        }
        self.session = None;
        self.engine_install_sync_pending = false;
        self.engine_building = true;
        self.engine_error = None;
        self.engine_retry_after = None;
        true
    }

    pub(crate) fn finish_engine_build_error(&mut self, error: String) {
        self.engine_building = false;
        self.engine_error = Some(error);
        self.engine_failures = self.engine_failures.saturating_add(1);
        self.engine_retry_after =
            Some(Instant::now() + engine_status::retry_delay(self.engine_failures));
    }

    pub(crate) fn begin_reload_if_changed(&mut self) -> bool {
        if self.engine_building || self.reload_in_progress || !self.reload_needed() {
            return false;
        }
        if self.runtime.is_none() && self.reload_stamp_path.is_none() {
            return false;
        }
        let now = Instant::now();
        if self
            .engine_retry_after
            .is_some_and(|retry_after| now < retry_after)
            || self
                .reload_retry_after
                .is_some_and(|retry_after| now < retry_after)
        {
            return false;
        }
        self.reload_in_progress = true;
        self.input_generation = self.input_generation.wrapping_add(1);
        self.pending_commit_retry = None;
        self.session = None;
        if let Some(runtime) = &self.runtime {
            runtime.drop_session();
        }
        self.runtime = None;
        self.engine_install_sync_pending = false;
        self.ime_state = None;
        self.shown_correction_anchor = None;
        self.pending_accessible_correction = None;
        self.prediction_gate.clear();
        self.reload_clear_pending = true;
        self.reload_retry_after = None;
        true
    }

    pub(crate) fn reload_needed(&self) -> bool {
        if self.reload_in_progress {
            return true;
        }
        match &self.runtime {
            Some(runtime) => runtime.reload_needed(),
            None => stamp_changed(
                self.reload_stamp_path.as_deref(),
                self.reload_stamp_signature.as_deref(),
            ),
        }
    }

    /// `reload_needed` for the key path: stats the stamp at most every
    /// `RELOAD_STAMP_POLL_INTERVAL` and answers from the cache in between.
    pub(crate) fn reload_needed_cached(&mut self) -> bool {
        if self.reload_in_progress {
            return true;
        }
        let now = Instant::now();
        if let Some(checked_at) = self.reload_stamp_checked_at {
            if now.duration_since(checked_at) < RELOAD_STAMP_POLL_INTERVAL {
                return self.reload_stamp_changed;
            }
        }
        self.reload_stamp_checked_at = Some(now);
        self.reload_stamp_changed = self.reload_needed();
        self.reload_stamp_changed
    }

    pub(crate) fn invalidate_reload_stamp_cache(&mut self) {
        self.reload_stamp_checked_at = None;
        self.reload_stamp_changed = false;
        self.input_engine_enabled_checked_at = None;
    }

    pub(crate) fn input_engine_enabled_cached(&mut self) -> bool {
        let now = Instant::now();
        if self.input_engine_enabled_checked_at
            .is_none_or(|checked| now.duration_since(checked) >= RELOAD_STAMP_POLL_INTERVAL)
        {
            self.input_engine_enabled = crate::engine_backend::input_engine_enabled();
            self.input_engine_enabled_checked_at = Some(now);
        }
        self.input_engine_enabled
    }

    fn finish_reload_core(&mut self, bundle: Result<EngineBundle, String>) {
        self.reload_in_progress = false;
        match bundle {
            Ok(bundle) => {
                self.install_engine_core(bundle);
                self.reload_clear_pending = true;
                self.reload_retry_after = None;
            }
            Err(error) => {
                self.finish_engine_build_error(error);
                self.reload_retry_after = self.engine_retry_after;
            }
        }
    }

    pub(crate) fn finish_reload(&mut self, bundle: Result<EngineBundle, String>) {
        self.finish_reload_core(bundle);
        self.finish_pending_engine_install();
    }

    pub(crate) fn take_reload_clear_pending(&mut self) -> bool {
        std::mem::take(&mut self.reload_clear_pending)
    }

    fn drain_engine_builds(&mut self, allow_io: bool) -> bool {
        let current_private = self.input_context.uses_private_runtime();
        let engine_ready = self.engine_ready();
        if let Some((private, result)) = self.engine_build_mailbox.take_if(|private, result| {
            allow_io || result.is_err() || (private == current_private && !engine_ready)
        }) {
            self.engine_building = false;
            match result {
                Ok(bundle) if private == current_private && !self.engine_ready() => {
                    self.install_engine_core(bundle);
                }
                Ok(bundle) => bundle.runtime.drop_session(),
                Err(error) if private == current_private => self.finish_engine_build_error(error),
                Err(_) => {}
            }
        }
        if let Some((private, result)) = self.reload_mailbox.take_if(|private, result| {
            allow_io || result.is_err() || private == current_private
        }) {
            self.reload_in_progress = false;
            if private == current_private {
                self.finish_reload_core(result);
            } else if let Ok(bundle) = result {
                bundle.runtime.drop_session();
            }
        }
        allow_io && self.finish_pending_engine_install()
    }

    pub(crate) fn drain_finished_engine_builds_no_io(&mut self) {
        self.drain_engine_builds(false);
    }

    fn poll_engine_builds(&mut self) -> bool {
        self.drain_engine_builds(true)
    }

    pub(crate) fn session(&self) -> Option<Arc<dyn ImeEngineBackend>> {
        // This guard also covers deferred keys and candidate-window clicks
        // while a background build for the previous context finishes.
        if !self.engine_ready() {
            return None;
        }
        self.runtime.clone()
    }
}

pub type SharedState = Rc<RefCell<TsfState>>;
pub type WeakState = Weak<RefCell<TsfState>>;

pub fn new_shared_state() -> SharedState {
    HOST_EXECUTABLE_BASENAME.get_or_init(|| {
        let image = crate::pipe_security::process_image(unsafe { GetCurrentProcess() }).ok()?;
        Some(image.file_name()?.to_string_lossy().into_owned())
    });
    Rc::new(RefCell::new(TsfState::new()))
}

pub(crate) fn host_executable_basename() -> Option<&'static str> {
    HOST_EXECUTABLE_BASENAME.get().and_then(Option::as_deref)
}

pub(crate) fn current_process_allows_voice() -> bool {
    static ALLOWED: OnceLock<bool> = OnceLock::new();
    *ALLOWED.get_or_init(|| match crate::pipe_security::current_identity() {
        Ok(identity) => crate::voice_state::voice_allowed_for_process_identity(
            Some(identity.is_appcontainer),
            identity.integrity_level,
        ),
        Err(_) => crate::voice_state::voice_allowed_for_process_identity(None, None),
    })
}

pub(crate) fn voice_helper_beside_runtime_exists() -> bool {
    const VOICE_HELPER_EXE: &str = "keytao-voice.exe";
    let is_regular = |path: std::path::PathBuf| {
        std::fs::symlink_metadata(&path).is_ok_and(|meta| meta.is_file())
    };
    for dir in crate::globals::dll_related_dirs() {
        if is_regular(dir.join(VOICE_HELPER_EXE)) {
            return true;
        }
        if let Some(parent) = dir.parent() {
            if is_regular(parent.join("current").join(VOICE_HELPER_EXE))
                || is_regular(parent.join("arm64x").join(VOICE_HELPER_EXE))
            {
                return true;
            }
        }
    }
    false
}

pub(crate) fn voice_client_refusal_reason() -> &'static str {
    if !current_process_allows_voice() {
        "appcontainer"
    } else if !voice_helper_beside_runtime_exists() {
        "helper_missing"
    } else {
        "unsupported"
    }
}

fn preserved_slot_guid(slot: usize) -> Option<GUID> {
    let (data1, data2, data3, data4) = crate::preserved_keys::slot_guid_parts(slot)?;
    Some(GUID {
        data1,
        data2,
        data3,
        data4,
    })
}

/// Single decision function for the set of `PreserveKey` registrations from
/// `known_shortcuts` only (voice first, then AI, then switch/menu and
/// empty-state schema shortcuts).
fn decide_preserved_specs_for_state(
    st: &TsfState,
    hkl: HKL,
    has_altgr: bool,
) -> Vec<crate::preserved_keys::PreservedKeySpec> {
    use crate::preserved_keys::{
        PreservedSetConditions, ShortcutCandidate, decide_preserved_specs,
    };

    let conditions = PreservedSetConditions {
        service_active: st.thread_mgr.is_some() && st.client_id != 0,
        has_focused_context: st.input_context_source.is_some(),
        keyboard_open: st.keyboard_open,
        context_allowed: !st.input_context.is_sensitive()
            && !st.input_context.uses_private_runtime()
            && st.input_context.password != ContextProbe::ProbeFailed
            && !host_is_uiless(st),
        not_paused: st.input_engine_enabled,
        engine_ready: st.engine_ready()
            && !st.reload_in_progress
            && !st.reload_needed()
            && !st.deployment_blocks_typing(),
        no_engine_error: st.engine_error.is_none(),
        supports_voice: st.supports_voice(),
    };
    if !conditions.allows_any() {
        return Vec::new();
    }
    let Some(known) = st.known_shortcuts.as_ref() else {
        return Vec::new();
    };
    let mut candidates = Vec::new();
    if let Some(s) = known.voice_shortcut {
        candidates.push(ShortcutCandidate {
            keysym: s.key,
            modifiers: s.modifiers,
            is_voice: true,
            allow_ctrl_alt_space: false,
        });
    }
    if !known.ai_bindings.is_empty() {
        for b in &known.ai_bindings {
            candidates.push(ShortcutCandidate {
                keysym: b.shortcut.key,
                modifiers: b.shortcut.modifiers,
                is_voice: false,
                allow_ctrl_alt_space: false,
            });
        }
    } else {
        for s in &known.ai_shortcuts {
            candidates.push(ShortcutCandidate {
                keysym: s.key,
                modifiers: s.modifiers,
                is_voice: false,
                allow_ctrl_alt_space: false,
            });
        }
    }
    // Switcher/menu shortcuts first, then other schema shortcuts valid for an empty state.
    for s in known.schema_shortcuts.iter().filter(|s| s.is_switcher()) {
        candidates.push(ShortcutCandidate {
            keysym: s.key,
            modifiers: s.modifiers,
            is_voice: false,
            allow_ctrl_alt_space: true,
        });
    }
    for s in known
        .schema_shortcuts
        .iter()
        .filter(|s| !s.is_switcher() && s.applies(known))
    {
        candidates.push(ShortcutCandidate {
            keysym: s.key,
            modifiers: s.modifiers,
            is_voice: false,
            allow_ctrl_alt_space: true,
        });
    }
    decide_preserved_specs(conditions, &candidates, has_altgr, |ch| {
        crate::key_map::vk_for_char_in_layout(ch, hkl)
    })
}

pub(crate) fn sync_preserved_keys(shared_state: &SharedState) {
    {
        let mut st = shared_state.borrow_mut();
        if st.thread_mgr.is_none() || st.client_id == 0 {
            st.preserved_keys_sync_pending = false;
            return;
        }
        if st.ime_write_session_active
            || st.caret_probe_session_in_progress
            || st.voice_edit_session_active
        {
            st.preserved_keys_sync_pending = true;
            st.windows_dirty = true;
            return;
        }
        if st.preserved_keys_syncing {
            st.preserved_keys_sync_pending = true;
            return;
        }
        st.preserved_keys_syncing = true;
        st.preserved_keys_sync_pending = false;
    }

    struct SyncGuard(SharedState);
    impl Drop for SyncGuard {
        fn drop(&mut self) {
            self.0.borrow_mut().preserved_keys_syncing = false;
        }
    }
    let _guard = SyncGuard(Rc::clone(shared_state));

    loop {
        let hkl = unsafe { GetKeyboardLayout(0) };
        let has_altgr = crate::key_map::layout_has_altgr(hkl);
        let (thread_mgr, client_id, plan) = {
            let mut st = shared_state.borrow_mut();
            if st.thread_mgr.is_none() || st.client_id == 0 {
                st.preserved_keys_sync_pending = false;
                return;
            }
            if st.ime_write_session_active
                || st.caret_probe_session_in_progress
                || st.voice_edit_session_active
            {
                st.preserved_keys_sync_pending = true;
                st.windows_dirty = true;
                return;
            }
            let _ = st.input_engine_enabled_cached();
            let desired = decide_preserved_specs_for_state(&st, hkl, has_altgr);
            let plan = st.preserved_keys.plan_sync(&desired, hkl.0 as isize);
            st.preserved_keys_hkl = hkl.0 as isize;
            if plan.to_unpreserve.is_empty() && plan.to_preserve.is_empty() {
                if std::mem::take(&mut st.preserved_keys_sync_pending) {
                    continue;
                }
                return;
            }
            (st.thread_mgr.clone(), st.client_id, plan)
        };
        let Some(thread_mgr) = thread_mgr else {
            return;
        };
        let Ok(km) = thread_mgr.cast::<ITfKeystrokeMgr>() else {
            return;
        };
        for entry in &plan.to_unpreserve {
            if let Some(guid) = preserved_slot_guid(entry.slot) {
                let prekey = TF_PRESERVEDKEY {
                    uVKey: entry.spec.vk,
                    uModifiers: entry.spec.tf_mods,
                };
                unsafe {
                    let _ = km.UnpreserveKey(&guid, &prekey);
                }
            }
        }
        let desc: Vec<u16> = "KeyTao Shortcut".encode_utf16().collect();
        let mut failed_slots = Vec::new();
        let mut succeeded_preserves = Vec::new();
        for entry in &plan.to_preserve {
            if let Some(guid) = preserved_slot_guid(entry.slot) {
                let prekey = TF_PRESERVEDKEY {
                    uVKey: entry.spec.vk,
                    uModifiers: entry.spec.tf_mods,
                };
                let res = unsafe { km.PreserveKey(client_id, &guid, &prekey, &desc) };
                if let Err(err) = res {
                    append_diagnostic(format!(
                        "PreserveKey failed slot={} mods=0x{:02X}: {err}",
                        entry.slot, entry.spec.tf_mods
                    ));
                    failed_slots.push(entry.slot);
                } else {
                    succeeded_preserves.push(*entry);
                }
            }
        }
        let (deactivated, rerun, active_count) = {
            let mut st = shared_state.borrow_mut();
            let deactivated = st.thread_mgr.is_none() || st.client_id == 0;
            if !deactivated {
                for slot in failed_slots {
                    st.preserved_keys.rollback_preserve(slot);
                }
            }
            let rerun = !deactivated && std::mem::take(&mut st.preserved_keys_sync_pending);
            (deactivated, rerun, st.preserved_keys.len())
        };
        if deactivated {
            // Deactivate ran while COM calls were in flight; clean up anything
            // we just registered so no orphaned PreserveKey outlives the TIP.
            for entry in &succeeded_preserves {
                if let Some(guid) = preserved_slot_guid(entry.slot) {
                    let prekey = TF_PRESERVEDKEY {
                        uVKey: entry.spec.vk,
                        uModifiers: entry.spec.tf_mods,
                    };
                    unsafe {
                        let _ = km.UnpreserveKey(&guid, &prekey);
                    }
                }
            }
            return;
        }
        if !succeeded_preserves.is_empty() {
            let newly_registered: Vec<_> = succeeded_preserves.iter().map(|e| e.spec).collect();
            latch_physically_down_specs(shared_state, &newly_registered);
        }
        append_diagnostic(format!(
            "sync_preserved_keys hkl=0x{:X} altgr={has_altgr} unpreserved={} preserved={} active={active_count}",
            hkl.0 as usize,
            plan.to_unpreserve.len(),
            plan.to_preserve.len(),
        ));
        if !rerun {
            return;
        }
    }
}

fn is_vk_physically_down(vk: u32) -> bool {
    unsafe { GetAsyncKeyState(vk as i32) as u16 & 0x8000 != 0 }
}

fn latch_physically_down_specs(
    shared_state: &SharedState,
    specs: &[crate::preserved_keys::PreservedKeySpec],
) {
    if specs.is_empty() {
        return;
    }
    let generation = {
        let st = shared_state.borrow();
        if st.thread_mgr.is_none() || st.client_id == 0 || st.preserved_repeat.is_active() {
            return;
        }
        st.input_generation
    };
    if let Some(spec) =
        crate::preserved_keys::find_physically_down_preserved_spec(specs, is_vk_physically_down)
    {
        mark_chord_handled(shared_state, generation, spec.vk);
    }
}

pub(crate) fn latch_physically_down_preserved_chord(shared_state: &SharedState) {
    let specs = {
        let st = shared_state.borrow();
        if st.thread_mgr.is_none() || st.client_id == 0 || st.preserved_repeat.is_active() {
            return;
        }
        st.preserved_keys.active_specs()
    };
    latch_physically_down_specs(shared_state, &specs);
}

pub(crate) fn unpreserve_all_keys(shared_state: &SharedState, km: &ITfKeystrokeMgr) {
    let entries = {
        let mut st = shared_state.borrow_mut();
        st.preserved_repeat.clear();
        st.probe_failed_retry.clear();
        st.preserved_keys_hkl = 0;
        st.preserved_keys_sync_pending = false;
        st.preserved_keys.clear()
    };
    let _ = with_detached_windows(shared_state, false, |win, _| {
        win.disarm_chord_repeat_poll();
        win.disarm_probe_retry();
    });
    for entry in entries {
        if let Some(guid) = preserved_slot_guid(entry.slot) {
            let prekey = TF_PRESERVEDKEY {
                uVKey: entry.spec.vk,
                uModifiers: entry.spec.tf_mods,
            };
            unsafe {
                let _ = km.UnpreserveKey(&guid, &prekey);
            }
        }
    }
}

pub(crate) fn mark_chord_handled(shared_state: &SharedState, generation: u64, vk: u32) {
    let weak = Rc::downgrade(shared_state);
    let armed = with_detached_windows(shared_state, false, |win, _| {
        win.arm_chord_repeat_poll(&weak)
    }) == Some(true);
    let mut st = shared_state.borrow_mut();
    if armed {
        st.preserved_repeat.mark_handled(generation, vk);
    } else {
        st.preserved_repeat.clear();
    }
}

pub(crate) fn clear_chord_repeat_on_key_up(shared_state: &SharedState, vk: u16) {
    let stopped = {
        let mut st = shared_state.borrow_mut();
        let was_active = st.preserved_repeat.is_active();
        let still_active = st.preserved_repeat.on_key_up(vk);
        was_active && !still_active
    };
    if stopped {
        let _ = with_detached_windows(shared_state, false, |win, _| {
            win.disarm_chord_repeat_poll();
        });
    }
}

pub(crate) fn poll_chord_repeat(shared_state: &SharedState) -> bool {
    let Ok(mut st) = shared_state.try_borrow_mut() else {
        return true;
    };
    st.preserved_repeat.on_poll_tick(is_vk_physically_down)
}

pub(crate) fn diagnostics_enabled() -> bool {
    runtime_log::enabled(Level::Verbose)
}

/// Missing theme file or key means panel-only preedit by default.
pub(crate) fn embedded_composition() -> bool {
    with_current_theme(|theme| theme.ui.effective_embedded_composition())
}

pub(crate) fn current_theme() -> (Arc<keytao_theme::ResolvedImeTheme>, u64) {
    let cache = current_theme_cache(false);
    (Arc::clone(&cache.theme), cache.signature)
}

pub(crate) fn with_current_theme<R>(read: impl FnOnce(&keytao_theme::ResolvedImeTheme) -> R) -> R {
    read(&current_theme_cache(false).theme)
}

fn refresh_current_theme<R>(read: impl FnOnce(&keytao_theme::ResolvedImeTheme) -> R) -> R {
    read(&current_theme_cache(true).theme)
}

fn current_theme_font_state() -> (Arc<keytao_theme::ResolvedImeTheme>, u64) {
    let cache = current_theme_cache(false);
    (Arc::clone(&cache.theme), cache.font_generation)
}

fn current_theme_cache(force_refresh: bool) -> MutexGuard<'static, ThemeCache> {
    let cache = THEME_CACHE.get_or_init(|| {
        let user_theme_path = keytao_theme::default_user_theme_path();
        let fonts_dir = user_theme_path
            .as_deref()
            .map(keytao_theme::font_resolution::user_fonts_dir);
        let fonts_dir_stamp = fonts_dir.as_deref().and_then(fonts_dir_stamp);
        let theme_path = user_theme_path
            .map(|path| path.display().to_string())
            .unwrap_or_else(|| "missing".to_string());
        let resolver = crate::panel::windows_theme_resolver();
        let theme = resolver.current_arc();
        append_diagnostic(format!(
            "embedded_composition setting={} theme={theme_path}",
            u8::from(theme.ui.embedded_composition)
        ));
        Mutex::new(ThemeCache {
            resolver,
            fonts_dir,
            fonts_dir_stamp,
            font_generation: 1,
            signature: value_signature(theme.as_ref()),
            theme,
            checked_at: Instant::now(),
        })
    });
    let mut cache = cache
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    if force_refresh || cache.checked_at.elapsed() >= THEME_POLL_INTERVAL {
        cache.checked_at = Instant::now();
        if force_refresh {
            cache.resolver.invalidate();
        }
        let theme = if force_refresh {
            cache.resolver.current_arc()
        } else {
            cache.resolver.current_for_key_path()
        };
        let next_fonts_stamp = cache.fonts_dir.as_deref().and_then(fonts_dir_stamp);
        let theme_changed = !Arc::ptr_eq(&cache.theme, &theme);
        if force_refresh || theme_changed || next_fonts_stamp != cache.fonts_dir_stamp {
            let signature = if theme_changed || force_refresh {
                value_signature(theme.as_ref())
            } else {
                cache.signature
            };
            if force_refresh || signature != cache.signature || next_fonts_stamp != cache.fonts_dir_stamp {
                cache.font_generation = cache.font_generation.wrapping_add(1);
            }
            cache.signature = signature;
            cache.theme = theme;
        }
        cache.fonts_dir_stamp = next_fonts_stamp;
    }
    cache
}

/// Resolve the theme once before a TSF document write can synchronously call
/// `OnCompositionTerminated`. Later calls still observe theme-file changes.
pub(crate) fn prime_theme_resolver() {
    if THEME_CACHE.get().is_none() {
        let _ = embedded_composition();
    }
}

pub(crate) fn append_diagnostic(message: impl AsRef<str>) {
    keytao_core::rt_log!(Level::Verbose, "ui", "tsf", msg = message.as_ref());
}

fn record_engine_status(error: Option<&str>, schema: Option<&str>) {
    let result = default_user_data_dir()
        .ok_or_else(|| "cannot determine engine status directory".to_string())
        .and_then(|dir| {
            engine_status::write_status(&dir, error, schema).map_err(|error| error.to_string())
        });
    if let Err(error) = result {
        keytao_core::rt_log!(Level::Info, "error", "engine_status_write", msg = error);
    }
}

fn ensure_engine_wake_window(shared_state: &SharedState) {
    let weak = Rc::downgrade(shared_state);
    let _ = with_detached_windows(shared_state, false, |win, _| {
        win.ensure_wake_window(&weak);
    });
}

pub(crate) fn start_engine_warmup(shared_state: &SharedState) {
    let (mailbox, engine_wake, private) = {
        let mut st = shared_state.borrow_mut();
        if !st.begin_engine_build() {
            return;
        }
        (
            Arc::clone(&st.engine_build_mailbox),
            Arc::clone(&st.engine_wake),
            st.input_context.uses_private_runtime(),
        )
    };
    ensure_engine_wake_window(shared_state);

    let started = Instant::now();
    keytao_core::rt_log!(Level::Info, "lifecycle", "engine_warmup_start");
    let dll_guard = DllActivityGuard::new();
    let spawn_result = std::thread::Builder::new()
        .name("keytao-ime-warmup".into())
        .stack_size(256 * 1024)
        .spawn(move || {
            let result = TsfState::build_engine(private);
            let engine_ms = started.elapsed().as_secs_f64() * 1000.0;
            let font_started = Instant::now();
            with_current_theme(|theme| {
                let _ = crate::panel::load_font_with_weight(
                    theme.font.effective_family.as_deref(),
                    theme.font.effective_file.as_deref(),
                    theme.font.effective_index,
                    theme.font.weight,
                );
            });
            let font_ms = font_started.elapsed().as_secs_f64() * 1000.0;
            match &result {
                Ok(_) => {
                    tracing::info!("KeyTao Windows IME engine warmed up");
                    keytao_core::rt_log!(
                        Level::Info,
                        "lifecycle",
                        "engine_warmup_end",
                        dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                        engine_ms = engine_ms,
                        font_ms = font_ms,
                        ok = true,
                    );
                }
                Err(error) => {
                    tracing::error!("librime init failed: {error}");
                    keytao_core::rt_log!(
                        Level::Info,
                        "error",
                        "engine_warmup_end",
                        dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                        engine_ms = engine_ms,
                        font_ms = font_ms,
                        ok = false,
                        msg = error,
                    );
                }
            }
            mailbox.store(private, result);
            let _ = engine_wake.notify();
            drop(mailbox);
            drop(engine_wake);
            drop(dll_guard);
        });
    if let Err(error) = spawn_result {
        let message = format!("start engine warmup thread: {error}");
        if !private {
            record_engine_status(Some(&message), None);
        }
        keytao_core::rt_log!(
            Level::Info,
            "error",
            "engine_warmup_end",
            dur_ms = started.elapsed().as_secs_f64() * 1000.0,
            ok = false,
            msg = message,
        );
        shared_state.borrow_mut().finish_engine_build_error(message);
        sync_preserved_keys(shared_state);
    }
}

pub(crate) fn start_reload_if_needed(shared_state: &SharedState) -> bool {
    let should_reload = {
        let mut st = shared_state.borrow_mut();
        st.begin_reload_if_changed()
    };

    if !should_reload {
        return false;
    }

    sync_preserved_keys(shared_state);
    hide_ime_windows(shared_state);
    let _ = with_detached_windows(shared_state, true, |candidate_win, mode_hint_win| {
        candidate_win.drop_renderer();
        mode_hint_win.drop_renderer();
    });
    crate::panel::clear_font_cache();

    let (mailbox, engine_wake, private) = {
        let st = shared_state.borrow();
        (
            Arc::clone(&st.reload_mailbox),
            Arc::clone(&st.engine_wake),
            st.input_context.uses_private_runtime(),
        )
    };
    ensure_engine_wake_window(shared_state);
    let dll_guard = DllActivityGuard::new();
    let started = Instant::now();
    keytao_core::rt_log!(Level::Info, "lifecycle", "engine_reload_start");
    let spawn_result = std::thread::Builder::new()
        .name("keytao-ime-reload".into())
        .stack_size(256 * 1024)
        .spawn(move || {
            let bundle = TsfState::build_engine(private);
            refresh_current_theme(|theme| {
                let _ = crate::panel::load_font_with_weight(
                    theme.font.effective_family.as_deref(),
                    theme.font.effective_file.as_deref(),
                    theme.font.effective_index,
                    theme.font.weight,
                );
            });
            match &bundle {
                Ok(_) => {
                    tracing::info!("librime session refreshed after reload stamp change");
                    keytao_core::rt_log!(
                        Level::Info,
                        "lifecycle",
                        "engine_reload_end",
                        dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                        ok = true,
                    );
                }
                Err(error) => {
                    tracing::error!("librime reload failed: {error}");
                    keytao_core::rt_log!(
                        Level::Info,
                        "error",
                        "engine_reload_end",
                        dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                        ok = false,
                        msg = error,
                    );
                }
            }
            mailbox.store(private, bundle);
            let _ = engine_wake.notify();
            drop(mailbox);
            drop(engine_wake);
            drop(dll_guard);
        });
    if let Err(error) = spawn_result {
        let message = format!("start engine reload thread: {error}");
        if !private {
            record_engine_status(Some(&message), None);
        }
        keytao_core::rt_log!(
            Level::Info,
            "error",
            "engine_reload_end",
            dur_ms = started.elapsed().as_secs_f64() * 1000.0,
            ok = false,
            msg = message,
        );
        shared_state.borrow_mut().finish_reload(Err(message));
        sync_preserved_keys(shared_state);
        return false;
    }
    true
}

pub(crate) fn clear_host_ascii_override(shared_state: &SharedState) {
    shared_state.borrow_mut().clear_host_ascii_override_fields();
}

fn with_conversion_mode_write_guard<F: FnOnce()>(shared_state: &SharedState, f: F) {
    let previous = {
        let mut st = shared_state.borrow_mut();
        std::mem::replace(&mut st.writing_conversion_mode, true)
    };
    struct WriteGuard {
        state: SharedState,
        previous: bool,
    }
    impl Drop for WriteGuard {
        fn drop(&mut self) {
            self.state.borrow_mut().writing_conversion_mode = self.previous;
        }
    }
    let _guard = WriteGuard {
        state: Rc::clone(shared_state),
        previous,
    };
    f();
}

pub(crate) fn poll_engine_builds(shared_state: &SharedState) {
    let (needs_mode_sync, finished_install) = {
        let mut st = shared_state.borrow_mut();
        let was_ready = st.engine_ready();
        let finished_install = st.poll_engine_builds();
        (!was_ready || finished_install, finished_install)
    };
    if finished_install {
        ensure_engine_wake_window(shared_state);
    }
    // A background build installs a session long after the focus change that
    // decided the policy, and `install_engine` clears the applied marker so this
    // pushes it onto the new session. It cannot wait for the key path: a
    // sensitive context never gets that far, so the session would keep composing
    // permissions it must not have.
    sync_input_policy(shared_state);
    refresh_pending_focus_state(shared_state);
    sync_preserved_keys(shared_state);
    if needs_mode_sync {
        let sync_mode = {
            let st = shared_state.borrow();
            (st.engine_ready() && st.mode_synced && !st.focus_state_refresh_pending)
                .then_some(st.english_mode)
        };
        if let Some(english_mode) = sync_mode {
            update_language_bar_mode(shared_state, english_mode);
        }
    }
}

pub(crate) fn handle_engine_wake(shared_state: &SharedState) {
    let active = shared_state
        .try_borrow()
        .is_ok_and(|st| st.thread_mgr.is_some() && st.client_id != 0);
    if !active {
        return;
    }
    poll_engine_builds(shared_state);
    let should_reload = shared_state.try_borrow().is_ok_and(|st| {
        st.thread_mgr.is_some()
            && st.client_id != 0
            && !st.ime_write_session_active
            && !st.caret_probe_session_in_progress
            && !st.voice_edit_session_active
            && !st.reload_in_progress
            && st.reload_needed()
    });
    if should_reload {
        start_reload_if_needed(shared_state);
    }
}

pub(crate) fn refresh_engine_for_focus(shared_state: &SharedState) {
    {
        let mut st = shared_state.borrow_mut();
        st.reconcile_host_ascii_override();
        st.focus_state_refresh_pending = true;
        st.invalidate_reload_stamp_cache();
    }
    poll_engine_builds(shared_state);
    if shared_state.borrow().engine_ready() {
        start_reload_if_needed(shared_state);
    } else {
        start_engine_warmup(shared_state);
    }
    latch_physically_down_preserved_chord(shared_state);
}

fn refresh_pending_focus_state(shared_state: &SharedState) {
    let (pending, has_host_ascii, host_ascii_pending, has_ime_state) = {
        let st = shared_state.borrow();
        (
            st.focus_state_refresh_pending,
            st.host_ascii_override.is_some(),
            st.host_ascii_override_pending,
            st.ime_state.is_some(),
        )
    };
    if !pending {
        return;
    }
    if has_host_ascii && !host_ascii_pending && has_ime_state {
        shared_state.borrow_mut().focus_state_refresh_pending = false;
        return;
    }
    let session = shared_state.borrow().session();
    let Some(session) = session else {
        return;
    };
    let Some(cleared_state) =
        session.set_context_ascii_mode(has_host_ascii.then_some(true))
    else {
        return;
    };
    // `set_context_ascii_mode` already returns the current server state;
    // only issue a fallback `state()` RPC if the schema id was omitted.
    let ime_state = if cleared_state.schema_id.is_empty() {
        session.state()
    } else {
        cleared_state
    };
    if ime_state.schema_id.is_empty() {
        return;
    }
    let english_mode = ime_state.is_english_mode();
    {
        let mut st = shared_state.borrow_mut();
        st.ascii_mode = ime_state.ascii_mode;
        st.english_mode = english_mode;
        st.mode_synced = true;
        st.store_ime_state(ime_state);
        if has_host_ascii {
            st.host_ascii_override_pending = false;
        }
        st.focus_state_refresh_pending = false;
    }
    update_language_bar_mode(shared_state, english_mode);
    sync_preserved_keys(shared_state);
}

pub(crate) fn apply_pending_session_reset(shared_state: &SharedState) -> bool {
    let session = {
        let mut state = shared_state.borrow_mut();
        if !std::mem::take(&mut state.session_reset_pending) {
            return true;
        }
        state.session()
    };
    let ime_state = session.and_then(|session| session.reset());
    let acknowledged = ime_state.is_some();
    let shortcuts_changed = {
        let mut state = shared_state.borrow_mut();
        let changed = match ime_state {
            Some(ime) => state.store_ime_state(ime),
            None => {
                state.ime_state = None;
                false
            }
        };
        // A busy pipe must not carry the previous context's preedit into the next key.
        state.session_reset_pending |= !acknowledged;
        changed
    };
    if acknowledged {
        append_diagnostic("session reset applied");
        if shortcuts_changed {
            sync_preserved_keys(shared_state);
        }
    }
    acknowledged
}

/// Push the input policy of the focused context onto the running session.
///
/// Runs on the key path too: the engine is built in the background and may
/// only become ready after the focus change that decided the policy.
pub(crate) fn sync_input_policy(shared_state: &SharedState) {
    let (session, policy, applied) = {
        let st = shared_state.borrow();
        (
            st.session(),
            st.input_context.input_policy(),
            st.input_policy_applied,
        )
    };
    if applied == Some(policy) {
        return;
    }
    let Some(session) = session else {
        return;
    };
    // Turning composing off discards whatever librime was holding; the cached
    // state has to go with it so nothing is drawn for the sensitive context.
    let ime_state = session.set_input_policy(policy);
    let acknowledged = ime_state.is_some();
    let mut st = shared_state.borrow_mut();
    // Pipe contention may skip the RPC entirely; retry until the server acknowledges it.
    st.input_policy_applied = acknowledged.then_some(policy);
    if !policy.composing {
        st.ime_state = None;
        drop(st);
        sync_preserved_keys(shared_state);
    } else if let Some(ime_state) = ime_state {
        if st.host_ascii_override_pending {
            // `refresh_pending_focus_state` runs immediately after and will
            // push the pending host ASCII override onto the session.
            return;
        }
        if !ime_state.schema_id.is_empty() {
            st.mode_synced = true;
        }
        st.ascii_mode = ime_state.ascii_mode;
        st.english_mode = ime_state.is_english_mode();
        st.store_ime_state(ime_state);
        let english_mode = st.english_mode;
        drop(st);
        update_language_bar_mode(shared_state, english_mode);
        sync_preserved_keys(shared_state);
    }
}

/// Re-read what TSF declares about the focused context and stop composing when
/// it is a password field, a disabled keyboard or an empty context.
///
/// Also moves the `KEYBOARD_DISABLED` / `EMPTYCONTEXT` sinks onto the context
/// that was just inspected, so a host that revokes the keyboard later on is
/// heard without waiting for the next focus change.
pub(crate) fn refresh_input_context(shared_state: &SharedState, context: Option<&ITfContext>) {
    refresh_input_context_inner(shared_state, context, false);
}

fn refresh_input_context_inner(
    shared_state: &SharedState,
    context: Option<&ITfContext>,
    force_probe: bool,
) {
    let (thread_mgr, client_id) = {
        let st = shared_state.borrow();
        (st.thread_mgr.clone(), st.client_id)
    };
    let context = crate::input_context::resolve_context(thread_mgr.as_ref(), context);
    crate::text_service::advise_context_compartment_sinks(shared_state, context.as_ref());
    let context_identity = context.as_ref().map(|context| context.as_raw() as usize);
    let same_context = input_context_matches(shared_state, context.as_ref());
    let (probe_due, previous) = {
        let st = shared_state.borrow();
        (
            context.is_some()
                && (force_probe
                    || st
                        .input_context_retry
                        .due(context_identity, client_id, Instant::now())),
            if same_context {
                st.input_context
            } else {
                ContextInputState::default()
            },
        )
    };
    let inspected = if probe_due {
        let previous_source = {
            let mut st = shared_state.borrow_mut();
            st.input_context_retry
                .begin_attempt(context_identity, Instant::now());
            std::mem::replace(&mut st.input_context_retry_source, context.clone())
        };
        drop(previous_source);
        let (inspected, sync_refused) =
            inspect_context(thread_mgr.as_ref(), context.as_ref(), client_id);
        shared_state
            .borrow_mut()
            .input_context_retry
            .finish_attempt(inspected.needs_retry(), sync_refused);
        inspected
    } else {
        // Churn still gets fresh safety compartments, but cannot spend another
        // synchronous input-scope request before the last attempt's deadline.
        crate::input_context::refresh_context_compartments(
            thread_mgr.as_ref(),
            context.as_ref(),
            previous,
        )
    };
    if apply_input_context_state(shared_state, context.as_ref(), inspected) {
        // Ends a composition that may still be on screen as well as hiding the
        // UI. Every caller happens to reset first today, but a context that
        // turned out sensitive must not depend on that to stop showing preedit.
        reset_input_for_focus_change(shared_state);
    }
}

/// Store a freshly inspected context state and push the matching policy.
/// Returns whether the context turned out to be sensitive.
///
/// Takes the state rather than inspecting itself: the compartment sink refreshes
/// only the two compartments, while a focus change re-runs the input-scope probe
/// as well.
fn apply_input_context_state(
    shared_state: &SharedState,
    context: Option<&ITfContext>,
    inspected: ContextInputState,
) -> bool {
    let same_context = input_context_matches(shared_state, context);
    let document_mgr = context
        .and_then(|context| unsafe { context.GetDocumentMgr() }.ok())
        .or_else(|| {
            same_context
                .then(|| shared_state.borrow().input_context_document_mgr.clone())
                .flatten()
        });
    let (input_context, thread_mgr, changed, route_changed) = {
        let st = shared_state.borrow();
        let previous_same_context = context.filter(|_| same_context).map(|_| st.input_context);
        let merged = merge_probe_failed_state(previous_same_context, inspected);
        (
            merged,
            st.thread_mgr.clone(),
            st.input_context != merged,
            st.input_context.uses_private_runtime() != merged.uses_private_runtime(),
        )
    };
    let sensitive = input_context.is_sensitive();
    let retry_due = input_context.needs_retry();
    let keyboard_open = crate::input_context::keyboard_is_open(thread_mgr.as_ref());
    let (previous_context_handles, keyboard_open_changed) = {
        let mut st = shared_state.borrow_mut();
        st.input_context = input_context;
        if !same_context {
            st.host_allows_ui_window = true;
        }
        let keyboard_open_changed =
            std::mem::replace(&mut st.keyboard_open, keyboard_open) != keyboard_open;
        if route_changed {
            st.engine_retry_after = None;
            st.reload_retry_after = None;
            st.engine_failures = 0;
        }
        (
            (
                std::mem::replace(&mut st.input_context_source, context.cloned()),
                std::mem::replace(&mut st.input_context_document_mgr, document_mgr),
            ),
            keyboard_open_changed,
        )
    };
    if route_changed {
        reset_input_for_focus_change(shared_state);
    }
    // COM Release, like QueryInterface, may reenter the text service.
    drop(previous_context_handles);
    let password_diagnostic = if input_context.password == ContextProbe::Unavailable
        || input_context.uses_private_runtime()
    {
        input_context.password.diagnostic_name()
    } else if input_context.password_probe_failed {
        "probe_failed"
    } else {
        input_context.password.diagnostic_name()
    };
    if changed {
        keytao_core::rt_log!(
            Level::Info,
            "input",
            "context_policy",
            host_exe = host_executable_basename(),
            keyboard_disabled = input_context.keyboard_disabled.diagnostic_name(),
            empty_context = input_context.empty_context.diagnostic_name(),
            input_scope = password_diagnostic,
            keyboard_open = keyboard_open,
            blocked = sensitive
        );
    }
    append_diagnostic(format!(
        "input context inspected kd={} ec={} pw={} sensitive={} retry_due={}",
        input_context.keyboard_disabled.diagnostic_name(),
        input_context.empty_context.diagnostic_name(),
        password_diagnostic,
        sensitive,
        retry_due,
    ));
    sync_input_policy(shared_state);
    if keyboard_open_changed {
        let english_mode = shared_state.borrow().english_mode;
        update_language_bar_mode(shared_state, english_mode);
    }
    sync_preserved_keys(shared_state);
    let context_id = context.map(|ctx| ctx.as_raw() as usize);
    schedule_probe_failed_retry(
        shared_state,
        context_id,
        input_context.password == ContextProbe::ProbeFailed,
    );
    sensitive
}

fn schedule_probe_failed_retry(
    shared_state: &SharedState,
    context_id: Option<usize>,
    probe_failed: bool,
) {
    let delay = {
        let mut st = shared_state.borrow_mut();
        if st.thread_mgr.is_none() || st.client_id == 0 {
            st.probe_failed_retry.clear();
            None
        } else {
            st.probe_failed_retry
                .on_probe_result(context_id, probe_failed)
        }
    };
    if let Some(delay_ms) = delay {
        let weak = Rc::downgrade(shared_state);
        let armed = with_detached_windows(shared_state, false, |win, _| {
            win.arm_probe_retry(&weak, delay_ms)
        }) == Some(true);
        if !armed {
            shared_state.borrow_mut().probe_failed_retry.on_arm_failed();
        }
    } else if !probe_failed || context_id.is_none() {
        let _ = with_detached_windows(shared_state, false, |win, _| {
            win.disarm_probe_retry();
        });
    }
}

pub(crate) fn retry_password_probe_timer(shared_state: &SharedState) {
    let (should_probe, edit_active, context_id) = {
        let Ok(mut st) = shared_state.try_borrow_mut() else {
            return;
        };
        if st.thread_mgr.is_none() || st.client_id == 0 {
            st.probe_failed_retry.clear();
            return;
        }
        let current_id = st.current_input_context_identity();
        let belongs = st.probe_failed_retry.on_timer_fired(current_id);
        let still_failed = st.input_context.password == ContextProbe::ProbeFailed;
        let edit_active = st.ime_write_session_active
            || st.caret_probe_session_in_progress
            || st.voice_edit_session_active;
        (belongs && still_failed, edit_active, current_id)
    };
    if !should_probe {
        return;
    }
    if edit_active {
        schedule_probe_failed_retry(shared_state, context_id, true);
        return;
    }
    refresh_input_context_inner(shared_state, None, true);
}

/// Inspect the context again when the last attempt could not answer or a
/// host cleared either restriction without notifying the compartment sinks.
///
/// Runs from the key callbacks. `ContextProbe::Unknown` fails closed, while a
/// password `ProbeFailed` keeps a known answer or allows input until the retry;
/// hosts routinely refuse a synchronous read session while the document is
/// locked, so neither result may become permanent.
fn refresh_input_context_for_key(shared_state: &SharedState, context: Option<&ITfContext>) {
    let thread_mgr = shared_state.borrow().thread_mgr.clone();
    let context = crate::input_context::resolve_context(thread_mgr.as_ref(), context);
    let changed_context = !input_context_matches(shared_state, context.as_ref());
    let (cached_disabled, due) = {
        let st = shared_state.borrow();
        let context_identity = context.as_ref().map(|context| context.as_raw() as usize);
        let cached_disabled =
            st.input_context.block_reason() == Some(InputBlockReason::ContextDisabled);
        (
            cached_disabled,
            (cached_disabled || st.input_context.needs_retry())
                && st
                    .input_context_retry
                    .due(context_identity, st.client_id, Instant::now()),
        )
    };
    // These reads need no edit session. A restricted or unreadable answer
    // stays blocked without probing the input scope on each key.
    let refresh = changed_context
        || (due
            && (!cached_disabled
                || context.as_ref().is_some_and(|context| {
                    crate::input_context::context_block_reason(None, Some(context)).is_none()
                })));
    if !refresh {
        return;
    }
    // A different context must never inherit either a clear or a restricted
    // input scope. refresh_input_context still bounds synchronous probes; if
    // throttled, this context starts Unknown until its own probe can run.
    refresh_input_context(shared_state, context.as_ref());
}

pub(crate) fn same_com_object<T: Interface>(left: &T, right: &T) -> bool {
    left.as_raw() == right.as_raw()
        || match (
            left.cast::<windows::core::IUnknown>(),
            right.cast::<windows::core::IUnknown>(),
        ) {
            (Ok(left), Ok(right)) => left.as_raw() == right.as_raw(),
            _ => false,
        }
}

pub(crate) fn input_context_matches(
    shared_state: &SharedState,
    context: Option<&ITfContext>,
) -> bool {
    let previous = shared_state.borrow().input_context_source.clone();
    // QueryInterface can call back into the TIP; release RefCell borrows first.
    match (previous.as_ref(), context) {
        (Some(previous), Some(context)) => same_com_object(previous, context),
        (None, None) => true,
        _ => false,
    }
}

pub(crate) fn input_document_matches(
    shared_state: &SharedState,
    document: &ITfDocumentMgr,
) -> bool {
    let previous = shared_state.borrow().input_context_document_mgr.clone();
    previous.is_some_and(|previous| same_com_object(&previous, document))
}

/// A `KEYBOARD_DISABLED` / `EMPTYCONTEXT` compartment on the focused context
/// changed.
///
/// The host may have done this while a composition was already on screen, so a
/// context that just became sensitive has its preedit, candidate window and
/// native composition torn down here rather than at the next focus change.
pub(crate) fn apply_context_compartment_change(shared_state: &SharedState) {
    let (thread_mgr, context, previous) = {
        let st = shared_state.borrow();
        (
            st.thread_mgr.clone(),
            st.context_sink_context.clone(),
            st.input_context,
        )
    };
    let refreshed = crate::input_context::refresh_context_compartments(
        thread_mgr.as_ref(),
        context.as_ref(),
        previous,
    );
    let sensitive = apply_input_context_state(shared_state, context.as_ref(), refreshed);
    if sensitive && !previous.is_sensitive() {
        // Ends the composition through a queued write session; the document is
        // very likely still locked underneath this callback.
        reset_input_for_focus_change(shared_state);
    }
}

/// Drop whatever is still on screen for a context that has just been blocked.
///
/// Safe to call from `OnTestKeyDown` / `OnTestKeyUp`: the composition is ended
/// through a queued write session, never inside the callback, and the early
/// return keeps the common "blocked and nothing to clean" case free.
pub(crate) fn clear_input_for_blocked_context(shared_state: &SharedState) {
    let has_input = {
        let st = shared_state.borrow();
        st.composition.is_some() || st.panel_anchor.is_some() || st.ime_state.is_some()
    };
    if !has_input {
        return;
    }
    reset_input_for_focus_change(shared_state);
}

pub(crate) fn set_keyboard_open_state(shared_state: &SharedState, open: bool) {
    {
        let mut st = shared_state.borrow_mut();
        st.keyboard_open = open;
        st.modifier_tap_press = None;
    }
    if !open {
        reset_input_for_focus_change(shared_state);
    }
    let english_mode = shared_state.borrow().english_mode;
    update_language_bar_mode(shared_state, english_mode);
    sync_preserved_keys(shared_state);
}

/// Declare the thread compartments a keyboard TIP owns: the keyboard is open
/// and, unless the user already switched, in native (Chinese) conversion mode.
pub(crate) fn publish_initial_compartments(shared_state: &SharedState) {
    let (thread_mgr, client_id) = {
        let st = shared_state.borrow();
        (st.thread_mgr.clone(), st.client_id)
    };
    crate::input_context::set_keyboard_open(thread_mgr.as_ref(), client_id, true);
    shared_state.borrow_mut().keyboard_open = true;
    refresh_language_bar(shared_state);
}

/// `GUID_COMPARTMENT_KEYBOARD_OPENCLOSE` changed (system Ctrl+Space, the input
/// indicator). A closed keyboard stops composing and passes keys through.
pub(crate) fn apply_open_close_change(shared_state: &SharedState) {
    let (thread_mgr, current) = {
        let st = shared_state.borrow();
        (st.thread_mgr.clone(), st.keyboard_open)
    };
    let open = read_thread_compartment(thread_mgr.as_ref(), &GUID_COMPARTMENT_KEYBOARD_OPENCLOSE)
        .map(|value| value != 0);
    if let Some(open) = open {
        let previous =
            std::mem::replace(&mut shared_state.borrow_mut().observed_keyboard_open, open);
        if previous != open {
            keytao_core::rt_log!(Level::Info, "input", "keyboard_open_changed", open = open);
        }
    }
    let open = open.unwrap_or(true);
    if open == current {
        return;
    }
    set_keyboard_open_state(shared_state, open);
}

fn read_thread_compartment(thread_mgr: Option<&ITfThreadMgr>, guid: &GUID) -> Option<i32> {
    let manager = thread_mgr?.cast::<ITfCompartmentMgr>().ok()?;
    let value = unsafe {
        let compartment = manager.GetCompartment(guid).ok()?;
        compartment.GetValue().ok()?
    };
    if value.is_empty() {
        return None;
    }
    i32::try_from(&value).ok()
}

pub(crate) fn initialize_compartment_log(shared_state: &SharedState, thread_mgr: &ITfThreadMgr) {
    let open = crate::input_context::keyboard_is_open(Some(thread_mgr));
    let mode = read_thread_compartment(
        Some(thread_mgr),
        &GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION,
    );
    let mut st = shared_state.borrow_mut();
    st.observed_keyboard_open = open;
    st.observed_conversion_mode = mode.map(|mode| mode as u32);
}

/// `GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION` changed.
///
/// External hosts (e.g. uTools auto-English, browser URL bars, `im-select 0`)
/// can request temporary ASCII mode for the current context. Windows 11 TSF,
/// Chromium search/address bars and focus transitions also write
/// `TF_CONVERSIONMODE_NATIVE` on their own; never let those unsolicited native
/// writes override KeyTao's English mode into Chinese.
pub(crate) fn apply_conversion_mode_change(shared_state: &SharedState) {
    let (thread_mgr, self_write) = {
        let st = shared_state.borrow();
        (st.thread_mgr.clone(), st.writing_conversion_mode)
    };
    let ascii_mode = crate::input_context::conversion_mode_is_ascii(thread_mgr.as_ref());
    if let Some(mode) = read_thread_compartment(
        thread_mgr.as_ref(),
        &GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION,
    ) {
        let mode = mode as u32;
        let previous = shared_state
            .borrow_mut()
            .observed_conversion_mode
            .replace(mode);
        if previous != Some(mode) {
            keytao_core::rt_log!(
                Level::Info,
                "input",
                "conversion_mode_changed",
                mode = mode,
                ascii = mode & TF_CONVERSIONMODE_NATIVE == 0,
            );
        }
    }
    if self_write {
        return;
    }
    let Some(ascii_mode) = ascii_mode else {
        return;
    };
    apply_external_conversion_mode(shared_state, ascii_mode);
}

fn apply_external_conversion_mode(shared_state: &SharedState, ascii_mode: bool) {
    if ascii_mode {
        let (was_english, context_id, session) = {
            let st = shared_state.borrow();
            (
                st.english_mode,
                st.current_input_context_identity(),
                st.session(),
            )
        };
        if !was_english {
            reset_input_for_focus_change(shared_state);
        }
        {
            let mut st = shared_state.borrow_mut();
            st.host_ascii_override = Some(context_id);
            st.ascii_mode = true;
            st.english_mode = true;
            st.mode_synced = true;
        }
        let ime_state = session.and_then(|session| session.set_context_ascii_mode(Some(true)));
        let english_mode = if let Some(ime_state) = ime_state {
            let english_mode = ime_state.is_english_mode();
            let mut st = shared_state.borrow_mut();
            st.ascii_mode = ime_state.ascii_mode;
            st.english_mode = english_mode;
            st.store_ime_state(ime_state);
            st.host_ascii_override_pending = false;
            st.focus_state_refresh_pending = false;
            english_mode
        } else {
            let mut st = shared_state.borrow_mut();
            st.host_ascii_override_pending = true;
            st.focus_state_refresh_pending = true;
            true
        };
        update_language_bar_mode(shared_state, english_mode);
        sync_preserved_keys(shared_state);
        return;
    }

    let (had_host_ascii, mode_synced, current_english, language_bar, session) = {
        let mut st = shared_state.borrow_mut();
        let had_host_ascii = st.host_ascii_override.is_some();
        if had_host_ascii {
            st.clear_host_ascii_override_fields();
        }
        (
            had_host_ascii,
            st.mode_synced,
            st.english_mode,
            st.language_bar.clone(),
            st.session(),
        )
    };
    if !had_host_ascii {
        // Ignore unsolicited `TF_CONVERSIONMODE_NATIVE` writes from Windows /
        // host apps; if KeyTao is already synced in English mode, restore the
        // compartment so the OS indicator agrees with KeyTao.
        if mode_synced && current_english {
            if let Some(language_bar) = language_bar {
                with_conversion_mode_write_guard(shared_state, || {
                    language_bar.sync_input_mode_compartment(true);
                });
            }
        }
        return;
    }

    reset_input_for_focus_change(shared_state);
    let restored = session.and_then(|session| {
        let state = session.set_context_ascii_mode(None)?;
        let state = if state.schema_id.is_empty() {
            session.state()
        } else {
            state
        };
        (!state.schema_id.is_empty()).then_some(state)
    });
    let Some(ime_state) = restored else {
        shared_state.borrow_mut().focus_state_refresh_pending = true;
        return;
    };
    let english_mode = ime_state.is_english_mode();
    {
        let mut st = shared_state.borrow_mut();
        st.ascii_mode = ime_state.ascii_mode;
        st.english_mode = english_mode;
        st.mode_synced = true;
        st.store_ime_state(ime_state);
        st.focus_state_refresh_pending = false;
    }
    update_language_bar_mode(shared_state, english_mode);
    sync_preserved_keys(shared_state);
    if english_mode {
        if let Some(language_bar) = shared_state.borrow().language_bar.clone() {
            with_conversion_mode_write_guard(shared_state, || {
                language_bar.sync_input_mode_compartment(true);
            });
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum FreshBlockStatus {
    Allowed,
    Password,
    BlockedField,
}

/// Freshly inspect compartments, input scope, and native Edit/RichEdit
/// password state for voice shortcut / pre-write checks (Amendment 1 rule 4).
/// Never relies on a cached `ContextProbe::Clear`.
pub(crate) fn inspect_voice_fresh_block(
    shared_state: &SharedState,
    context: &ITfContext,
) -> FreshBlockStatus {
    let same_context = input_context_matches(shared_state, Some(context));
    let (thread_mgr, client_id, keyboard_open, previous) = {
        let st = shared_state.borrow();
        (
            st.thread_mgr.clone(),
            st.client_id,
            st.keyboard_open,
            same_context.then_some(st.input_context),
        )
    };
    let focus_hwnd = unsafe { GetFocus() };
    if crate::input_context::is_native_password_window(focus_hwnd) {
        return FreshBlockStatus::Password;
    }
    if !keyboard_open || !crate::input_context::keyboard_is_open(thread_mgr.as_ref()) {
        return FreshBlockStatus::BlockedField;
    }
    let (inspected, _) = inspect_context(thread_mgr.as_ref(), Some(context), client_id);
    let merged = merge_probe_failed_state(previous, inspected);
    if merged.password == ContextProbe::Restricted {
        return FreshBlockStatus::Password;
    }
    if merged.is_sensitive() {
        return FreshBlockStatus::BlockedField;
    }
    FreshBlockStatus::Allowed
}

pub(crate) fn input_is_blocked_fresh(shared_state: &SharedState, context: &ITfContext) -> bool {
    inspect_voice_fresh_block(shared_state, context) != FreshBlockStatus::Allowed
}

/// True when neither the context nor the system state allows composing.
pub(crate) fn input_is_blocked(shared_state: &SharedState, context: Option<&ITfContext>) -> bool {
    // OnKeyUp and candidate clicks do not all pass through OnTestKeyDown.
    // Validate their supplied context too before consulting any cached policy.
    refresh_input_context_for_key(shared_state, context);
    let reason = input_block_reason(shared_state, context);
    if let Some(reason) = reason {
        append_input_blocked_diagnostic(reason, context);
        return true;
    }
    false
}

fn input_block_reason(
    shared_state: &SharedState,
    context: Option<&ITfContext>,
) -> Option<InputBlockReason> {
    if context.is_some() && !input_context_matches(shared_state, context) {
        return Some(InputBlockReason::ProbeFailed);
    }
    let (thread_mgr, keyboard_open, cached_reason) = {
        let st = shared_state.borrow();
        (
            st.thread_mgr.clone(),
            st.keyboard_open,
            st.input_context.block_reason(),
        )
    };
    if !keyboard_open {
        return Some(InputBlockReason::KeyboardClosed);
    }
    cached_reason
        .or_else(|| crate::input_context::context_block_reason(thread_mgr.as_ref(), context))
}

fn append_input_blocked_diagnostic(reason: InputBlockReason, context: Option<&ITfContext>) {
    append_diagnostic(format!(
        "input blocked reason={} ctx=0x{:x}",
        reason.diagnostic_name(),
        context.map_or(0, |context| context.as_raw() as usize),
    ));
}

pub(crate) fn store_layout_sink(shared_state: &SharedState, registration: LayoutSinkRegistration) {
    let previous = shared_state.borrow_mut().layout_sink.replace(registration);
    drop_layout_sink(previous);
}

pub(crate) fn clear_layout_sink(shared_state: &SharedState) {
    let previous = shared_state.borrow_mut().layout_sink.take();
    drop_layout_sink(previous);
}

pub(crate) fn layout_sink_context(shared_state: &SharedState) -> Option<ITfContext> {
    shared_state
        .borrow()
        .layout_sink
        .as_ref()
        .map(|registration| registration.context.clone())
}

fn drop_layout_sink(registration: Option<LayoutSinkRegistration>) {
    let Some(registration) = registration else {
        return;
    };
    unsafe {
        let _ = registration.source.UnadviseSink(registration.cookie);
    }
    drop(registration.sink);
}

pub(crate) fn store_compartment_sink(
    shared_state: &SharedState,
    registration: CompartmentSinkRegistration,
) {
    shared_state
        .borrow_mut()
        .compartment_sinks
        .push(registration);
}

pub(crate) fn clear_compartment_sinks(shared_state: &SharedState) {
    let registrations = std::mem::take(&mut shared_state.borrow_mut().compartment_sinks);
    unadvise_all(registrations);
}

/// True when the context sinks are already advised on exactly this context, so
/// a refresh does not have to churn the registrations.
pub(crate) fn context_compartment_sinks_cover(
    shared_state: &SharedState,
    context: Option<&ITfContext>,
) -> bool {
    let st = shared_state.borrow();
    match (st.context_sink_context.as_ref(), context) {
        // COM identity: the same context handed out twice is the same pointer.
        (Some(advised), Some(wanted)) => advised.as_raw() == wanted.as_raw(),
        (None, None) => true,
        _ => false,
    }
}

pub(crate) fn store_context_compartment_sinks(
    shared_state: &SharedState,
    context: Option<ITfContext>,
    registrations: Vec<CompartmentSinkRegistration>,
) {
    let previous = {
        let mut st = shared_state.borrow_mut();
        st.context_sink_context = context;
        std::mem::replace(&mut st.context_compartment_sinks, registrations)
    };
    unadvise_all(previous);
}

/// Unadvise the focused context's compartment sinks and forget the context.
///
/// The registration keeps a reference to a host object, so it must not outlive
/// the focus that created it.
pub(crate) fn clear_context_compartment_sinks(shared_state: &SharedState) {
    let registrations = {
        let mut st = shared_state.borrow_mut();
        st.context_sink_context = None;
        std::mem::take(&mut st.context_compartment_sinks)
    };
    unadvise_all(registrations);
}

fn unadvise_all(registrations: Vec<CompartmentSinkRegistration>) {
    for registration in registrations {
        unsafe {
            let _ = registration.source.UnadviseSink(registration.cookie);
        }
    }
}

/// Recover a failed initial registration and republish the current mode on
/// focus. Never remove/re-add a healthy item: only the first INPUTMODE item is
/// shown by Windows, and another service may own other entries in the manager.
pub(crate) fn refresh_language_bar(shared_state: &SharedState) {
    let (thread_mgr, client_id, english_mode, keyboard_open, existing) = {
        let mut st = shared_state.borrow_mut();
        if !st.language_bar_enabled || st.language_bar_refreshing {
            return;
        }
        let Some(thread_mgr) = st.thread_mgr.clone() else {
            return;
        };
        st.language_bar_refreshing = true;
        (
            thread_mgr,
            st.client_id,
            st.english_mode,
            st.keyboard_open,
            st.language_bar.clone(),
        )
    };
    struct RefreshGuard(SharedState);
    impl Drop for RefreshGuard {
        fn drop(&mut self) {
            self.0.borrow_mut().language_bar_refreshing = false;
        }
    }
    let _refresh_guard = RefreshGuard(Rc::clone(shared_state));
    let show_tray_mode_indicator = with_current_theme(|theme| theme.ui.show_tray_mode_indicator);
    let language_bar = match existing {
        Some(item) => item,
        None => {
            // AddItem can synchronously call TSF sinks. The guard above prevents
            // a nested focus event from registering a second button, without
            // keeping a RefCell borrow alive across the COM call.
            let item = match LanguageBarItem::add(
                &thread_mgr,
                client_id,
                Rc::downgrade(shared_state),
                english_mode,
                keyboard_open,
                show_tray_mode_indicator,
            ) {
                Ok(item) => item,
                Err(error) => {
                    let code = error.code();
                    let changed = shared_state
                        .borrow_mut()
                        .language_bar_add_error
                        .replace(code)
                        != Some(code);
                    if changed {
                        keytao_core::rt_log!(
                            Level::Info,
                            "error",
                            "language_bar_add",
                            hresult = format!("0x{:08X}", code.0 as u32),
                            msg = error.to_string()
                        );
                    }
                    return;
                }
            };
            let still_active = {
                let mut st = shared_state.borrow_mut();
                st.language_bar_add_error = None;
                let active = st.language_bar_enabled
                    && st.thread_mgr.as_ref() == Some(&thread_mgr)
                    && st.client_id == client_id;
                if active {
                    st.language_bar = Some(item.clone());
                }
                active
            };
            if !still_active {
                // Deactivate may also arrive from a synchronous TSF callback.
                item.remove();
                return;
            }
            item
        }
    };
    let (english_mode, keyboard_open, mode_synced) = {
        let st = shared_state.borrow();
        (st.english_mode, st.keyboard_open, st.mode_synced)
    };
    // Avoid overwriting an existing host conversion compartment with the
    // cold-start Chinese default before the engine has synchronized the actual
    // global mode; still initialize an empty compartment on fresh activation.
    let sync_compartment = mode_synced
        || crate::input_context::conversion_mode_is_ascii(Some(&thread_mgr)).is_none();
    with_conversion_mode_write_guard(shared_state, || {
        language_bar.refresh_mode(
            english_mode,
            keyboard_open,
            show_tray_mode_indicator,
            sync_compartment,
        );
    });
}

pub(crate) fn update_language_bar_mode(shared_state: &SharedState, english_mode: bool) {
    let (language_bar, keyboard_open) = {
        let st = shared_state.borrow();
        (st.language_bar.clone(), st.keyboard_open)
    };
    if let Some(language_bar) = language_bar {
        with_conversion_mode_write_guard(shared_state, || {
            language_bar.update_mode(
                english_mode,
                keyboard_open,
                with_current_theme(|theme| theme.ui.show_tray_mode_indicator),
            );
        });
    }
}

#[cfg(test)]
#[path = "language_bar_lifecycle_tests.rs"]
mod language_bar_lifecycle_tests;

pub(crate) fn set_english_mode_from_language_bar(shared_state: &SharedState, english_mode: bool) {
    let reopen_keyboard = !english_mode && !shared_state.borrow().keyboard_open;
    reset_input_for_focus_change(shared_state);
    poll_engine_builds(shared_state);
    let session = shared_state.borrow().session();
    let ime_state = session.as_ref().map(|session| {
        session
            .set_english_mode(english_mode)
            .unwrap_or_else(|error| {
                keytao_core::rt_log!(Level::Info, "error", "set_english_mode", msg = error);
                session.state()
            })
    });
    let english_mode = ime_state
        .as_ref()
        .map_or(english_mode, ImeState::is_english_mode);
    {
        let mut state = shared_state.borrow_mut();
        state.clear_host_ascii_override_fields();
        state.ascii_mode = ime_state.as_ref().is_some_and(|state| state.ascii_mode);
        state.english_mode = english_mode;
        state.mode_synced = true;
        match ime_state {
            Some(ime) => {
                state.store_ime_state(ime);
            }
            None => {
                state.ime_state = None;
            }
        }
    }
    if session.is_none() {
        start_engine_warmup(shared_state);
    }
    if reopen_keyboard {
        let (thread_mgr, client_id) = {
            let st = shared_state.borrow();
            (st.thread_mgr.clone(), st.client_id)
        };
        crate::input_context::set_keyboard_open(thread_mgr.as_ref(), client_id, true);
        apply_open_close_change(shared_state);
    }
    update_language_bar_mode(shared_state, english_mode);
    sync_preserved_keys(shared_state);
}

fn allow_candidate_window_for_state(
    ime_state: &ImeState,
    ui_allowed: bool,
    allow_fallback_window: bool,
    hide_candidate_panel: bool,
    has_deployment_hint: bool,
) -> bool {
    let loading_only = ime_state.prediction_loading
        && ime_state.preedit.is_empty()
        && ime_state.candidates.is_empty();
    let allowed_by_host = if loading_only {
        allow_fallback_window
    } else {
        ui_allowed
    };
    allowed_by_host
        && (!hide_candidate_panel
            || ime_state.is_package_switcher()
            || ime_state.prediction
            || ime_state.prediction_loading
            || has_deployment_hint)
}

pub(crate) fn update_ime_windows(
    shared_state: &SharedState,
    ime_state: &ImeState,
    document_mgr: Option<&ITfDocumentMgr>,
    caret: Option<(CaretPosition, CaretSource)>,
    show_mode_hint: bool,
    embedded: bool,
) -> bool {
    let (deployment_hint, input_generation) = {
        let st = shared_state.borrow();
        (
            keytao_core::DeploymentState::visible_hint(
                st.deployment_hint.as_deref(),
                !ime_state.candidates.is_empty(),
            )
            .map(str::to_owned),
            st.input_generation,
        )
    };
    let hint_state = deployment_hint.as_deref().map(|hint| {
        let mut state = ImeState::empty();
        state.candidates.push(keytao_core::Candidate {
            text: hint.to_string(),
            comment: None,
            ..keytao_core::Candidate::default()
        });
        state
    });
    let ime_state = hint_state.as_ref().unwrap_or(ime_state);
    let (thread_mgr, allow_fallback_window) = {
        let st = shared_state.borrow();
        let uiless = host_is_uiless(&st);
        (st.thread_mgr.clone(), !uiless)
    };
    let ui_allowed = with_detached_candidate_ui(shared_state, |candidate_ui| {
        let allow = candidate_ui.update(
            thread_mgr.as_ref(),
            document_mgr,
            ime_state,
            allow_fallback_window,
        );
        let host_allows_window = candidate_ui.host_allows_window();
        let mut st = shared_state.borrow_mut();
        if st.input_generation != input_generation
            || (st.ime_state.is_none() && st.deployment_hint.is_none())
        {
            drop(st);
            candidate_ui.end();
            None
        } else {
            let host_allows_changed = host_allows_window.is_some_and(|allows| {
                std::mem::replace(&mut st.host_allows_ui_window, allows) != allows
            });
            Some((allow, !host_is_uiless(&st), host_allows_changed))
        }
    });
    if ui_allowed.is_some_and(|(_, _, changed)| changed) {
        sync_preserved_keys(shared_state);
    }
    let allow_candidate_window = ui_allowed.is_some_and(|(allowed, allow_fallback_window, _)| {
        allow_candidate_window_for_state(
            ime_state,
            allowed,
            allow_fallback_window,
            with_current_theme(|theme| theme.ui.hide_candidate_panel),
            deployment_hint.is_some(),
        )
    });
    {
        let st = shared_state.borrow();
        if st.input_generation != input_generation
            || (st.ime_state.is_none() && st.deployment_hint.is_none())
        {
            return true;
        }
    }
    keytao_core::rt_log!(
        Level::Verbose,
        "ui",
        "candidate_window_policy",
        allowed = allow_candidate_window,
        caret_source = format!("{:?}", caret.map(|(_, source)| source)),
    );
    let weak_state = Rc::downgrade(shared_state);
    with_detached_windows(shared_state, false, |candidate_win, mode_hint_win| {
        let show = deployment_hint.is_some()
            || !ime_state.candidates.is_empty()
            || !ime_state.preedit.is_empty()
            || ime_state.prediction_loading;
        let (theme, font_generation) = current_theme_font_state();
        let font_changed = shared_state.borrow().applied_font_generation != font_generation;
        if font_changed {
            let family = theme.font.effective_family.as_deref();
            let file = theme.font.effective_file.as_deref();
            let index = theme.font.effective_index;
            if !show && !show_mode_hint {
                // Nothing is being composed: drop all renderers and the static cache so
                // no old/deleted font mapping stays open and a re-import loads fresh.
                candidate_win.drop_renderer();
                mode_hint_win.drop_renderer();
                crate::panel::clear_font_cache();
            } else {
                candidate_win.drop_renderer_if_stale(family, file, index);
                mode_hint_win.drop_renderer_if_stale(family, file, index);
                candidate_win.drop_renderer_if_failed();
                mode_hint_win.drop_renderer_if_failed();
                crate::panel::drop_font_cache_if_stale(family, file, index);
            }
            shared_state.borrow_mut().applied_font_generation = font_generation;
        }
        if show && allow_candidate_window {
            if let Some((caret, source)) = caret {
                if candidate_win.show(
                    ime_state,
                    caret.x,
                    caret.top,
                    caret.y,
                    caret.owner_hwnd,
                    &weak_state,
                    embedded,
                    deployment_hint.as_deref(),
                ) {
                    let mut st = shared_state.borrow_mut();
                    st.last_shown_caret = Some(caret);
                    st.last_shown_caret_source = Some(source);
                }
            }
        } else {
            candidate_win.hide();
            let mut st = shared_state.borrow_mut();
            st.last_shown_caret = None;
            st.last_shown_caret_source = None;
            st.shown_correction_anchor = None;
        }
        let caret_source = caret.map(|(_, source)| source);
        let retry_armed = shared_state.borrow().caret_retry_armed;
        if caret_source == Some(CaretSource::Probe) {
            {
                let mut st = shared_state.borrow_mut();
                st.caret_retry_armed = true;
                st.caret_retry_active = false;
            }
            candidate_win.disarm_caret_reprobe();
        } else if should_start_caret_reprobe(
            retry_armed,
            caret_source,
            (show && allow_candidate_window) || show_mode_hint,
        ) {
            {
                let mut st = shared_state.borrow_mut();
                st.caret_retry_armed = true;
                st.caret_retry_active = true;
            }
            if !candidate_win.arm_caret_reprobe(&weak_state) {
                let mut st = shared_state.borrow_mut();
                st.caret_retry_armed = false;
                st.caret_retry_active = false;
            }
        }
        if let Some((caret, _)) = caret.filter(|(_, source)| {
            deployment_hint.is_none()
                && show_mode_hint
                && !matches!(
                    source,
                    CaretSource::Clipped | CaretSource::View | CaretSource::Window
                )
        }) {
            mode_hint_win.show_mode_hint(
                ime_state,
                caret.x,
                caret.y,
                caret.owner_hwnd,
                &weak_state,
            );
        }
    })
    .is_some()
}

fn should_start_caret_reprobe(armed: bool, source: Option<CaretSource>, visible: bool) -> bool {
    !armed && visible && should_arm_caret_reprobe(source)
}

pub(crate) fn user_data_dir() -> Option<&'static Path> {
    static USER_DATA_DIR: OnceLock<Option<PathBuf>> = OnceLock::new();
    USER_DATA_DIR.get_or_init(default_user_data_dir).as_deref()
}

pub(crate) fn deployment_key_pressed(
    shared_state: &SharedState,
    context: Option<&ITfContext>,
) -> bool {
    let input_generation = {
        let mut st = shared_state.borrow_mut();
        if let Some(root) = user_data_dir() {
            st.deployment_state.key_pressed(root);
        }
        if let Some(context) = context {
            st.key_context = Some(context.clone());
        }
        st.input_generation
    };
    refresh_deployment_hint(shared_state);
    shared_state.borrow().input_generation == input_generation
}

pub(crate) fn poll_deployment_hint(shared_state: &SharedState) {
    let ready = shared_state.try_borrow().is_ok_and(|st| {
        !st.ime_write_session_active
            && !st.caret_probe_session_in_progress
            && st.candidate_win.is_some()
            && st.deployment_hint.is_some()
    });
    if !ready {
        return;
    }
    poll_engine_builds(shared_state);
    start_reload_if_needed(shared_state);
    refresh_deployment_hint(shared_state);
}

pub(crate) fn refresh_deployment_hint(shared_state: &SharedState) {
    let (has_hint, changed, context, has_candidates) = {
        let mut st = shared_state.borrow_mut();
        let hint = user_data_dir().and_then(|root| {
            keytao_core::DeploymentState::display_hint(root, st.deployment_state.hint(root))
        });
        let changed = st.deployment_hint != hint;
        st.deployment_hint = hint;
        if changed {
            st.last_shown_caret = None;
        }
        (
            st.deployment_hint.is_some(),
            changed,
            st.key_context.clone().or_else(|| st.panel_context.clone()),
            st.ime_state.as_ref().is_some_and(|state| {
                !state.preedit.is_empty()
                    || !state.candidates.is_empty()
                    || state.prediction_loading
            }),
        )
    };
    if !has_hint && !changed {
        return;
    }
    if changed {
        sync_preserved_keys(shared_state);
    }
    if !has_hint && !has_candidates {
        hide_candidate_window(shared_state);
    } else if let Some(context) = context {
        crate::key_event_sink::reposition_ime_windows(shared_state, &context, false);
    }
    let weak_state = Rc::downgrade(shared_state);
    let _ = with_detached_windows(shared_state, false, |candidate_win, _| {
        let active = shared_state.borrow().deployment_hint.is_some();
        candidate_win.set_deployment_hint_polling(&weak_state, active);
    });
}

pub(crate) fn host_is_uiless(state: &TsfState) -> bool {
    state.activation_flags & TF_TMAE_UIELEMENTENABLEDONLY != 0
        || state.thread_mgr_flags & TF_TMF_UIELEMENTENABLEDONLY != 0
        || !state.host_allows_ui_window
}

pub(crate) fn hide_ime_windows(shared_state: &SharedState) {
    {
        let mut st = shared_state.borrow_mut();
        st.panel_context = None;
        st.pending_window_update = None;
        st.caret_rearm_pending = false;
        st.last_shown_caret = None;
        st.last_shown_caret_source = None;
        st.shown_correction_anchor = None;
        st.pending_accessible_correction = None;
        st.prediction_gate.clear();
        st.layout_reposition_pending = false;
        st.caret_retry_armed = false;
        st.caret_retry_active = false;
    }
    clear_layout_sink(shared_state);
    with_detached_candidate_ui(shared_state, CandidateUiManager::end);
    let _ = with_detached_windows(shared_state, true, |candidate_win, mode_hint_win| {
        candidate_win.hide();
        mode_hint_win.hide();
        let (_, font_generation) = current_theme_font_state();
        if shared_state.borrow().applied_font_generation != font_generation {
            candidate_win.drop_renderer();
            mode_hint_win.drop_renderer();
            crate::panel::clear_font_cache();
            shared_state.borrow_mut().applied_font_generation = font_generation;
        }
        if shared_state.borrow().deployment_hint.is_none() {
            candidate_win.set_deployment_hint_polling(&Rc::downgrade(shared_state), false);
        }
    });
}

pub(crate) fn defer_ime_ui_hide(shared_state: &SharedState) {
    let mut st = shared_state.borrow_mut();
    st.session_reset_pending = true;
    st.deployment_state.reset_input();
    st.deployment_hint = None;
    st.panel_context = None;
    st.pending_window_update = None;
    st.windows_dirty = true;
    st.windows_hide_pending = true;
}

pub(crate) fn post_pending_ime_ui(shared_state: &SharedState) {
    let posted = shared_state
        .borrow()
        .candidate_win
        .as_ref()
        .is_some_and(crate::candidate_win::CandidateWindow::post_pending_ime_ui);
    if !posted {
        flush_pending_ime_ui(shared_state);
    }
}

pub(crate) fn flush_pending_ime_ui(shared_state: &SharedState) {
    let (hide_pending, rearm_pending, preserved_sync_pending) = {
        let mut st = shared_state.borrow_mut();
        // A failed PostMessage may reach this fallback from DoEditSession.
        // Keep the queued work until the document lock has been released;
        // accessibility and window calls can synchronously reenter the host.
        if st.ime_write_session_active
            || st.caret_probe_session_in_progress
            || st.voice_edit_session_active
        {
            st.windows_dirty = true;
            return;
        }
        st.windows_dirty = false;
        (
            std::mem::take(&mut st.windows_hide_pending),
            std::mem::take(&mut st.caret_rearm_pending),
            std::mem::take(&mut st.preserved_keys_sync_pending),
        )
    };
    if hide_pending {
        hide_ime_windows(shared_state);
    }
    crate::key_event_sink::flush_pending_composition_ends(shared_state);
    crate::key_event_sink::flush_pending_commit_retry(shared_state);
    crate::key_event_sink::flush_pending_ime_apply(shared_state);
    crate::key_event_sink::flush_pending_window_update(shared_state);
    crate::voice_win::on_composition_state_changed(shared_state);
    crate::voice_win::sync_voice_window_if_dirty(shared_state);
    if preserved_sync_pending {
        sync_preserved_keys(shared_state);
    }
    if rearm_pending && !hide_pending {
        rearm_caret_reprobe(shared_state);
    }
}

pub(crate) fn request_caret_reprobe_rearm(shared_state: &SharedState) {
    shared_state.borrow_mut().caret_rearm_pending = true;
    post_pending_ime_ui(shared_state);
}

pub(crate) fn rearm_caret_reprobe(shared_state: &SharedState) {
    let weak_state = Rc::downgrade(shared_state);
    let _ = with_detached_windows(shared_state, false, |candidate_win, _mode_hint_win| {
        let active = {
            let mut st = shared_state.borrow_mut();
            if crate::candidate_win::caret_retry_delay_ms(st.caret_retry_attempts).is_none() {
                st.caret_retry_active = false;
            }
            st.caret_retry_active
        };
        if active && !candidate_win.arm_caret_reprobe(&weak_state) {
            let mut st = shared_state.borrow_mut();
            st.caret_retry_armed = false;
            st.caret_retry_active = false;
        }
    });
}

pub(crate) fn stop_caret_reprobe(shared_state: &SharedState) {
    shared_state.borrow_mut().caret_retry_active = false;
    let _ = with_detached_windows(shared_state, false, |candidate_win, _mode_hint_win| {
        candidate_win.disarm_caret_reprobe();
    });
}

pub(crate) fn schedule_layout_reposition(shared_state: &SharedState) {
    let weak_state = Rc::downgrade(shared_state);
    let armed = with_detached_windows(shared_state, false, |candidate_win, _mode_hint_win| {
        candidate_win.arm_layout_reposition(&weak_state)
    });
    if armed != Some(true) {
        shared_state.borrow_mut().layout_reposition_pending = false;
    }
}

pub(crate) fn reset_input_for_focus_change(shared_state: &SharedState) {
    crate::voice_win::cancel_voice_for_focus_change(shared_state);
    let (anchor, client_id) = {
        let mut st = shared_state.borrow_mut();
        st.prediction_poll_ticks = 0;
        st.prediction_context = None;
        st.preserved_repeat.clear();
        st.probe_failed_retry.clear();
        (st.panel_anchor.take(), st.client_id)
    };
    let _ = with_detached_windows(shared_state, false, |win, _| {
        win.disarm_prediction_poll();
        win.disarm_chord_repeat_poll();
        win.disarm_probe_retry();
    });
    let active_composition = take_active_composition(shared_state);
    if let Some(anchor) = anchor {
        request_panel_anchor_end(shared_state, anchor, client_id);
    }
    if let Some((context, composition, client_id)) = active_composition {
        end_composition_now(shared_state, &context, composition, client_id);
    }
    hide_ime_windows(shared_state);
}

/// Try synchronous cleanup before the host stops pumping edit sessions.
pub(crate) fn terminate_input_now(shared_state: &SharedState) {
    crate::voice_win::cancel_voice_for_focus_change(shared_state);
    let (anchor, client_id) = {
        let mut st = shared_state.borrow_mut();
        st.preserved_repeat.clear();
        st.probe_failed_retry.clear();
        (st.panel_anchor.take(), st.client_id)
    };
    let _ = with_detached_windows(shared_state, false, |win, _| {
        win.disarm_chord_repeat_poll();
        win.disarm_probe_retry();
    });
    let active_composition = take_active_composition(shared_state);
    if let Some(anchor) = anchor {
        request_panel_anchor_end(shared_state, anchor, client_id);
    }
    if let Some((context, composition, client_id)) = active_composition {
        end_composition_now(shared_state, &context, composition, client_id);
    }
    // The thread may stop pumping the committed compositions' queued ends too.
    for pending in &mut shared_state.borrow_mut().pending_composition_ends {
        if !pending.exhausted {
            pending.queued = false;
            pending.retry_after = None;
        }
    }
    crate::key_event_sink::flush_pending_composition_ends(shared_state);
    hide_ime_windows(shared_state);
}

/// End only the native positioning anchor. Its range never owned any text.
pub(crate) fn request_panel_anchor_end(
    shared_state: &SharedState,
    anchor: PanelAnchor,
    _client_id: u32,
) {
    crate::key_event_sink::queue_panel_anchor_end(shared_state, anchor);
    crate::key_event_sink::flush_pending_composition_ends(shared_state);
}

fn take_active_composition(
    shared_state: &SharedState,
) -> Option<(ITfContext, ITfComposition, u32)> {
    let mut st = shared_state.borrow_mut();
    st.deferred_keys.reset();
    st.deferred_context = None;
    st.claimed_key = None;
    st.input_generation = st.input_generation.wrapping_add(1);
    st.pending_commit_retry = None;
    st.pending_ime_apply = None;
    let modifier_pending = st.modifier_tap_press.take().is_some();
    st.session_reset_pending = true;
    st.deployment_state.reset_input();
    st.deployment_hint = None;
    let active_composition = st
        .composition
        .take()
        .zip(st.composition_context.take())
        .map(|(composition, context)| (context, composition, st.client_id));
    st.ime_state = None;
    st.panel_context = None;
    st.prediction_poll_ticks = 0;
    st.prediction_context = None;
    st.last_caret = None;
    st.last_shown_caret = None;
    st.shown_correction_anchor = None;
    st.pending_accessible_correction = None;
    st.prediction_gate.clear();
    st.layout_reposition_pending = false;
    st.caret_retry_attempts = 0;
    st.caret_retry_armed = false;
    st.caret_retry_active = false;
    st.caret_retry_mode_hint = false;
    st.caret_rearm_pending = false;
    st.composition_in_flight = None;
    st.composition_clear_pending = false;
    st.pending_window_update = None;
    // The panel is about to be hidden, so no click can still be pending; the
    // stale context must not keep the host object alive.
    st.key_context = None;
    drop(st);
    append_diagnostic(format!(
        "focus reset cleared modifier_pending={}",
        u8::from(modifier_pending)
    ));
    active_composition
}

pub(crate) fn clear_input_after_composition_terminated(
    shared_state: &SharedState,
    terminated: Option<&ITfComposition>,
) {
    let Some(terminated) = terminated else {
        append_diagnostic("composition terminated identity_match=0 cleared=0");
        return;
    };
    let terminated_identity = terminated.as_raw() as usize;
    if let Some(pending) =
        crate::key_event_sink::take_pending_composition_end(shared_state, terminated_identity)
    {
        // A failed old EndComposition can finish after a different input frame
        // became active. Release only that old handle, not the new Rime state.
        let needs_terminated_cleanup = !pending.has_terminated_range();
        drop(pending);
        if needs_terminated_cleanup {
            crate::key_event_sink::queue_terminated_preedit_cleanup(shared_state, terminated);
            post_pending_ime_ui(shared_state);
        }
        append_diagnostic("composition terminated pending_cleanup=1 cleared=0");
        return;
    }
    let policy = {
        let st = shared_state.borrow();
        if !crate::composition_rules::should_clear_terminated_composition(
            st.composition
                .as_ref()
                .map(|composition| composition.as_raw() as usize),
            terminated_identity,
        ) {
            append_diagnostic("composition terminated stale_identity=1 cleared=0");
            return;
        }
        termination_policy(st.composition_in_flight, terminated_identity)
    };
    if policy == TerminationPolicy::Ignore {
        append_diagnostic("composition terminated identity_match=1 cleared=0");
        return;
    }
    crate::key_event_sink::queue_terminated_preedit_cleanup(shared_state, terminated);

    let (in_write_session, modifier_pending, panel_anchor, client_id) = {
        let mut st = shared_state.borrow_mut();
        st.input_generation = st.input_generation.wrapping_add(1);
        st.pending_commit_retry = None;
        st.pending_ime_apply = None;
        let in_write_session = st.ime_write_session_active;
        st.deferred_keys.reset();
        st.deferred_context = None;
        st.claimed_key = None;
        let modifier_pending = st.modifier_tap_press.take().is_some();
        st.session_reset_pending = true;
        st.composition = None;
        st.composition_context = None;
        st.panel_context = None;
        st.ime_state = None;
        st.last_caret = None;
        st.last_shown_caret = None;
        st.last_shown_caret_source = None;
        st.shown_correction_anchor = None;
        st.pending_accessible_correction = None;
        st.prediction_gate.clear();
        st.layout_reposition_pending = false;
        st.caret_retry_attempts = 0;
        st.caret_retry_armed = false;
        st.caret_retry_active = false;
        st.caret_retry_mode_hint = false;
        st.pending_window_update = None;
        st.composition_clear_pending = in_write_session;
        if in_write_session {
            st.windows_dirty = true;
            st.windows_hide_pending = true;
        }
        (
            in_write_session,
            modifier_pending,
            st.panel_anchor.take(),
            st.client_id,
        )
    };
    if let Some(anchor) = panel_anchor {
        request_panel_anchor_end(shared_state, anchor, client_id);
    }
    append_diagnostic(format!(
        "composition terminated identity_match=0 cleared=1 modifier_pending={}",
        u8::from(modifier_pending)
    ));
    if !in_write_session {
        hide_ime_windows(shared_state);
    }
    post_pending_ime_ui(shared_state);
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum TerminationPolicy {
    Ignore,
    Clear,
}

fn termination_policy(
    composition_in_flight: Option<usize>,
    terminated_identity: usize,
) -> TerminationPolicy {
    if composition_in_flight == Some(terminated_identity) {
        TerminationPolicy::Ignore
    } else {
        TerminationPolicy::Clear
    }
}

fn end_composition_now(
    shared_state: &SharedState,
    context: &ITfContext,
    composition: ITfComposition,
    _client_id: u32,
) {
    crate::key_event_sink::defer_failed_composition_end(shared_state, context, &composition, true);
    crate::key_event_sink::flush_pending_composition_ends(shared_state);
}

pub(crate) fn hide_candidate_window(shared_state: &SharedState) {
    {
        let mut st = shared_state.borrow_mut();
        st.panel_context = None;
        st.pending_window_update = None;
        st.caret_rearm_pending = false;
        st.last_shown_caret = None;
        st.last_shown_caret_source = None;
        st.shown_correction_anchor = None;
        st.pending_accessible_correction = None;
        st.layout_reposition_pending = false;
        st.caret_retry_armed = false;
        st.caret_retry_active = false;
    }
    with_detached_candidate_ui(shared_state, CandidateUiManager::end);
    let _ = with_detached_windows(shared_state, true, |candidate_win, _mode_hint_win| {
        candidate_win.hide();
    });
}

/// Dismiss a stale or aborted inline correction: clear cached prediction state,
/// invalidate any shown correction anchor, mark the engine session for reset,
/// hide the candidate window, and immediately apply the reset when possible.
pub(crate) fn clear_stale_correction_session(shared_state: &SharedState) {
    {
        let mut st = shared_state.borrow_mut();
        st.ime_state = None;
        st.shown_correction_anchor = None;
        st.pending_accessible_correction = None;
        st.prediction_gate.clear();
        st.prediction_poll_ticks = 0;
        st.prediction_context = None;
        st.session_reset_pending = true;
    }
    hide_candidate_window(shared_state);
    let _ = apply_pending_session_reset(shared_state);
}

pub(crate) fn with_detached_windows<R>(
    shared_state: &SharedState,
    hide_request: bool,
    mut f: impl FnMut(
        &mut crate::candidate_win::CandidateWindow,
        &mut crate::candidate_win::CandidateWindow,
    ) -> R,
) -> Option<R> {
    fn run<R, F>(
        shared_state: &SharedState,
        hide_request: bool,
        f: &mut F,
        allow_followup: bool,
    ) -> Option<R>
    where
        F: FnMut(
            &mut crate::candidate_win::CandidateWindow,
            &mut crate::candidate_win::CandidateWindow,
        ) -> R,
    {
        let (mut candidate_win, mut mode_hint_win) = {
            let mut st = shared_state.borrow_mut();
            let Some(candidate_win) = st.candidate_win.take() else {
                st.windows_dirty = true;
                st.windows_hide_pending |= hide_request;
                return None;
            };
            let Some(mode_hint_win) = st.mode_hint_win.take() else {
                st.candidate_win = Some(candidate_win);
                st.windows_dirty = true;
                st.windows_hide_pending |= hide_request;
                return None;
            };
            (candidate_win, mode_hint_win)
        };

        let result = f(&mut candidate_win, &mut mode_hint_win);

        let (rerun, hide_pending, has_pending_update) = {
            let mut st = shared_state.borrow_mut();
            debug_assert!(st.candidate_win.is_none());
            debug_assert!(st.mode_hint_win.is_none());
            st.candidate_win = Some(candidate_win);
            st.mode_hint_win = Some(mode_hint_win);
            (
                st.windows_dirty,
                st.windows_hide_pending,
                st.pending_window_update.is_some(),
            )
        };

        if hide_pending || has_pending_update {
            flush_pending_ime_ui(shared_state);
        } else if rerun && allow_followup {
            shared_state.borrow_mut().windows_dirty = false;
            let _ = run(shared_state, false, f, false);
        }
        Some(result)
    }

    run(shared_state, hide_request, &mut f, true)
}

fn with_detached_candidate_ui<R>(
    shared_state: &SharedState,
    f: impl FnOnce(&mut CandidateUiManager) -> R,
) -> R {
    let mut candidate_ui = {
        let mut st = shared_state.borrow_mut();
        st.candidate_ui
            .take()
            .unwrap_or_else(CandidateUiManager::new)
    };

    let result = f(&mut candidate_ui);

    let replaced = {
        let mut st = shared_state.borrow_mut();
        st.candidate_ui.replace(candidate_ui)
    };
    drop(replaced);
    result
}

pub(crate) fn fallback_focus_window() -> windows::Win32::Foundation::HWND {
    unsafe { GetFocus() }
}

#[cfg(test)]
mod tests {
    use super::{
        should_start_caret_reprobe, termination_policy, with_detached_windows, CaretSource,
        InputContextRetry, TerminationPolicy, INPUT_CONTEXT_RETRY_INTERVAL,
        INPUT_CONTEXT_SYNC_BACKOFF,
    };
    use std::cell::Cell;
    use std::sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    };
    use std::time::{Duration, Instant};

    #[test]
    fn deployment_loaded_check_is_throttled() {
        let mut state = super::TsfState::new();
        let checked_at = Instant::now() + Duration::from_secs(60);
        state.deployment_loaded_checked_at = Some(checked_at);

        state.deployment_loaded_cached();

        assert_eq!(state.deployment_loaded_checked_at, Some(checked_at));
    }

    struct FocusStateEngine {
        clear_calls: AtomicUsize,
        state_calls: AtomicUsize,
    }

    impl super::ImeEngineBackend for FocusStateEngine {
        fn build(&self) -> Result<super::EngineHandle, String> {
            unreachable!()
        }
        fn reload_needed(&self) -> bool {
            false
        }
        fn drop_session(&self) {}
        fn process_key(&self, _: u32, _: u32) -> Option<keytao_core::KeyProcessResult> {
            unreachable!()
        }
        fn process_keys(&self, _: &[(u32, u32)]) -> Option<keytao_core::KeyProcessResult> {
            unreachable!()
        }
        fn process_enter(&self) -> Option<keytao_core::KeyProcessResult> {
            unreachable!()
        }
        fn select_candidate_on_page(&self, _: usize) -> Option<keytao_core::ImeState> {
            unreachable!()
        }
        fn change_page(&self, _: bool) -> Option<keytao_core::ImeState> {
            unreachable!()
        }
        fn reset(&self) -> Option<keytao_core::ImeState> {
            unreachable!()
        }
        fn state(&self) -> keytao_core::ImeState {
            let mut state = keytao_core::ImeState::empty();
            if self.state_calls.fetch_add(1, Ordering::SeqCst) > 0 {
                state.schema_id = "xmjd6".into();
            }
            state
        }
        fn set_input_policy(
            &self,
            _: keytao_core::InputContextPolicy,
        ) -> Option<keytao_core::ImeState> {
            unreachable!()
        }
        fn set_context_ascii_mode(&self, enabled: Option<bool>) -> Option<keytao_core::ImeState> {
            assert_eq!(enabled, None);
            (self.clear_calls.fetch_add(1, Ordering::SeqCst) > 0).then(keytao_core::ImeState::empty)
        }
        fn set_english_mode(&self, _: bool) -> Result<keytao_core::ImeState, String> {
            unreachable!()
        }
    }

    #[test]
    fn focus_refresh_retries_busy_calls_before_ascii_key_routing() {
        let state = super::new_shared_state();
        let engine = Arc::new(FocusStateEngine {
            clear_calls: 0.into(),
            state_calls: 0.into(),
        });
        {
            let mut st = state.borrow_mut();
            st.runtime = Some(engine.clone());
            st.session = Some(super::EngineHandle {
                schema_id: "xmjd6".into(),
            });
            st.input_context = super::ContextInputState::unrestricted();
            st.input_policy_applied = Some(super::InputContextPolicy::default());
            st.focus_state_refresh_pending = true;
            st.ascii_mode = true;
            st.english_mode = true;
        }
        for _ in 0..2 {
            super::poll_engine_builds(&state);
            assert!(state.borrow().focus_state_refresh_pending);
            assert!(state.borrow().ascii_mode);
        }
        super::poll_engine_builds(&state);
        assert!(!state.borrow().focus_state_refresh_pending);
        assert!(!state.borrow().ascii_mode);
        assert!(!state.borrow().english_mode);
        super::poll_engine_builds(&state);
        assert_eq!(engine.clear_calls.load(Ordering::SeqCst), 3);
        assert_eq!(engine.state_calls.load(Ordering::SeqCst), 2);
    }

    #[test]
    fn a_stale_normal_build_cannot_supply_a_private_context_session() {
        let mut state = super::TsfState::new();
        let new_bundle = |private| super::EngineBundle {
            runtime: Arc::new(FocusStateEngine {
                clear_calls: 0.into(),
                state_calls: 0.into(),
            }),
            session: super::EngineHandle {
                schema_id: "xmjd6".into(),
            },
            private,
            reload_stamp_path: None,
            reload_stamp_signature: None,
        };
        state.input_context = super::ContextInputState::unrestricted();
        state.install_engine(new_bundle(false));
        assert!(state.session().is_some());
        state.input_context.password = super::ContextProbe::Private;
        assert!(state.session().is_none());
        assert!(state.begin_engine_build());
        state.engine_build_mailbox.store(false, Ok(new_bundle(false)));
        state.poll_engine_builds();
        assert!(state.session().is_none());
        assert!(state.begin_engine_build());
        state.engine_build_mailbox.store(true, Ok(new_bundle(true)));
        state.poll_engine_builds();
        assert!(state.session().is_some());
        state.input_context.password = super::ContextProbe::Clear;
        assert!(state.session().is_none());
    }

    #[test]
    fn missing_public_seed_failure_does_not_permanently_disable_warmup() {
        let mut state = super::TsfState::new();
        assert!(state.begin_engine_build());
        state.finish_engine_build_error("public schemas are unavailable".into());
        assert!(!state.begin_engine_build());
        state.engine_retry_after = Some(Instant::now());
        assert!(state.begin_engine_build());
        assert!(state.engine_error.is_none());
        assert!(!state.begin_engine_build());
    }

    #[test]
    fn reload_failure_cannot_bypass_engine_backoff() {
        let mut state = super::TsfState::new();
        state.reload_in_progress = true;
        state.finish_reload(Err("engine initialization timed out".into()));
        assert!(!state.reload_in_progress);
        assert_eq!(state.reload_retry_after, state.engine_retry_after);
        assert!(!state.begin_engine_build());
        assert_eq!(state.engine_failures, 1);
        state.engine_retry_after = Some(Instant::now());
        assert!(state.begin_engine_build());
        state.finish_engine_build_error("still unavailable".into());
        assert_eq!(state.engine_failures, 2);
        assert!(!state.begin_engine_build());
    }

    #[test]
    fn warmup_prevents_a_concurrent_reload() {
        let mut state = super::TsfState::new();
        let dir = std::env::temp_dir().join(format!(
            "keytao-warmup-reload-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        state.reload_stamp_path = Some(keytao_core::ReloadStamp::write(&dir).unwrap());
        assert!(state.reload_needed());
        assert!(state.begin_engine_build());
        assert!(!state.begin_reload_if_changed());
        assert!(!state.reload_in_progress);
        state.finish_engine_build_error("warmup failed after reload failure".into());
        state.reload_retry_after = Some(Instant::now());
        assert!(!state.begin_reload_if_changed());
        assert!(!state.reload_in_progress);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn probe_retry_timestamp_throttles_same_context_without_blocking_new_contexts() {
        let now = Instant::now();
        let mut retry = InputContextRetry::default();
        retry.begin_attempt(Some(1), now);
        retry.finish_attempt(true, true);
        assert!(!retry.due(Some(1), 1, now + Duration::from_millis(249)));
        assert_eq!(retry.last_attempt, Some(now));
        // Switching to a different input context must be probed immediately
        // instead of stalling in pass-through behind an older context's timer.
        assert!(retry.due(Some(2), 1, now + Duration::from_millis(10)));
        assert!(retry.due(Some(1), 1, now + INPUT_CONTEXT_RETRY_INTERVAL));
    }

    #[test]
    fn context_state_and_compartment_callbacks_do_not_reset_the_last_attempt() {
        let state = super::new_shared_state();
        let now = Instant::now();
        {
            let mut st = state.borrow_mut();
            st.input_context_retry.begin_attempt(Some(1), now);
            st.input_context_retry.finish_attempt(true, true);
        }
        // No COM context is needed to exercise the actual state-write paths.
        // The initial context is already sensitive, so no UI teardown occurs.
        super::apply_input_context_state(&state, None, super::ContextInputState::default());
        super::apply_context_compartment_change(&state);
        let st = state.borrow();
        assert_eq!(st.input_context_retry.last_attempt, Some(now));
        assert_eq!(st.input_context_retry.consecutive_sync_refusals, 1);
        assert!(!st.input_context_retry.due(Some(1), 1, now));
    }

    #[test]
    fn three_sync_refusals_back_off_only_the_same_context() {
        let now = Instant::now();
        let mut retry = InputContextRetry::default();
        for attempt in 0..3 {
            let at = now + INPUT_CONTEXT_RETRY_INTERVAL * attempt;
            assert!(retry.due(Some(1), 1, at));
            retry.begin_attempt(Some(1), at);
            retry.finish_attempt(true, true);
        }
        let last_attempt = retry.last_attempt.unwrap();
        assert!(!retry.due(Some(1), 1, last_attempt + INPUT_CONTEXT_RETRY_INTERVAL));
        assert!(retry.due(Some(1), 1, last_attempt + INPUT_CONTEXT_SYNC_BACKOFF));
        assert!(retry.due(Some(2), 1, last_attempt + INPUT_CONTEXT_RETRY_INTERVAL));
        retry.begin_attempt(Some(2), last_attempt + INPUT_CONTEXT_RETRY_INTERVAL);
        retry.finish_attempt(true, true);
        assert_eq!(retry.consecutive_sync_refusals, 1);
        retry.begin_attempt(Some(2), last_attempt + INPUT_CONTEXT_RETRY_INTERVAL * 2);
        retry.finish_attempt(false, false);
        assert_eq!(retry.consecutive_sync_refusals, 0);
    }

    #[test]
    fn without_a_client_id_there_is_nothing_to_probe_with() {
        // `inspect_context` needs an edit cookie, and a read session cannot be
        // requested before Activate handed one out. Retrying would only burn
        // the throttle and keep the context stuck in pass-through.
        let now = Instant::now();
        assert!(!InputContextRetry::default().due(Some(1), 0, now));
    }

    #[test]
    fn caret_ladder_starts_at_most_once_per_apply() {
        for source in [
            None,
            Some(CaretSource::Cache),
            Some(CaretSource::System),
            Some(CaretSource::Accessibility),
            Some(CaretSource::Clipped),
            Some(CaretSource::View),
            Some(CaretSource::Window),
        ] {
            assert!(should_start_caret_reprobe(false, source, true));
            assert!(!should_start_caret_reprobe(true, source, true));
            assert!(!should_start_caret_reprobe(false, source, false));
        }
        assert!(!should_start_caret_reprobe(
            false,
            Some(CaretSource::Probe),
            true
        ));
    }

    #[test]
    fn ui_flush_preserves_pending_work_inside_document_sessions() {
        for write_session in [true, false] {
            let state = super::new_shared_state();
            {
                let mut st = state.borrow_mut();
                st.ime_write_session_active = write_session;
                st.caret_probe_session_in_progress = !write_session;
                st.windows_hide_pending = true;
                st.caret_rearm_pending = true;
            }
            super::flush_pending_ime_ui(&state);
            let st = state.borrow();
            assert!(st.windows_dirty);
            assert!(st.windows_hide_pending);
            assert!(st.caret_rearm_pending);
        }
    }

    #[test]
    fn only_matching_in_flight_composition_is_ignored() {
        assert_eq!(
            termination_policy(Some(0x1234), 0x1234),
            TerminationPolicy::Ignore
        );
        assert_eq!(
            termination_policy(Some(0x1234), 0x5678),
            TerminationPolicy::Clear
        );
        assert_eq!(termination_policy(None, 0x1234), TerminationPolicy::Clear);
    }

    #[test]
    fn detached_window_reentrancy_only_sets_pending_flags() {
        let state = super::new_shared_state();
        let (candidate_win, mode_hint_win) = {
            let mut st = state.borrow_mut();
            (st.candidate_win.take(), st.mode_hint_win.take())
        };
        let called = Cell::new(false);

        assert!(with_detached_windows(&state, false, |_, _| called.set(true)).is_none());
        {
            let st = state.borrow();
            assert!(st.windows_dirty);
            assert!(!st.windows_hide_pending);
            assert!(st.candidate_win.is_none());
            assert!(st.mode_hint_win.is_none());
        }
        assert!(!called.get());

        assert!(with_detached_windows(&state, true, |_, _| called.set(true)).is_none());
        {
            let mut st = state.borrow_mut();
            assert!(st.windows_dirty);
            assert!(st.windows_hide_pending);
            assert!(st.candidate_win.is_none());
            assert!(st.mode_hint_win.is_none());
            st.candidate_win = candidate_win;
            st.mode_hint_win = mode_hint_win;
        }
        assert!(!called.get());
    }

    struct ConversionModeEngine {
        global_ascii: std::sync::atomic::AtomicBool,
        context_ascii: std::sync::Mutex<Option<bool>>,
        calls: std::sync::Mutex<Vec<Option<bool>>>,
    }

    impl ConversionModeEngine {
        fn new(global_ascii: bool) -> Self {
            Self {
                global_ascii: std::sync::atomic::AtomicBool::new(global_ascii),
                context_ascii: std::sync::Mutex::new(None),
                calls: std::sync::Mutex::new(Vec::new()),
            }
        }

        fn current_state(&self) -> keytao_core::ImeState {
            let mut state = keytao_core::ImeState::empty();
            state.schema_id = "xmjd6".into();
            let context_override = *self.context_ascii.lock().unwrap();
            state.ascii_mode = context_override
                .unwrap_or_else(|| self.global_ascii.load(Ordering::SeqCst));
            state
        }
    }

    impl super::ImeEngineBackend for ConversionModeEngine {
        fn build(&self) -> Result<super::EngineHandle, String> {
            unreachable!()
        }
        fn reload_needed(&self) -> bool {
            false
        }
        fn drop_session(&self) {}
        fn process_key(&self, _: u32, _: u32) -> Option<keytao_core::KeyProcessResult> {
            unreachable!()
        }
        fn process_keys(&self, _: &[(u32, u32)]) -> Option<keytao_core::KeyProcessResult> {
            unreachable!()
        }
        fn process_enter(&self) -> Option<keytao_core::KeyProcessResult> {
            unreachable!()
        }
        fn select_candidate_on_page(&self, _: usize) -> Option<keytao_core::ImeState> {
            unreachable!()
        }
        fn change_page(&self, _: bool) -> Option<keytao_core::ImeState> {
            unreachable!()
        }
        fn reset(&self) -> Option<keytao_core::ImeState> {
            Some(self.current_state())
        }
        fn state(&self) -> keytao_core::ImeState {
            self.current_state()
        }
        fn set_input_policy(
            &self,
            _: keytao_core::InputContextPolicy,
        ) -> Option<keytao_core::ImeState> {
            Some(self.current_state())
        }
        fn set_context_ascii_mode(&self, enabled: Option<bool>) -> Option<keytao_core::ImeState> {
            self.calls.lock().unwrap().push(enabled);
            *self.context_ascii.lock().unwrap() = enabled;
            Some(self.current_state())
        }
        fn set_english_mode(&self, enabled: bool) -> Result<keytao_core::ImeState, String> {
            self.global_ascii.store(enabled, Ordering::SeqCst);
            *self.context_ascii.lock().unwrap() = None;
            Ok(self.current_state())
        }
    }

    fn state_with_conversion_engine(
        global_ascii: bool,
    ) -> (super::SharedState, Arc<ConversionModeEngine>) {
        let state = super::new_shared_state();
        let engine = Arc::new(ConversionModeEngine::new(global_ascii));
        {
            let mut st = state.borrow_mut();
            st.runtime = Some(engine.clone());
            st.session = Some(super::EngineHandle {
                schema_id: "xmjd6".into(),
            });
            st.input_context = super::ContextInputState::unrestricted();
            st.input_policy_applied = Some(super::InputContextPolicy::default());
            st.ascii_mode = global_ascii;
            st.english_mode = global_ascii;
            st.mode_synced = true;
            st.ime_state = Some(engine.current_state());
        }
        (state, engine)
    }

    #[test]
    fn unsolicited_native_conversion_mode_does_not_override_english_mode() {
        let (state, engine) = state_with_conversion_engine(true);

        super::apply_external_conversion_mode(&state, false);

        let st = state.borrow();
        assert!(st.ascii_mode);
        assert!(st.english_mode);
        assert!(engine.calls.lock().unwrap().is_empty());
        assert_eq!(*engine.context_ascii.lock().unwrap(), None);
    }

    #[test]
    fn host_ascii_override_survives_duplicate_focus_and_clears_on_native_or_kill_focus() {
        let (state, engine) = state_with_conversion_engine(false);

        // Host (e.g. uTools Alt+Space or Chrome IS_URL) requests ASCII mode.
        super::apply_external_conversion_mode(&state, true);
        assert!(state.borrow().english_mode);
        assert_eq!(*engine.calls.lock().unwrap(), vec![Some(true)]);

        // Duplicate focus callbacks on the same context must not wipe the override.
        {
            let mut st = state.borrow_mut();
            st.reconcile_host_ascii_override();
            st.focus_state_refresh_pending = true;
        }
        super::poll_engine_builds(&state);
        assert!(state.borrow().english_mode);
        assert_eq!(*engine.calls.lock().unwrap(), vec![Some(true)]);

        // Explicit native write (e.g. `im-select 1`) clears the host override via `None`
        // (restoring global Chinese) instead of forcing `Some(false)`.
        super::apply_external_conversion_mode(&state, false);
        assert!(!state.borrow().english_mode);
        assert_eq!(*engine.calls.lock().unwrap(), vec![Some(true), None]);

        // Re-apply host ASCII, then lose thread focus; next focus refresh restores global mode.
        super::apply_external_conversion_mode(&state, true);
        assert!(state.borrow().english_mode);
        super::clear_host_ascii_override(&state);
        state.borrow_mut().focus_state_refresh_pending = true;
        super::poll_engine_builds(&state);
        assert!(!state.borrow().english_mode);
        assert_eq!(
            *engine.calls.lock().unwrap(),
            vec![Some(true), None, Some(true), None]
        );
    }

    #[test]
    fn host_ascii_override_before_warmup_applies_when_engine_installs() {
        let state = super::new_shared_state();
        state.borrow_mut().input_context = super::ContextInputState::unrestricted();

        // Host writes ASCII while the engine is still warming up.
        super::apply_external_conversion_mode(&state, true);
        {
            let st = state.borrow();
            assert!(st.english_mode);
            assert!(st.host_ascii_override.is_some());
            assert!(st.host_ascii_override_pending);
        }

        // Background engine finishes building with global Chinese mode.
        let engine = Arc::new(ConversionModeEngine::new(false));
        let bundle = super::EngineBundle {
            runtime: engine.clone(),
            session: super::EngineHandle {
                schema_id: "xmjd6".into(),
            },
            private: false,
            reload_stamp_path: None,
            reload_stamp_signature: None,
        };
        state.borrow().engine_build_mailbox.store(false, Ok(bundle));
        super::poll_engine_builds(&state);

        let st = state.borrow();
        assert!(st.english_mode);
        assert!(st.ascii_mode);
        assert!(!st.host_ascii_override_pending);
        assert!(!st.focus_state_refresh_pending);
        assert_eq!(*engine.calls.lock().unwrap(), vec![Some(true)]);
    }

    #[test]
    fn host_ascii_then_native_keeps_english_when_global_mode_is_english() {
        let (state, engine) = state_with_conversion_engine(true);

        super::apply_external_conversion_mode(&state, true);
        super::apply_external_conversion_mode(&state, false);

        let st = state.borrow();
        assert!(st.english_mode);
        assert!(st.ascii_mode);
        assert_eq!(*engine.calls.lock().unwrap(), vec![Some(true), None]);
    }

    #[test]
    fn prediction_loading_allows_desktop_window_without_breaking_uiless() {
        let mut loading_only = keytao_core::ImeState::empty();
        loading_only.prediction_loading = true;
        // Post-commit loading has no preedit/candidates, so CandidateUiManager::update
        // ends its TSF UI element and returns false; desktop hosts must still show
        // the animated loading pill (even when hide_candidate_panel is enabled).
        assert!(super::allow_candidate_window_for_state(
            &loading_only,
            false,
            true,
            false,
            false,
        ));
        assert!(super::allow_candidate_window_for_state(
            &loading_only,
            false,
            true,
            true,
            false,
        ));
        // UILess hosts (allow_fallback_window == false) must not show a desktop window.
        assert!(!super::allow_candidate_window_for_state(
            &loading_only,
            false,
            false,
            false,
            false,
        ));
        // Non-loading states keep respecting ui_allowed and hide_candidate_panel.
        let mut prediction_ready = keytao_core::ImeState::empty();
        prediction_ready.prediction = true;
        prediction_ready.candidates.push(keytao_core::Candidate {
            text: "测试".into(),
            ..keytao_core::Candidate::default()
        });
        assert!(super::allow_candidate_window_for_state(
            &prediction_ready,
            true,
            true,
            true,
            false,
        ));
        assert!(!super::allow_candidate_window_for_state(
            &prediction_ready,
            false,
            true,
            false,
            false,
        ));
    }

    #[test]
    fn host_is_uiless_tracks_cached_begin_ui_element_denial() {
        let state = super::new_shared_state();
        assert!(!super::host_is_uiless(&state.borrow()));

        state.borrow_mut().host_allows_ui_window = false;
        assert!(super::host_is_uiless(&state.borrow()));

        state.borrow_mut().host_allows_ui_window = true;
        assert!(!super::host_is_uiless(&state.borrow()));
    }

    struct VoiceMailboxEngine {
        state_calls: AtomicUsize,
        drop_calls: AtomicUsize,
    }

    impl super::ImeEngineBackend for VoiceMailboxEngine {
        fn build(&self) -> Result<super::EngineHandle, String> {
            unreachable!()
        }
        fn reload_needed(&self) -> bool {
            false
        }
        fn supports_voice(&self) -> bool {
            true
        }
        fn drop_session(&self) {
            self.drop_calls.fetch_add(1, Ordering::SeqCst);
        }
        fn process_key(&self, _: u32, _: u32) -> Option<keytao_core::KeyProcessResult> {
            unreachable!()
        }
        fn process_keys(&self, _: &[(u32, u32)]) -> Option<keytao_core::KeyProcessResult> {
            unreachable!()
        }
        fn process_enter(&self) -> Option<keytao_core::KeyProcessResult> {
            unreachable!()
        }
        fn select_candidate_on_page(&self, _: usize) -> Option<keytao_core::ImeState> {
            unreachable!()
        }
        fn change_page(&self, _: bool) -> Option<keytao_core::ImeState> {
            unreachable!()
        }
        fn reset(&self) -> Option<keytao_core::ImeState> {
            unreachable!()
        }
        fn state(&self) -> keytao_core::ImeState {
            self.state_calls.fetch_add(1, Ordering::SeqCst);
            let mut state = keytao_core::ImeState::empty();
            state.schema_id = "xmjd6".into();
            state
        }
        fn set_input_policy(
            &self,
            _: keytao_core::InputContextPolicy,
        ) -> Option<keytao_core::ImeState> {
            Some(keytao_core::ImeState::empty())
        }
        fn set_context_ascii_mode(&self, _: Option<bool>) -> Option<keytao_core::ImeState> {
            unreachable!()
        }
        fn set_english_mode(&self, _: bool) -> Result<keytao_core::ImeState, String> {
            unreachable!()
        }
    }

    #[test]
    fn no_io_drain_installs_finished_build_for_menu_and_defers_sync_to_poll_once() {
        let state = super::new_shared_state();
        state.borrow_mut().input_context = super::ContextInputState::unrestricted();
        let engine = Arc::new(VoiceMailboxEngine {
            state_calls: 0.into(),
            drop_calls: 0.into(),
        });
        let bundle = super::EngineBundle {
            runtime: engine.clone(),
            session: super::EngineHandle {
                schema_id: "xmjd6".into(),
            },
            private: false,
            reload_stamp_path: None,
            reload_stamp_signature: None,
        };
        state.borrow().engine_build_mailbox.store(false, Ok(bundle));
        assert!(!state.borrow().supports_voice());

        // Menu open drains without pipe or file I/O, exposing supports_voice().
        state.borrow_mut().drain_finished_engine_builds_no_io();
        {
            let st = state.borrow();
            assert!(st.supports_voice());
            assert!(st.engine_ready());
            assert!(!st.mode_synced);
            assert!(st.ime_state.is_none());
            assert!(st.deployment_loaded_checked_at.is_none());
        }
        assert_eq!(engine.state_calls.load(Ordering::SeqCst), 0);

        // First poll_engine_builds (e.g. first key press) finishes mode sync and
        // deployment check exactly once.
        super::poll_engine_builds(&state);
        {
            let st = state.borrow();
            assert!(st.mode_synced);
            assert!(st.ime_state.is_some());
            assert!(st.deployment_loaded_checked_at.is_some());
        }
        assert_eq!(engine.state_calls.load(Ordering::SeqCst), 1);

        super::poll_engine_builds(&state);
        assert_eq!(engine.state_calls.load(Ordering::SeqCst), 1);

        // Mismatched private/ordinary build is never installed or dropped on no-IO drain,
        // and is retired on the next full poll_engine_builds.
        let mismatched = Arc::new(VoiceMailboxEngine {
            state_calls: 0.into(),
            drop_calls: 0.into(),
        });
        state.borrow_mut().input_context.password = super::ContextProbe::Private;
        state.borrow().reload_mailbox.store(
            false,
            Ok(super::EngineBundle {
                runtime: mismatched.clone(),
                session: super::EngineHandle {
                    schema_id: "xmjd6".into(),
                },
                private: false,
                reload_stamp_path: None,
                reload_stamp_signature: None,
            }),
        );
        state.borrow_mut().drain_finished_engine_builds_no_io();
        assert!(state.borrow().session().is_none());
        assert_eq!(mismatched.drop_calls.load(Ordering::SeqCst), 0);

        super::poll_engine_builds(&state);
        assert_eq!(mismatched.drop_calls.load(Ordering::SeqCst), 1);
    }

    macro_rules! review_unused_methods {
        ($(fn $name:ident(&self $(, $arg:ident: $ty:ty)*) -> $ret:ty;)*) => {
            $(#[allow(unused_variables)]
            fn $name(&self $(, $arg: $ty)*) -> windows::core::Result<$ret> {
                Err(windows::Win32::Foundation::E_NOTIMPL.into())
            })*
        };
    }

    #[windows::core::implement(windows::Win32::UI::TextServices::ITfThreadMgr)]
    struct ReviewStubThreadMgr;

    impl windows::Win32::UI::TextServices::ITfThreadMgr_Impl for ReviewStubThreadMgr_Impl {
        review_unused_methods! {
            fn Activate(&self) -> u32;
            fn Deactivate(&self) -> ();
            fn CreateDocumentMgr(&self) -> windows::Win32::UI::TextServices::ITfDocumentMgr;
            fn EnumDocumentMgrs(&self) -> windows::Win32::UI::TextServices::IEnumTfDocumentMgrs;
            fn GetFocus(&self) -> windows::Win32::UI::TextServices::ITfDocumentMgr;
            fn SetFocus(&self, focus: Option<&windows::Win32::UI::TextServices::ITfDocumentMgr>) -> ();
            fn AssociateFocus(&self, window: windows::Win32::Foundation::HWND, focus: Option<&windows::Win32::UI::TextServices::ITfDocumentMgr>) -> windows::Win32::UI::TextServices::ITfDocumentMgr;
            fn IsThreadFocus(&self) -> windows::Win32::Foundation::BOOL;
            fn GetFunctionProvider(&self, clsid: *const windows::core::GUID) -> windows::Win32::UI::TextServices::ITfFunctionProvider;
            fn EnumFunctionProviders(&self) -> windows::Win32::UI::TextServices::IEnumTfFunctionProviders;
            fn GetGlobalCompartment(&self) -> windows::Win32::UI::TextServices::ITfCompartmentMgr;
        }
    }

    #[windows::core::implement(windows::Win32::UI::TextServices::ITfContext)]
    struct ReviewStubContext;

    impl windows::Win32::UI::TextServices::ITfContext_Impl for ReviewStubContext_Impl {
        review_unused_methods! {
            fn RequestEditSession(&self, tid: u32, session: Option<&windows::Win32::UI::TextServices::ITfEditSession>, flags: windows::Win32::UI::TextServices::TF_CONTEXT_EDIT_CONTEXT_FLAGS) -> windows::core::HRESULT;
            fn InWriteSession(&self, tid: u32) -> windows::Win32::Foundation::BOOL;
            fn GetSelection(&self, ec: u32, index: u32, count: u32, selection: *mut windows::Win32::UI::TextServices::TF_SELECTION, fetched: *mut u32) -> ();
            fn SetSelection(&self, ec: u32, count: u32, selection: *const windows::Win32::UI::TextServices::TF_SELECTION) -> ();
            fn GetStart(&self, ec: u32) -> windows::Win32::UI::TextServices::ITfRange;
            fn GetEnd(&self, ec: u32) -> windows::Win32::UI::TextServices::ITfRange;
            fn GetActiveView(&self) -> windows::Win32::UI::TextServices::ITfContextView;
            fn EnumViews(&self) -> windows::Win32::UI::TextServices::IEnumTfContextViews;
            fn GetStatus(&self) -> windows::Win32::UI::TextServices::TS_STATUS;
            fn GetProperty(&self, guid: *const windows::core::GUID) -> windows::Win32::UI::TextServices::ITfProperty;
            fn GetAppProperty(&self, guid: *const windows::core::GUID) -> windows::Win32::UI::TextServices::ITfReadOnlyProperty;
            fn TrackProperties(&self, props: *const *const windows::core::GUID, count: u32, app_props: *const *const windows::core::GUID, app_count: u32) -> windows::Win32::UI::TextServices::ITfReadOnlyProperty;
            fn EnumProperties(&self) -> windows::Win32::UI::TextServices::IEnumTfProperties;
            fn CreateRangeBackup(&self, ec: u32, range: Option<&windows::Win32::UI::TextServices::ITfRange>) -> windows::Win32::UI::TextServices::ITfRangeBackup;
            fn GetDocumentMgr(&self) -> windows::Win32::UI::TextServices::ITfDocumentMgr;
        }
    }

    struct ReviewReloadEngine {
        reload_needed: bool,
    }

    impl super::ImeEngineBackend for ReviewReloadEngine {
        fn build(&self) -> Result<super::EngineHandle, String> {
            unreachable!()
        }
        fn reload_needed(&self) -> bool {
            self.reload_needed
        }
        fn supports_voice(&self) -> bool {
            true
        }
        fn drop_session(&self) {}
        fn process_key(&self, _: u32, _: u32) -> Option<keytao_core::KeyProcessResult> {
            unreachable!()
        }
        fn process_keys(&self, _: &[(u32, u32)]) -> Option<keytao_core::KeyProcessResult> {
            unreachable!()
        }
        fn process_enter(&self) -> Option<keytao_core::KeyProcessResult> {
            unreachable!()
        }
        fn select_candidate_on_page(&self, _: usize) -> Option<keytao_core::ImeState> {
            unreachable!()
        }
        fn change_page(&self, _: bool) -> Option<keytao_core::ImeState> {
            unreachable!()
        }
        fn reset(&self) -> Option<keytao_core::ImeState> {
            unreachable!()
        }
        fn state(&self) -> keytao_core::ImeState {
            let mut ime = keytao_core::ImeState::empty();
            ime.schema_id = "xmjd6".into();
            keytao_core::ai_shortcuts::AiShortcuts::for_platform(
                keytao_core::ai_shortcuts::AiShortcutPlatform::Windows,
            )
            .apply_to_state(&mut ime, &[]);
            ime
        }
        fn set_input_policy(
            &self,
            _: keytao_core::InputContextPolicy,
        ) -> Option<keytao_core::ImeState> {
            None
        }
        fn set_context_ascii_mode(&self, _: Option<bool>) -> Option<keytao_core::ImeState> {
            None
        }
        fn set_english_mode(&self, _: bool) -> Result<keytao_core::ImeState, String> {
            unreachable!()
        }
    }

    fn review_state_with_engine(reload_needed: bool) -> super::SharedState {
        let state = super::new_shared_state();
        let tm: windows::Win32::UI::TextServices::ITfThreadMgr = ReviewStubThreadMgr.into();
        let ctx: windows::Win32::UI::TextServices::ITfContext = ReviewStubContext.into();
        let bundle = super::EngineBundle {
            runtime: Arc::new(ReviewReloadEngine { reload_needed }),
            session: super::EngineHandle {
                schema_id: "xmjd6".into(),
            },
            private: false,
            reload_stamp_path: None,
            reload_stamp_signature: None,
        };
        {
            let mut st = state.borrow_mut();
            st.thread_mgr = Some(tm);
            st.client_id = 1;
            st.input_context_source = Some(ctx);
            st.keyboard_open = true;
            st.input_context = super::ContextInputState::unrestricted();
            st.input_engine_enabled = true;
            st.install_engine(bundle);
        }
        state
    }

    #[test]
    fn incomplete_ime_state_must_not_shadow_known_shortcuts() {
        let state = review_state_with_engine(false);
        let mut st = state.borrow_mut();
        assert!(st.shortcut_state().and_then(|s| s.voice_shortcut).is_some());
        assert!(!st.shortcut_state().unwrap().ai_bindings.is_empty());

        // Storing an incomplete state (empty schema_id) keeps known_shortcuts intact,
        // so shortcut_state() must still return known_shortcuts instead of the empty state.
        st.store_ime_state(keytao_core::ImeState::empty());
        assert!(
            st.shortcut_state().and_then(|s| s.voice_shortcut).is_some(),
            "empty ime_state must not shadow known_shortcuts.voice_shortcut"
        );
        assert!(
            !st.shortcut_state().unwrap().ai_bindings.is_empty(),
            "empty ime_state must not shadow known_shortcuts.ai_bindings"
        );
    }

    #[test]
    fn decide_preserved_specs_must_be_empty_when_reload_needed() {
        let state = review_state_with_engine(true);
        let st = state.borrow();
        assert!(st.reload_needed());
        let specs = super::decide_preserved_specs_for_state(
            &st,
            windows::Win32::UI::Input::KeyboardAndMouse::HKL::default(),
            true,
        );
        assert!(
            specs.is_empty(),
            "stale PreserveKey registrations must clear when runtime.reload_needed() is true, got {specs:?}"
        );
    }

    #[test]
    fn decide_preserved_specs_must_be_empty_when_password_probe_failed() {
        let state = review_state_with_engine(false);
        {
            let mut st = state.borrow_mut();
            st.input_context = super::ContextInputState {
                keyboard_disabled: super::ContextProbe::Clear,
                empty_context: super::ContextProbe::Clear,
                password: super::ContextProbe::ProbeFailed,
                password_probe_failed: true,
            };
        }
        let st = state.borrow();
        let specs = super::decide_preserved_specs_for_state(
            &st,
            windows::Win32::UI::Input::KeyboardAndMouse::HKL::default(),
            true,
        );
        assert!(
            specs.is_empty(),
            "PreserveKey must not register before password scope is verified (ProbeFailed), got {specs:?}"
        );
    }

    #[test]
    fn terminate_input_now_and_failed_timer_arm_must_not_leave_chord_repeat_stuck() {
        let state = super::new_shared_state();
        let gen = state.borrow().input_generation;

        // A: When candidate_win is detached/unavailable so no release timer can be armed,
        // mark_chord_handled must not leave preserved_repeat latched forever.
        state.borrow_mut().candidate_win = None;
        super::mark_chord_handled(&state, gen, u32::from(b'R'));
        assert!(
            !state.borrow().preserved_repeat.is_active(),
            "ChordRepeatGuard must not stay latched when release timer failed to arm"
        );

        // B: OnKillThreadFocus calls terminate_input_now(); it must clear preserved_repeat
        // so the latch and timer do not outlive thread focus.
        state.borrow_mut().candidate_win = Some(crate::candidate_win::CandidateWindow::new());
        state
            .borrow_mut()
            .preserved_repeat
            .mark_handled(gen, u32::from(b'A'));
        super::terminate_input_now(&state);
        assert!(
            !state.borrow().preserved_repeat.is_active(),
            "terminate_input_now (OnKillThreadFocus) must clear ChordRepeatGuard"
        );
    }

    #[test]
    fn decide_preserved_specs_clears_during_deployment_and_on_uiless_hosts() {
        let state = review_state_with_engine(false);
        let hkl = windows::Win32::UI::Input::KeyboardAndMouse::HKL::default();

        // Baseline: ready, non-deploying, non-uiless host preserves shortcuts.
        assert!(
            !super::decide_preserved_specs_for_state(&state.borrow(), hkl, true).is_empty(),
            "baseline ready state must preserve active Alt shortcuts"
        );

        // Running deployment hint clears PreserveKey; finished success hint restores it.
        state.borrow_mut().deployment_hint = Some("正在部署中".into());
        assert!(
            super::decide_preserved_specs_for_state(&state.borrow(), hkl, true).is_empty(),
            "PreserveKey must be empty while deployment is running"
        );
        state.borrow_mut().deployment_hint = Some("部署成功".into());
        assert!(
            !super::decide_preserved_specs_for_state(&state.borrow(), hkl, true).is_empty(),
            "transient success hint must not block PreserveKey"
        );
        state.borrow_mut().deployment_hint = None;

        // UI-less hosts (fullscreen games via BeginUIElement denial or activation flag)
        // must not preserve shortcuts and must not expose voice.
        state.borrow_mut().host_allows_ui_window = false;
        assert!(
            super::decide_preserved_specs_for_state(&state.borrow(), hkl, true).is_empty(),
            "PreserveKey must be empty when host_allows_ui_window is false"
        );
        assert!(!state.borrow().supports_voice());
        state.borrow_mut().host_allows_ui_window = true;
        state.borrow_mut().activation_flags =
            windows::Win32::UI::TextServices::TF_TMAE_UIELEMENTENABLEDONLY;
        assert!(
            super::decide_preserved_specs_for_state(&state.borrow(), hkl, true).is_empty(),
            "PreserveKey must be empty when TF_TMAE_UIELEMENTENABLEDONLY is set"
        );
        assert!(!state.borrow().supports_voice());
    }
}
