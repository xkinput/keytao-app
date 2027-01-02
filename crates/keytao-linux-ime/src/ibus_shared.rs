//! What the two IBus frontends have in common.
//!
//! `gnome_ibus_engine` serves `org.freedesktop.IBus.Engine` objects inside
//! GNOME's ibus-daemon; `ibus_backend` serves `org.freedesktop.IBus.InputContext`
//! objects from a shim that stands in for the daemon in Chromium/CEF sessions.
//! The two interfaces differ, but the decisions behind a key event do not:
//! which keys a password field swallows, when a Shift release is only a mode
//! switch, when an empty composition hands the key back to the client, and when
//! `Return` belongs to librime.  Each frontend used to carry its own copy of
//! that state machine, so a fix landed in one of them and the same keystroke
//! behaved differently under GNOME than under the shim.
//!
//! The decision machine and the IBus value builders live here.  The frontends
//! only publish the outcome over their own interface.

use crate::engine::{
    candidate_panel_layout, ibus_content_type_policy, shift_key_modifiers, ControlAltTap, ImeSession,
};
use crate::panel::state_to_desktop_panel_input;
use keytao_core::{key_policy, ImeState, InputContextPolicy, KeyProcessResult, RIME_RELEASE_MASK};
use keytao_theme::{
    CandidateOptionModel, CandidatePanelModel, PanelOrientation, ThemeResolver, UiCapabilities,
};
use std::sync::{
    atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering},
    Arc, Mutex, OnceLock,
};
use zbus::zvariant;

/// Shared async `MenuVoiceGate` + inotify watcher for IBus shim and GNOME engine.
#[derive(Default)]
pub struct MenuVoiceSync {
    gate: Mutex<crate::voice_wiring::MenuVoiceGate>,
    notify: tokio::sync::Notify,
}

impl MenuVoiceSync {
    fn gate(&self) -> std::sync::MutexGuard<'_, crate::voice_wiring::MenuVoiceGate> {
        self.gate.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn on_focus_in(&self) {
        if self.gate().on_focus_in(std::time::Instant::now()) {
            self.notify.notify_one();
        }
    }

    pub fn on_focus_out(&self) {
        self.gate().on_focus_out();
    }

    pub fn notify_if_waiting(&self) {
        if self.gate().has_waiting_click(std::time::Instant::now()) {
            self.notify.notify_one();
        }
    }

    pub fn try_claim(&self, ready: bool) -> (Option<u64>, Option<std::time::Duration>) {
        match self.gate().decision(std::time::Instant::now(), ready) {
            crate::voice_wiring::MenuClaimDecision::ClaimNow => {
                let clicked = crate::reload_bus::claim_voice_toggle_request();
                self.gate().finish_claim_attempt();
                (clicked, None)
            }
            crate::voice_wiring::MenuClaimDecision::Wait(delay) => (None, Some(delay)),
            crate::voice_wiring::MenuClaimDecision::Idle => (None, None),
        }
    }

    pub async fn run_watcher<F, Fut>(&self, mut step: F)
    where
        F: FnMut() -> Fut,
        Fut: std::future::Future<Output = std::ops::ControlFlow<(), Option<std::time::Duration>>>,
    {
        let (mut watcher, initial_click) = crate::reload_bus::AsyncVoiceWatcher::new();
        if initial_click {
            self.gate().on_click_notified(std::time::Instant::now());
        }
        loop {
            let sleep_delay = if self.gate().has_waiting_click(std::time::Instant::now()) {
                match step().await {
                    std::ops::ControlFlow::Break(()) => break,
                    std::ops::ControlFlow::Continue(delay) => delay,
                }
            } else {
                None
            };
            tokio::select! {
                _ = async { tokio::time::sleep(sleep_delay.unwrap()).await }, if sleep_delay.is_some() => {}
                _ = self.notify.notified() => {}
                _ = watcher.next_click() => self.gate().on_click_notified(std::time::Instant::now()),
            }
        }
    }
}

/// Thread-safe snapshot of the active IBus cursor rectangle.
#[derive(Default)]
pub struct CursorLocation {
    anchor: Mutex<crate::panel::CursorAnchor>,
}

/// Extract the UTF-8 string from an IBus `IBusText` D-Bus variant:
/// `("IBusText", a{sv}, s, v)`.
pub fn extract_ibus_text<'a>(mut value: &'a zvariant::Value<'a>) -> Option<&'a str> {
    while let zvariant::Value::Value(inner) = value {
        value = inner;
    }
    let zvariant::Value::Structure(structure) = value else {
        return None;
    };
    let fields = structure.fields();
    if fields.len() < 3 {
        return None;
    }
    match (&fields[0], &fields[2]) {
        (zvariant::Value::Str(kind), zvariant::Value::Str(text))
            if kind.as_str() == "IBusText" =>
        {
            Some(text.as_str())
        }
        _ => None,
    }
}

/// Thread-safe surrounding text tracker shared by `ibus_backend` and
/// `gnome_ibus_engine`. Enforces the binding rule: inline corrections are only
/// shown and accepted when the current focus has a verified collapsed
/// surrounding-text snapshot ending with the target text (`Some(true)`).
#[derive(Default)]
pub struct IbusSurroundingText {
    state: Mutex<crate::surrounding::SurroundingText>,
}

impl IbusSurroundingText {
    pub fn set_ibus(&self, text: &zvariant::Value<'_>, cursor: u32, anchor: u32) {
        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(text) = extract_ibus_text(text) {
            guard.set_char_offsets(text.to_owned(), cursor, anchor);
        } else {
            guard.invalidate();
        }
    }

    pub fn apply_commit(&self, deleted_before: &str, inserted: &str) {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .apply_commit(deleted_before, inserted);
    }

    pub fn invalidate(&self) {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .invalidate();
    }

    pub fn allows_inline_replacement(&self, replace_original: Option<&str>) -> bool {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .allows_inline_replacement(replace_original)
    }

    pub fn prune_session(&self, session: &ImeSession) -> bool {
        let guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        crate::surrounding::retain_verified_corrections(session, &guard)
    }

    pub fn strip_unverified(&self, ime_state: &mut ImeState) -> bool {
        let guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        crate::surrounding::strip_unverified_corrections(ime_state, &guard)
    }
}

impl CursorLocation {
    pub fn set(&self, x: i32, y: i32, height: i32) -> crate::panel::CursorAnchor {
        let anchor = crate::panel::CursorAnchor {
            x,
            y,
            height: height.max(0),
        };
        *self
            .anchor
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = anchor;
        anchor
    }

    pub fn anchor(&self) -> crate::panel::CursorAnchor {
        *self
            .anchor
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn kimpanel_spot(&self) -> (i32, i32) {
        let anchor = self.anchor();
        (anchor.x, anchor.y + anchor.height)
    }
}

pub struct IbusDeploymentHint {
    session: ImeSession,
    pub word_menu: crate::engine::WordMenuSlot,
    deployment: crate::engine::DeploymentHint,
    generation: AtomicU64,
    context: Option<zbus::object_server::SignalContext<'static>>,
    aux_context: Option<zbus::object_server::SignalContext<'static>>,
    interface: &'static str,
    overlay: Option<crate::panel::OverlaySender>,
    cursor: Arc<CursorLocation>,
    normal_state: Mutex<Option<PanelComposition>>,
    voice_aux: Mutex<Option<(String, bool)>>,
    publication: tokio::sync::Mutex<()>,
    reload_task: OnceLock<tokio::task::AbortHandle>,
    prediction_task: OnceLock<tokio::task::AbortHandle>,
}

#[derive(Clone)]
struct PanelComposition {
    state: ImeState,
    visible: bool,
    auxiliary_preedit: bool,
}

impl IbusDeploymentHint {
    pub fn new(
        session: ImeSession,
        context: Option<zbus::object_server::SignalContext<'static>>,
        aux_context: Option<zbus::object_server::SignalContext<'static>>,
        interface: &'static str,
        overlay: Option<crate::panel::OverlaySender>,
        cursor: Arc<CursorLocation>,
    ) -> Arc<Self> {
        Arc::new(Self {
            session,
            word_menu: Default::default(),
            deployment: crate::engine::DeploymentHint::default(),
            generation: AtomicU64::new(0),
            context,
            aux_context,
            interface,
            overlay,
            cursor,
            normal_state: Mutex::new(None),
            voice_aux: Mutex::new(None),
            publication: tokio::sync::Mutex::new(()),
            reload_task: OnceLock::new(),
            prediction_task: OnceLock::new(),
        })
    }

    pub fn watch_reload<F, R>(self: &Arc<Self>, mut on_reload: F)
    where
        F: FnMut(zbus::object_server::SignalContext<'static>) -> R + Send + 'static,
        R: std::future::Future<Output = ()> + Send + 'static,
    {
        let mut reload = crate::reload_bus::subscribe_async();
        let this = Arc::downgrade(self);
        self.reload_task.get_or_init(|| {
            tokio::spawn(async move {
                while reload.changed().await.is_ok() {
                    let Some(context) = this.upgrade().and_then(|this| this.context.clone())
                    else {
                        break;
                    };
                    on_reload(context).await;
                }
            })
            .abort_handle()
        });
    }

    pub fn watch_prediction<F, R>(self: &Arc<Self>, mut on_prediction: F)
    where
        F: FnMut(zbus::object_server::SignalContext<'static>) -> R + Send + 'static,
        R: std::future::Future<Output = ()> + Send + 'static,
    {
        let mut prediction = crate::reload_bus::subscribe_prediction_async();
        let this = Arc::downgrade(self);
        self.prediction_task.get_or_init(|| {
            tokio::spawn(async move {
                while prediction.changed().await.is_ok() {
                    let Some(context) = this.upgrade().and_then(|this| this.context.clone())
                    else {
                        break;
                    };
                    on_prediction(context).await;
                }
            })
            .abort_handle()
        });
    }

    pub async fn reset(&self) {
        let generation = self.clear_state();
        self.publish(None, generation).await;
    }

    pub async fn discard(&self) {
        self.clear_state();
        let _publication = self.publication.lock().await;
    }

    fn clear_state(&self) -> u64 {
        self.word_menu
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let generation = self.generation.fetch_add(1, Ordering::AcqRel) + 1;
        self.deployment.reset();
        *self
            .normal_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = None;
        *self
            .voice_aux
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = None;
        generation
    }

    pub async fn set_voice_aux(&self, text: Option<String>, force_system_aux: bool) {
        let next = text.map(|t| (t, force_system_aux));
        let changed = {
            let mut slot = self
                .voice_aux
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if *slot == next {
                false
            } else {
                *slot = next;
                true
            }
        };
        if changed {
            let generation = self.generation.load(Ordering::Acquire);
            self.publish(self.deployment.hint(), generation).await;
        }
    }

    pub async fn key_pressed(self: &Arc<Self>) {
        let Some(hint) = self.deployment.key_pressed() else {
            return;
        };
        let generation = self.generation.fetch_add(1, Ordering::AcqRel) + 1;
        self.publish(Some(hint), generation).await;
        let this = self.clone();
        tokio::spawn(async move {
            let mut previous = Some(hint);
            loop {
                tokio::time::sleep(std::time::Duration::from_millis(250)).await;
                if this.generation.load(Ordering::Acquire) != generation {
                    break;
                }
                let current = this.deployment.hint();
                if current != previous {
                    this.publish(current, generation).await;
                }
                previous = current;
                if current.is_none() {
                    break;
                }
            }
        });
    }

    pub fn has_overlay(&self) -> bool {
        self.overlay.is_some()
    }

    pub fn showing_prediction(&self) -> bool {
        self.normal_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_ref()
            .is_some_and(|state| state.visible && state.state.has_visible_prediction())
    }

    pub async fn apply_state(&self, state: &ImeState, visible: bool, auxiliary_preedit: bool) {
        self.word_menu
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let generation = self.generation.load(Ordering::Acquire);
        let previous = self
            .normal_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(PanelComposition {
                state: state.clone(),
                visible,
                auxiliary_preedit,
            });
        let hint = self.deployment.hint();
        let has_voice_aux = self
            .voice_aux
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_some();
        if hint.is_some()
            || auxiliary_preedit
            || has_voice_aux
            || previous.is_some_and(|state| state.auxiliary_preedit)
        {
            self.publish(hint, generation).await;
        }
        if let (Some(overlay), Some(text)) = (&self.overlay, &state.switch_hint) {
            if self.generation.load(Ordering::Acquire) == generation
                && keytao_core::DeploymentState::visible_hint(hint, visible).is_none()
            {
                let _ = overlay.send(crate::panel::OverlayPanelMessage::SwitchHint {
                    text: text.clone(),
                    anchor: self.cursor.anchor(),
                });
            }
        }
    }

    pub fn word_key(&self, keysym: u32) -> Option<bool> {
        self.word_menu
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
            .map(|menu| menu.press(keysym))
    }

    pub fn word_click(&self, session: &ImeSession, button: u32, index: usize) -> LookupClick {
        let mut shown = self
            .word_menu
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(menu) = shown.take() {
            if button == 1 {
                menu.choose(index);
            }
            return LookupClick::Display(session.peek_state());
        }
        if button != 3 {
            return LookupClick::Select;
        }
        let state = self
            .normal_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(menu) = state
            .as_ref()
            .filter(|state| state.visible)
            .and_then(|state| state.state.candidates.get(index))
            .and_then(|candidate| {
                crate::engine::WordMenu::capture(session, index, &candidate.text)
            })
        else {
            return LookupClick::Ignore;
        };
        let display = menu.display();
        *shown = Some(menu);
        LookupClick::Display(display)
    }

    async fn publish(&self, hint: Option<&'static str>, generation: u64) {
        let _publication = self.publication.lock().await;
        if self.generation.load(Ordering::Acquire) != generation {
            return;
        }
        let state = self
            .normal_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone();
        let has_content = state.as_ref().is_some_and(|state| state.visible);
        let hint = keytao_core::DeploymentState::visible_hint(hint, has_content);
        let voice_aux_entry = self
            .voice_aux
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone();
        let force_system_aux = voice_aux_entry.as_ref().is_some_and(|(_, force)| *force);
        let voice_aux = voice_aux_entry.map(|(text, _)| text);
        // Never mix voice auxiliary text with composition auxiliary text.
        let auxiliary_owned: Option<String> = match hint {
            Some(text) => Some(text.to_owned()),
            None if has_content => state
                .as_ref()
                .filter(|state| state.auxiliary_preedit)
                .map(|state| state.state.preedit.clone()),
            None => voice_aux.clone(),
        };
        let auxiliary = auxiliary_owned.as_deref();
        if let Some(context) = &self.context {
            let _ = context
                .connection()
                .emit_signal(
                    None::<&str>,
                    context.path(),
                    self.interface,
                    "UpdateAuxiliaryText",
                    &(
                        ibus_text_variant(auxiliary.unwrap_or_default()),
                        auxiliary.is_some() && (self.overlay.is_none() || force_system_aux),
                    ),
                )
                .await;
        }
        if let Some(context) = &self.aux_context {
            let kim_aux = if has_content {
                hint
            } else {
                hint.or(voice_aux.as_deref())
            };
            let visible = kim_aux.is_some() && (self.overlay.is_none() || force_system_aux);
            let _ =
                crate::kimpanel::Kimpanel::update_aux(context, kim_aux.unwrap_or_default(), "")
                    .await;
            let _ = crate::kimpanel::Kimpanel::show_aux(context, visible).await;
        }
        if let Some(overlay) = &self.overlay {
            let anchor = self.cursor.anchor();
            let message = match hint {
                Some(text) => crate::panel::OverlayPanelMessage::DeploymentHint { text, anchor },
                None if has_content => crate::panel::OverlayPanelMessage::Show {
                    menu: self.word_menu.clone(),
                    session: self.session.clone(),
                    state: state.unwrap().state,
                    anchor,
                },
                None => crate::panel::OverlayPanelMessage::Hide,
            };
            let _ = overlay.send(message);
        }
    }
}

impl Drop for IbusDeploymentHint {
    fn drop(&mut self) {
        if let Some(task) = self.reload_task.get() {
            task.abort();
        }
        if let Some(task) = self.prediction_task.get() {
            task.abort();
        }
    }
}

pub enum LookupClick {
    Ignore,
    Select,
    Display(ImeState),
}

// ── Key state machine ─────────────────────────────────────────────────────────

/// `XK_Shift_L` and `XK_Shift_R`, the keys librime's `ascii_composer` switches
/// the conversion mode on.
const XK_SHIFT_L: u32 = 0xffe1;
const XK_SHIFT_R: u32 = 0xffe2;

pub fn is_shift_key(sym: u32) -> bool {
    matches!(sym, XK_SHIFT_L | XK_SHIFT_R)
}

/// What a key event is before the current composition is looked at.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeyPhase {
    /// A password or PIN field: nothing reaches librime and nothing is drawn.
    Sensitive,
    /// A Shift release, which `ascii_composer` may turn into a mode switch.
    ShiftRelease,
    /// Any other release; only a chord schema needs printable releases.
    OtherRelease,
    /// A press, still to be routed against the composition librime holds.
    Press,
}

pub fn key_phase(keyval: u32, state: u32, policy: InputContextPolicy) -> KeyPhase {
    if !policy.composing {
        return KeyPhase::Sensitive;
    }
    if state & RIME_RELEASE_MASK == 0 {
        return KeyPhase::Press;
    }
    if is_shift_key(keyval) {
        KeyPhase::ShiftRelease
    } else {
        KeyPhase::OtherRelease
    }
}

/// Where a press goes once the composition librime holds is known.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PressRoute {
    /// The desktop owns the chord, including while a composition is visible.
    SystemShortcut,
    /// Nothing is being composed and the key belongs to the client.
    BypassEmptyComposition,
    /// `Return` over a live composition: only the schema knows whether it
    /// confirms the highlighted candidate or commits the raw code.
    Enter,
    /// Everything else, digits and select keys included, goes to librime.
    Rime,
}

pub fn press_route(keyval: u32, mods: u32, before: &ImeState) -> PressRoute {
    if key_policy::is_system_reserved_modifier(mods) {
        return PressRoute::SystemShortcut;
    }
    if key_policy::should_bypass_empty_composition(keyval, mods, before) {
        return PressRoute::BypassEmptyComposition;
    }
    if key_policy::is_enter_key(keyval)
        && !key_policy::is_configured_schema_shortcut(keyval, mods, before)
        && !key_policy::is_configured_ai_shortcut(keyval, mods, before)
        && key_policy::enter_action(before) == key_policy::EnterAction::ForwardToRime
    {
        return PressRoute::Enter;
    }
    PressRoute::Rime
}

/// What a frontend has to publish once the machine has run.
#[derive(Debug)]
pub enum KeyOutcome {
    /// Nothing to publish; the client keeps the key.
    Forward,
    /// Key was swallowed without mutating composition or panel UI.
    Consumed,
    /// Esc cancelled an active dictation and must be swallowed.
    VoiceCancelled,
    /// Voice shortcut triggered; caller commits any open composition in `state`
    /// and toggles the shared voice controller, recording `physical_key` as
    /// swallowed ONLY if voice accepts the toggle (Finding 9).
    VoiceToggle {
        state: Box<ImeState>,
        physical_key: crate::ai_actions::LinuxPhysicalKey,
    },
    /// Tear the preedit and candidate UI down, then the client keeps the key.
    ClearUi,
    /// Publish the new IME state.
    Publish {
        state: Box<ImeState>,
        accepted: bool,
    },
}

/// Result of [`process_key_event`], carrying both the key outcome and whether
/// a visible voice error bar was dismissed by this key (Finding 7).
#[derive(Debug)]
pub struct KeyDispatch {
    pub outcome: KeyOutcome,
    pub dismissed_voice_error: bool,
}

impl KeyOutcome {
    /// What `ProcessKeyEvent` answers the client.
    pub fn accepted(&self) -> bool {
        match self {
            KeyOutcome::Forward | KeyOutcome::ClearUi => false,
            KeyOutcome::Consumed | KeyOutcome::VoiceCancelled | KeyOutcome::VoiceToggle { .. } => {
                true
            }
            KeyOutcome::Publish { accepted, .. } => *accepted,
        }
    }

    /// A session without a usable engine must not swallow the key: the client
    /// keeps it rather than losing it to an input method that cannot compose.
    fn from_result(result: Option<KeyProcessResult>) -> Self {
        // Every engine-processed key funnels here; a Lua processor may have
        // written a request file.
        crate::request_claim();
        match result {
            Some(result) => KeyOutcome::Publish {
                state: Box::new(result.state),
                accepted: result.accepted,
            },
            None => KeyOutcome::Forward,
        }
    }
}

/// Normalize IBus key-event modifier flags into Rime's modifier mask.
pub fn normalize_ibus_mods(state: u32) -> u32 {
    (state & !keytao_core::RIME_REPEAT_MASK)
        | if state & (1 << 6) != 0 {
            keytao_core::RIME_MOD_SUPER
        } else {
            0
        }
}

/// Run one IBus `ProcessKeyEvent` against `session`.
#[allow(clippy::too_many_arguments)]
pub fn process_key_event(
    field: crate::voice::FieldId,
    session: &ImeSession,
    control_alt_tap: &ControlAltTap,
    swallowed_ai_keys: &crate::ai_actions::SwallowedAiKeys,
    keyval: u32,
    keycode: u32,
    state: u32,
    theme_resolver: &ThemeResolver,
) -> KeyDispatch {
    // IBus can report Super as the X11 Mod4 bit (1 << 6) instead of Rime's bit 26.
    // Mask off our private repeat bit defensively from untrusted client masks.
    let state = normalize_ibus_mods(state);
    let physical_key = crate::ai_actions::LinuxPhysicalKey::new(keycode, keyval);
    let mut dismissed_voice_error = false;
    let outcome = match key_phase(keyval, state, session.input_policy()) {
        KeyPhase::Sensitive => {
            control_alt_tap.clear();
            swallowed_ai_keys.clear();
            KeyOutcome::Forward
        }
        KeyPhase::OtherRelease => {
            if swallowed_ai_keys.take_release(physical_key, None) {
                KeyOutcome::Consumed
            } else if let Some(result) = control_alt_tap.release(keyval, state, session) {
                KeyOutcome::from_result(Some(result))
            } else if key_policy::should_forward_chord_release(keyval, state, &session.state()) {
                KeyOutcome::from_result(session.process_key_result(keyval, state))
            } else {
                KeyOutcome::Forward
            }
        }
        // A mode-switch release can commit the current code or clear the
        // composition even when Rime returns accepted=false. Publish the full
        // result before handing the release back to the client.
        KeyPhase::ShiftRelease => {
            KeyOutcome::from_result(session.process_key_result(keyval, shift_key_modifiers(state)))
        }
        KeyPhase::Press => {
            if swallowed_ai_keys.on_press(physical_key, None) {
                KeyOutcome::Consumed
            } else if control_alt_tap.press(keyval, state) {
                KeyOutcome::Forward
            } else {
                tracing::trace!(
                    "IBus ProcessKeyEvent modifier={} state={state:#x}",
                    key_policy::is_modifier_keysym(keyval)
                );
                let before = session.state();
                let is_voice_shortcut =
                    key_policy::is_configured_voice_shortcut(keyval, state, &before);
                let intercepted = crate::voice::global().on_key_press(
                    field,
                    keyval,
                    state,
                    key_policy::is_modifier_keysym(keyval),
                    is_voice_shortcut,
                );
                match intercepted {
                    crate::voice::KeyIntercept::CancelAndSwallow => {
                        swallowed_ai_keys.record_swallowed(physical_key);
                        return KeyDispatch {
                            outcome: KeyOutcome::VoiceCancelled,
                            dismissed_voice_error: false,
                        };
                    }
                    crate::voice::KeyIntercept::DismissedError => {
                        dismissed_voice_error = true;
                    }
                    crate::voice::KeyIntercept::PassThrough => {}
                }
                match press_route(keyval, state, &before) {
                    PressRoute::SystemShortcut => KeyOutcome::Forward,
                    PressRoute::BypassEmptyComposition => KeyOutcome::ClearUi,
                    PressRoute::Enter => KeyOutcome::from_result(session.process_enter()),
                    PressRoute::Rime => {
                        let mods = if is_shift_key(keyval) {
                            shift_key_modifiers(state)
                        } else {
                            state
                        };
                        let keysym = key_policy::candidate_arrow_key(
                            keyval,
                            mods,
                            &before,
                            candidate_panel_layout(&theme_resolver.current_for_key_path()),
                        );
                        let result = session.process_key_result(keysym, mods);
                        if let Some(result) = &result {
                            if let Some(action) = result.state.ai_action {
                                swallowed_ai_keys.record_swallowed(physical_key);
                                crate::ai_actions::launch_ai_action(action);
                                return KeyDispatch {
                                    outcome: KeyOutcome::Consumed,
                                    dismissed_voice_error,
                                };
                            }
                            if result.state.voice_toggle {
                                return KeyDispatch {
                                    outcome: KeyOutcome::VoiceToggle {
                                        state: Box::new(result.state.clone()),
                                        physical_key,
                                    },
                                    dismissed_voice_error,
                                };
                            }
                        }
                        KeyOutcome::from_result(result)
                    }
                }
            }
        }
    };
    KeyDispatch {
        outcome,
        dismissed_voice_error,
    }
}

/// A gesture on the candidate list, which reaches the engine through the
/// desktop panel rather than through a key event.
///
/// These go through librime's own candidate and paging entry points, never
/// through a synthesised digit or `-`/`=`, so a schema without select keys or
/// paging bindings behaves the same as one that has them.  `None` means librime
/// had nothing to act on and the frontend leaves what is on screen alone.
pub fn select_candidate(session: &ImeSession, index: usize) -> Option<ImeState> {
    session.select_candidate_on_page(index)
}

pub fn change_page(session: &ImeSession, backward: bool) -> Option<ImeState> {
    session.change_page(backward)
}

/// A cursor-up/down button on the panel.  The keysym goes in unmodified, and a
/// key librime did not take leaves the composition as it is: the panel has no
/// client to hand the key back to.
pub fn navigation_key(session: &ImeSession, keyval: u32) -> Option<ImeState> {
    let result = session.process_key_result(keyval, 0)?;
    result.accepted.then_some(result.state)
}

// ── Content type ──────────────────────────────────────────────────────────────

/// The IBus `content-type` a client last set on its context.
///
/// It is what decides whether the context is a password field, and IBus also
/// exposes it as a readable property, so both frontends have to keep it and
/// both have to map it to a session policy the same way.
#[derive(Debug, Default)]
pub struct ContentTypeState {
    purpose: AtomicU32,
    hints: AtomicU32,
}

/// What a new content type asks the frontend to do.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ContentTypeChange {
    /// The policy to push into the session.
    pub policy: InputContextPolicy,
    /// The context just turned into a password or PIN field: whatever preedit
    /// and candidate list is still on screen has to go, because no further key
    /// will reach librime to update it.
    pub turned_sensitive: bool,
}

impl ContentTypeState {
    pub fn new() -> Self {
        Self::default()
    }

    /// The pair the `ContentType` property reports.
    pub fn get(&self) -> (u32, u32) {
        (
            self.purpose.load(Ordering::Relaxed),
            self.hints.load(Ordering::Relaxed),
        )
    }

    /// Record a content type and say what it changes.  The previous policy is
    /// derived from the previous content type rather than read back from the
    /// session, because the content type is the only thing that sets it on
    /// these two frontends.
    pub fn set(&self, purpose: u32, hints: u32) -> ContentTypeChange {
        let (previous_purpose, previous_hints) = self.get();
        self.purpose.store(purpose, Ordering::Relaxed);
        self.hints.store(hints, Ordering::Relaxed);
        let previous = ibus_content_type_policy(previous_purpose, previous_hints);
        let policy = ibus_content_type_policy(purpose, hints);
        ContentTypeChange {
            policy,
            turned_sensitive: previous.composing && !policy.composing,
        }
    }
}

// ── Conversion-mode indicator ─────────────────────────────────────────────────

/// The conversion mode a frontend last announced to the desktop.
///
/// The GNOME engine publishes it as an IBus property and the shim as a Kimpanel
/// signal, but both decide when to publish in the same way, and an indicator
/// that drifts out of step with librime is quiet enough to stay unnoticed.
#[derive(Debug)]
pub struct ModeIndicator {
    ascii_mode: AtomicBool,
}

/// A conversion mode that has to be announced.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ModeChange {
    pub ascii_mode: bool,
    /// Also draw the transient on-screen hint.  A candidate list already shows
    /// which mode is on, so the hint is suppressed while one is up rather than
    /// drawn on top of it.
    pub hint: bool,
}

impl Default for ModeIndicator {
    fn default() -> Self {
        Self::new()
    }
}

impl ModeIndicator {
    /// librime starts a session in conversion mode.
    pub fn new() -> Self {
        Self {
            ascii_mode: AtomicBool::new(false),
        }
    }

    /// Adopt the mode librime reports without asking for an announcement; the
    /// caller is about to publish it over its own interface anyway.
    pub fn adopt(&self, ascii_mode: bool) {
        self.ascii_mode.store(ascii_mode, Ordering::Relaxed);
    }

    /// `None` when the desktop already shows `ascii_mode`.
    pub fn update(&self, ascii_mode: bool, hint: bool) -> Option<ModeChange> {
        if self.ascii_mode.swap(ascii_mode, Ordering::Relaxed) == ascii_mode {
            return None;
        }
        Some(ModeChange { ascii_mode, hint })
    }
}

// ── IBus value builders ───────────────────────────────────────────────────────

/// Build the engine descriptor shared by the shim and the GNOME engine.
pub fn ibus_engine_desc() -> zvariant::OwnedValue {
    use zvariant::{Dict, Signature, StructureBuilder, Value};

    let empty_dict = Dict::new(
        Signature::try_from("s").unwrap(),
        Signature::try_from("v").unwrap(),
    );
    let engine = StructureBuilder::new()
        .add_field("IBusEngineDesc".to_owned())
        .append_field(Value::Dict(empty_dict))
        .add_field("keytao".to_owned()) // name
        .add_field("键道".to_owned()) // longname
        .add_field("KeyTao Input Method".to_owned()) // description
        .add_field("zh".to_owned()) // language
        .add_field("".to_owned()) // license
        .add_field("".to_owned()) // author
        .add_field("".to_owned()) // icon
        .add_field("default".to_owned()) // layout
        .add_field(0u32) // rank
        .add_field("".to_owned()) // hotkeys
        .add_field("键".to_owned()) // symbol
        .add_field("".to_owned()) // setup
        .add_field("".to_owned()) // layout_variant
        .add_field("".to_owned()) // layout_option
        .add_field("".to_owned()) // version
        .add_field("".to_owned()) // textdomain
        .build();
    zvariant::OwnedValue::try_from(Value::Structure(engine)).expect("ibus_engine_desc")
}

/// Build an IBusText structure: `("IBusText", a{sv}, s, v)` where the trailing
/// variant is an empty `("IBusAttrList", a{sv}, av)`.
///
/// The structure is returned unwrapped so that a caller passing it as a `v`
/// signal argument gets `v(sa{sv}sv)`; `av` elements need the extra wrapper
/// [`ibus_text_as_variant`] adds.
pub fn ibus_text_variant(text: &str) -> zvariant::Value<'static> {
    ibus_text_with_colors(text, None)
}

pub fn ibus_preedit_text_variant(
    text: &str,
    selected: bool,
    resolver: &ThemeResolver,
) -> zvariant::Value<'static> {
    let colors = selected.then(|| {
        let theme = resolver.current();
        let rgb = |color: keytao_theme::RgbaColor| {
            (u32::from(color.red) << 16) | (u32::from(color.green) << 8) | u32::from(color.blue)
        };
        (
            rgb(theme.candidate.selected_foreground),
            rgb(theme.candidate.selected_background),
        )
    });
    ibus_text_with_colors(text, colors)
}

fn ibus_text_with_colors(text: &str, colors: Option<(u32, u32)>) -> zvariant::Value<'static> {
    use zvariant::{Array, Dict, Signature, StructureBuilder, Value};

    let sig_s = Signature::try_from("s").unwrap();
    let sig_v = Signature::try_from("v").unwrap();
    let empty_dict1 = Dict::new(sig_s.clone(), sig_v.clone());
    let mut attributes = Array::new(sig_v.clone());
    if let Some((foreground, background)) = colors {
        // IBus foreground/background attributes span Unicode characters.
        for (kind, color) in [(2u32, foreground), (3u32, background)] {
            let attribute = StructureBuilder::new()
                .add_field("IBusAttribute".to_owned())
                .append_field(Value::Dict(Dict::new(sig_s.clone(), sig_v.clone())))
                .add_field(kind)
                .add_field(color)
                .add_field(0u32)
                .add_field(text.chars().count() as u32)
                .build();
            attributes
                .append(Value::Value(Box::new(Value::Structure(attribute))))
                .expect("IBusAttribute variant");
        }
    }
    let attr_list = StructureBuilder::new()
        .add_field("IBusAttrList".to_owned())
        .append_field(Value::Dict(empty_dict1))
        .append_field(Value::Array(attributes))
        .build();
    let attr_list_variant = Value::Value(Box::new(Value::Structure(attr_list)));

    let empty_dict2 = Dict::new(sig_s, sig_v);
    let ibus_text = StructureBuilder::new()
        .add_field("IBusText".to_owned())
        .append_field(Value::Dict(empty_dict2))
        .add_field(text.to_owned())
        .append_field(attr_list_variant)
        .build();
    Value::Structure(ibus_text)
}

/// Wrap an IBusText inside a variant, the shape `av` array elements need.
pub fn ibus_text_as_variant(text: &str) -> zvariant::Value<'static> {
    zvariant::Value::Value(Box::new(ibus_text_variant(text)))
}

pub fn candidate_display_text(candidate: &CandidateOptionModel) -> String {
    let base = match candidate.replace.as_deref().filter(|s| !s.is_empty()) {
        Some(wrong) => format!("{wrong}→{}", candidate.text),
        None => candidate.text.clone(),
    };
    match candidate.comment.as_deref() {
        Some(comment) => format!("{base} {comment}"),
        None => base,
    }
}

pub fn state_to_panel_model(
    state: &ImeState,
    theme_resolver: &ThemeResolver,
) -> CandidatePanelModel {
    let theme = theme_resolver.current_for_key_path();
    theme.candidate_panel_model(
        state_to_desktop_panel_input(state),
        &UiCapabilities {
            supports_vertical: true,
            ..UiCapabilities::system_lookup_table()
        },
    )
}

/// Build an IBusLookupTable: `("IBusLookupTable", a{sv}, u, u, b, b, i, av, av)`.
pub fn ibus_lookup_table_value(model: &CandidatePanelModel) -> zvariant::Value<'static> {
    use zvariant::{Array, Dict, Signature, StructureBuilder, Value};

    let sig_s = Signature::try_from("s").unwrap();
    let sig_v = Signature::try_from("v").unwrap();
    let empty_dict = Dict::new(sig_s, sig_v.clone());

    let mut candidates = Array::new(sig_v.clone());
    for candidate in &model.candidates {
        candidates
            .append(ibus_text_as_variant(&candidate_display_text(candidate)))
            .expect("append IBus lookup candidate");
    }

    let mut labels = Array::new(sig_v);
    for candidate in &model.candidates {
        labels
            .append(ibus_text_as_variant(&candidate.label))
            .expect("append IBus lookup label");
    }

    let page_size = model.candidates.len().clamp(1, 16) as u32;
    let selected_pos = model
        .candidates
        .iter()
        .position(|candidate| candidate.selected);
    let cursor_pos = selected_pos.unwrap_or(0) as u32;
    let cursor_visible = selected_pos.is_some();

    let table = StructureBuilder::new()
        .add_field("IBusLookupTable".to_owned())
        .append_field(Value::Dict(empty_dict))
        .add_field(page_size)
        .add_field(cursor_pos)
        .add_field(cursor_visible)
        .add_field(false) // round
        .add_field(match model.orientation {
            PanelOrientation::Horizontal => 0i32,
            PanelOrientation::Vertical => 1i32,
        })
        .append_field(Value::Array(candidates))
        .append_field(Value::Array(labels))
        .build();

    Value::Structure(table)
}

#[cfg(test)]
#[path = "../../keytao-core/tests/support/smoke_fixture.rs"]
mod smoke_fixture;

#[cfg(test)]
mod tests {
    // Guard the pinned zbus macro's inverted flag. A dependency upgrade must
    // not silently restore concurrent dispatch to the IME interfaces.
    struct OrderedDispatch;

    #[zbus::interface(name = "org.keytao.DispatchContract", spawn = true)]
    impl OrderedDispatch {
        fn ping(&self) {}
    }

    #[test]
    fn ime_dispatch_is_serial_with_the_pinned_zbus_macro() {
        assert!(!zbus::object_server::Interface::spawn_tasks_for_methods(
            &OrderedDispatch
        ));
    }

    use super::{
        extract_ibus_text, ibus_lookup_table_value, ibus_text_as_variant, ibus_text_variant,
        is_shift_key, key_phase, press_route, state_to_panel_model, ContentTypeState,
        IbusSurroundingText, KeyOutcome, KeyPhase, ModeChange, ModeIndicator, PressRoute,
    };
    use crate::engine::{IBUS_INPUT_HINT_PRIVATE, IBUS_INPUT_PURPOSE_PASSWORD};
    use keytao_core::{
        key_policy, Candidate, ImeState, InputContextPolicy, KeyProcessResult, RIME_RELEASE_MASK,
    };
    use keytao_theme::ThemeResolver;

    fn composing_state() -> ImeState {
        let mut state = ImeState::empty();
        state.preedit = "ni".to_owned();
        state.candidates = vec![Candidate {
            text: "你".to_owned(),
            comment: None,
            ..Candidate::default()
        }];
        state
    }

    #[test]
    fn shift_keysyms_are_the_ones_ascii_composer_switches_on() {
        assert!(is_shift_key(0xffe1));
        assert!(is_shift_key(0xffe2));
        // Control and Alt are not mode switches.
        assert!(!is_shift_key(0xffe3));
        assert!(!is_shift_key(0xffe9));
    }

    #[test]
    fn a_sensitive_context_never_reaches_librime() {
        let sensitive = InputContextPolicy::sensitive();
        // Presses and releases alike, whatever the key.
        assert_eq!(key_phase(0x61, 0, sensitive), KeyPhase::Sensitive);
        assert_eq!(
            key_phase(0xffe1, RIME_RELEASE_MASK, sensitive),
            KeyPhase::Sensitive
        );
    }

    #[test]
    fn non_shift_releases_require_a_schema_decision() {
        let policy = InputContextPolicy::default();
        assert_eq!(
            key_phase(0xffe1, RIME_RELEASE_MASK, policy),
            KeyPhase::ShiftRelease
        );
        assert_eq!(
            key_phase(0x61, RIME_RELEASE_MASK, policy),
            KeyPhase::OtherRelease
        );
        assert_eq!(key_phase(0x61, 0, policy), KeyPhase::Press);
        assert_eq!(key_phase(0xffe1, 0, policy), KeyPhase::Press);
    }

    #[test]
    fn a_rejected_shift_release_publishes_its_commit_and_clears_preedit() {
        // ascii_composer's commit_code switch commits on release but returns
        // kNoop. That text must be published while the client keeps the release.
        let mut state = ImeState::empty();
        state.ascii_mode = true;
        state.committed = Some("ni".into());
        let outcome = KeyOutcome::from_result(Some(KeyProcessResult {
            accepted: false,
            state,
        }));
        assert!(!outcome.accepted());
        match outcome {
            KeyOutcome::Publish { state, .. } => {
                assert_eq!(state.committed.as_deref(), Some("ni"));
                assert!(state.preedit.is_empty());
                assert!(state.ascii_mode);
            }
            other => panic!("release state was discarded: {other:?}"),
        }
    }

    #[test]
    fn rejecting_a_key_does_not_discard_a_still_active_composition() {
        let state = composing_state();
        let outcome = KeyOutcome::from_result(Some(KeyProcessResult {
            accepted: false,
            state,
        }));
        assert!(!outcome.accepted());
        match outcome {
            KeyOutcome::Publish { state, .. } => {
                assert_eq!(state.preedit, "ni");
                assert_eq!(state.candidates[0].text, "你");
            }
            other => panic!("composition was discarded: {other:?}"),
        }
    }

    #[test]
    fn an_empty_composition_hands_editing_keys_back_to_the_client() {
        let empty = ImeState::empty();
        assert_eq!(
            press_route(key_policy::XK_BACK_SPACE, 0x10, &empty),
            PressRoute::BypassEmptyComposition
        );
        assert_eq!(
            press_route(key_policy::XK_RETURN, 0, &empty),
            PressRoute::BypassEmptyComposition
        );
        // A letter still starts a composition.
        assert_eq!(press_route(0x61, 0, &empty), PressRoute::Rime);
    }

    #[test]
    fn enter_over_a_composition_belongs_to_librime() {
        let state = composing_state();
        assert_eq!(
            press_route(key_policy::XK_RETURN, 0, &state),
            PressRoute::Enter
        );
        assert_eq!(
            press_route(key_policy::XK_KP_ENTER, 0, &state),
            PressRoute::Enter
        );
    }

    #[test]
    fn system_shortcuts_leave_a_live_composition_visible() {
        assert_eq!(
            press_route('e' as u32, keytao_core::RIME_MOD_SUPER, &composing_state()),
            PressRoute::SystemShortcut,
        );
    }

    #[test]
    fn digits_are_not_intercepted_as_select_keys() {
        // Only the schema knows whether a digit picks a candidate or spells a
        // code, so the frontend must hand it to librime either way.
        let state = composing_state();
        assert_eq!(press_route(0x31, 0, &state), PressRoute::Rime);
        assert_eq!(
            press_route(key_policy::XK_SPACE, 0, &state),
            PressRoute::Rime
        );
    }

    #[test]
    fn only_the_step_into_a_password_field_tears_the_ui_down() {
        let content_type = ContentTypeState::new();
        assert_eq!(content_type.get(), (0, 0));

        let change = content_type.set(IBUS_INPUT_PURPOSE_PASSWORD, 0);
        assert!(!change.policy.composing);
        assert!(change.turned_sensitive, "the preedit on screen has to go");
        assert_eq!(content_type.get(), (IBUS_INPUT_PURPOSE_PASSWORD, 0));

        // Clients re-set the same content type on every focus change; only the
        // first one has anything on screen to clear.
        let again = content_type.set(IBUS_INPUT_PURPOSE_PASSWORD, IBUS_INPUT_HINT_PRIVATE);
        assert!(!again.policy.composing);
        assert!(!again.turned_sensitive);

        let back = content_type.set(0, 0);
        assert!(back.policy.composing);
        assert!(!back.turned_sensitive);
    }

    #[test]
    fn the_mode_indicator_only_speaks_when_the_mode_moves() {
        let indicator = ModeIndicator::new();
        // A session starts in conversion mode, which is what both frontends
        // register at startup.
        assert_eq!(indicator.update(false, true), None);
        assert_eq!(
            indicator.update(true, true),
            Some(ModeChange {
                ascii_mode: true,
                hint: true
            })
        );
        assert_eq!(indicator.update(true, true), None);
        // A candidate list already shows the mode, so the hint is suppressed
        // while one is up — but the property still has to be published.
        assert_eq!(
            indicator.update(false, false),
            Some(ModeChange {
                ascii_mode: false,
                hint: false
            })
        );

        // Adopting what librime reports silences the next announcement, which
        // is how focus-in avoids re-publishing a mode that did not move.
        indicator.adopt(true);
        assert_eq!(indicator.update(true, true), None);
    }

    #[test]
    fn the_lookup_table_keeps_the_ibus_signature() {
        // ibus-daemon and the Kimpanel applet drop the whole table when a field
        // type drifts.
        let model = state_to_panel_model(&composing_state(), &ThemeResolver::new(None, None));
        assert!(!model.candidates.is_empty());
        let table = ibus_lookup_table_value(&model);
        assert_eq!(table.value_signature().as_str(), "(sa{sv}uubbiavav)");
        assert_eq!(
            ibus_text_variant("你").value_signature().as_str(),
            "(sa{sv}sv)"
        );

        // Desktop-drawn lookup tables (GNOME IBus, kimpanel) append "Tab" to the
        // first AI candidate for suggestions as well as corrections.
        let mut suggestion = ImeState::empty();
        suggestion.prediction = true;
        suggestion.candidates = vec![
            Candidate {
                text: "真不错".into(),
                ..Candidate::default()
            },
            Candidate {
                text: "挺好的".into(),
                ..Candidate::default()
            },
        ];
        let sug_model = state_to_panel_model(&suggestion, &ThemeResolver::new(None, None));
        assert_eq!(super::candidate_display_text(&sug_model.candidates[0]), "真不错 Tab");
        assert_eq!(super::candidate_display_text(&sug_model.candidates[1]), "挺好的");

        // Habit list on GNOME plain IBus uses the same numbers, selection, and Tab hint as AI.
        let mut habit = ImeState::empty();
        habit.prediction = true;
        habit.prediction_source = Some(keytao_core::PredictionSource::Habit);
        habit.cloud_focused = true;
        habit.highlighted_candidate_index = 1;
        habit.select_keys = Some("12".into());
        habit.candidates = vec![
            Candidate {
                text: "下午".into(),
                ..Candidate::default()
            },
            Candidate {
                text: "开会".into(),
                ..Candidate::default()
            },
        ];
        let habit_model = state_to_panel_model(&habit, &ThemeResolver::new(None, None));
        assert_eq!(
            super::candidate_display_text(&habit_model.candidates[0]),
            "下午 Tab"
        );
        assert_eq!(habit_model.candidates[0].label, "1");
        assert_eq!(habit_model.candidates[1].label, "2");
        assert!(!habit_model.candidates[0].selected);
        assert!(habit_model.candidates[1].selected);
        assert_eq!(
            ibus_lookup_table_value(&habit_model)
                .value_signature()
                .as_str(),
            "(sa{sv}uubbiavav)"
        );

        // Linux press_route table over all three sources × all keys of the spec table.
        for source in [
            keytao_core::PredictionSource::Ai,
            keytao_core::PredictionSource::Mixed,
            keytao_core::PredictionSource::Habit,
        ] {
            let mut pred = ImeState::empty();
            pred.prediction = true;
            pred.prediction_source = Some(source);
            pred.cloud_focused = true;
            pred.select_keys = Some("123".into());
            pred.candidates = ["下午", "开会", "见"]
                .into_iter()
                .map(|text| Candidate {
                    text: text.into(),
                    ..Candidate::default()
                })
                .collect();
            pred.page_size = 3;

            for key in [
                key_policy::XK_TAB,
                b'1' as u32,
                b'2' as u32,
                b'3' as u32,
                0xffb1, // XK_KP_1
                0xffb2, // XK_KP_2
                0xffb3, // XK_KP_3
                key_policy::XK_LEFT,
                key_policy::XK_UP,
                key_policy::XK_RIGHT,
                key_policy::XK_DOWN,
                key_policy::XK_ESCAPE,
                key_policy::XK_SPACE,
                b'4' as u32,
                0xffb4, // XK_KP_4 (above count)
                0xffb0, // XK_KP_0 (not selectable)
                b'a' as u32,
            ] {
                assert_eq!(
                    press_route(key, 0, &pred),
                    PressRoute::Rime,
                    "{source:?} key {key:#x} must route to Rime/core"
                );
            }
            for (idx, kp) in [0xffb1u32, 0xffb2, 0xffb3].into_iter().enumerate() {
                assert_eq!(
                    key_policy::prediction_list_key_action(kp, 0x10, &pred, false),
                    Some(key_policy::PredictionListKeyAction::Accept(idx)),
                    "{source:?} XK_KP digit {kp:#x} with NumLock must select candidate {idx}"
                );
            }
            for kp in [0xffb0u32, 0xffb4] {
                assert_eq!(
                    key_policy::prediction_list_key_action(kp, 0x10, &pred, false),
                    None,
                    "{source:?} XK_KP digit {kp:#x} with NumLock must not select"
                );
            }
            assert_eq!(
                press_route(key_policy::XK_RETURN, 0, &pred),
                PressRoute::Enter,
                "{source:?} Return must route to Enter"
            );
            for key in [
                key_policy::XK_BACK_SPACE,
                key_policy::XK_DELETE,
                key_policy::XK_HOME,
                key_policy::XK_END,
            ] {
                assert_eq!(
                    press_route(key, 0, &pred),
                    PressRoute::BypassEmptyComposition,
                    "{source:?} key {key:#x} must bypass empty composition"
                );
            }
            assert_eq!(
                press_route(b'v' as u32, keytao_core::RIME_MOD_SUPER, &pred),
                PressRoute::SystemShortcut
            );
            let expected_forget = if matches!(
                source,
                keytao_core::PredictionSource::Habit | keytao_core::PredictionSource::Mixed
            ) {
                PressRoute::Rime
            } else {
                PressRoute::BypassEmptyComposition
            };
            for mods in [keytao_core::RIME_MOD_SHIFT, keytao_core::RIME_MOD_CONTROL] {
                for key in [key_policy::XK_DELETE, key_policy::XK_BACK_SPACE] {
                    assert_eq!(
                        press_route(key, mods, &pred),
                        expected_forget,
                        "{source:?} forget chord ({key:#x},{mods:#x})"
                    );
                }
            }
        }

        let mut composing = composing_state();
        composing.cloud_start = Some(composing.candidates.len());
        composing.candidates.push(Candidate {
            text: "格式".into(),
            replace: Some("格试".into()),
            ..Candidate::default()
        });
        let comp_model = state_to_panel_model(&composing, &ThemeResolver::new(None, None));
        let start = composing.cloud_start.unwrap();
        assert_eq!(
            super::candidate_display_text(&comp_model.candidates[start]),
            "格试→格式 Tab"
        );
    }

    #[test]
    fn cursor_location_clamps_negative_height_and_offsets_kimpanel_spot() {
        let cursor = super::CursorLocation::default();
        assert_eq!(cursor.anchor(), crate::panel::CursorAnchor::default());
        assert_eq!(cursor.kimpanel_spot(), (0, 0));

        let anchor = cursor.set(420, 300, 28);
        assert_eq!(
            anchor,
            crate::panel::CursorAnchor {
                x: 420,
                y: 300,
                height: 28,
            }
        );
        assert_eq!(cursor.kimpanel_spot(), (420, 328));

        let negative = cursor.set(100, 200, -10);
        assert_eq!(negative.height, 0);
        assert_eq!(cursor.kimpanel_spot(), (100, 200));
    }

    #[test]
    fn ibus_surrounding_text_parses_ibus_text_and_unicode_char_offsets() {
        let wrapped = ibus_text_as_variant("格试😀尾部");
        assert_eq!(extract_ibus_text(&wrapped), Some("格试😀尾部"));
        assert_eq!(
            extract_ibus_text(&zbus::zvariant::Value::from("not-an-ibus-text")),
            None
        );

        let surrounding = IbusSurroundingText::default();
        assert!(!surrounding.allows_inline_replacement(Some("格试😀")));

        // Char offset 3 = after "格试😀" (3 Unicode scalars, 10 UTF-8 bytes).
        surrounding.set_ibus(&wrapped, 3, 3);
        assert!(surrounding.allows_inline_replacement(Some("格试😀")));
        assert!(!surrounding.allows_inline_replacement(Some("格式😀")));

        // Out-of-range char offset invalidates surrounding text (unknown -> false).
        surrounding.set_ibus(&wrapped, 99, 99);
        assert!(!surrounding.allows_inline_replacement(Some("格试😀")));

        // Selection forbids inline replacement.
        surrounding.set_ibus(&wrapped, 3, 1);
        assert!(!surrounding.allows_inline_replacement(Some("格试😀")));

        // Malformed variant invalidates surrounding text.
        surrounding.set_ibus(&wrapped, 3, 3);
        assert!(surrounding.allows_inline_replacement(Some("格试😀")));
        surrounding.set_ibus(&zbus::zvariant::Value::from("bad"), 3, 3);
        assert!(!surrounding.allows_inline_replacement(Some("格试😀")));
    }

    #[test]
    fn process_key_event_respects_session_voice_gate_including_open_composition() {
        let dir = super::smoke_fixture::scratch_dir("ibus-shared-voice-gate");
        super::smoke_fixture::write(&dir).expect("write isolated Rime fixture");
        let engine =
            crate::engine::CoreEngine::with_dirs(&dir, dir.to_string_lossy().into_owned())
                .with_ime_host();
        engine.init().expect("init isolated Rime fixture");

        let guard = crate::voice::install_test_global_voice(None, None);
        let session = crate::engine::create_session(&engine).expect("create session");
        assert!(!session.voice_available());
        session.select_schema(super::smoke_fixture::SCHEMA_ID).unwrap();
        session.set_ascii_mode(false);

        let tap = crate::engine::ControlAltTap::default();
        let swallowed = crate::ai_actions::SwallowedAiKeys::default();
        let theme_resolver = ThemeResolver::new(None, None);
        let field = crate::voice::FieldId::IbusContext(701);
        let ctrl_alt = keytao_core::RIME_MOD_CONTROL | keytao_core::RIME_MOD_ALT;

        // Helper missing, empty composition: Ctrl+Alt+R goes through Rime and back to the client.
        let empty = super::process_key_event(
            field,
            &session,
            &tap,
            &swallowed,
            b'r' as u32,
            27,
            ctrl_alt,
            &theme_resolver,
        );
        assert!(
            matches!(&empty.outcome, KeyOutcome::Publish { accepted: false, state } if state.preedit.is_empty()),
            "helper-missing Ctrl+Alt+R with empty composition belongs to the client, got {:?}",
            empty.outcome
        );

        // Helper missing, open composition: Ctrl+Alt+R is NOT swallowed by voice and leaves composition intact.
        let _ = super::process_key_event(
            field,
            &session,
            &tap,
            &swallowed,
            b'a' as u32,
            38,
            0,
            &theme_resolver,
        );
        assert!(!session.peek_state().preedit.is_empty());
        let open = super::process_key_event(
            field,
            &session,
            &tap,
            &swallowed,
            b'r' as u32,
            27,
            ctrl_alt,
            &theme_resolver,
        );
        assert!(
            !matches!(open.outcome, KeyOutcome::VoiceToggle { .. }),
            "helper-missing Ctrl+Alt+R must never produce VoiceToggle"
        );
        assert!(!open.outcome.accepted());
        assert!(!session.peek_state().preedit.is_empty());

        // Helper present + synced on session: Ctrl+Alt+R produces VoiceToggle.
        guard.set_resolvers(
            Some(keytao_voice::HelperSpec {
                program: std::path::PathBuf::from("/usr/bin/true"),
                args: Vec::new(),
                mic: true,
            }),
            None,
        );
        crate::engine::sync_voice_available(&session, crate::voice::global().is_available());
        assert!(session.voice_available());
        let enabled = super::process_key_event(
            field,
            &session,
            &tap,
            &swallowed,
            b'r' as u32,
            27,
            ctrl_alt,
            &theme_resolver,
        );
        assert!(
            matches!(enabled.outcome, KeyOutcome::VoiceToggle { .. }),
            "helper-present Ctrl+Alt+R must produce VoiceToggle, got {:?}",
            enabled.outcome
        );

        drop(session);
        let _ = engine.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
