//! IBus D-Bus backend for keytao-ime.
//!
//! Implements enough of the IBus D-Bus protocol so that Chromium/CEF apps
//! (e.g. WeChatAppEx) can use keytao as their IME without requiring a real
//! IBus daemon.

use crate::engine::{client_preedit, panel_has_composition, ControlAltTap, CoreEngine, ImeSession};
use crate::ibus_shared::{
    self, candidate_display_text, ibus_engine_desc, ibus_lookup_table_value,
    ibus_preedit_text_variant, ibus_text_variant, state_to_panel_model, ContentTypeState,
    CursorLocation, IbusSurroundingText, KeyOutcome, ModeIndicator,
};
use crate::kimpanel::{mode_property as kimpanel_mode_property, Kimpanel};
use crate::panel::{spawn_x11_overlay_panel, OverlayPanelMessage};
use crate::voice::{self, BackendKind, FieldId};
use crate::voice_wiring::{self, BackendVoiceGuard, IbusCommitStep};
use keytao_core::{runtime_log, ImeState};
use keytao_theme::ThemeResolver;
use std::{
    collections::{HashMap, HashSet},
    fs,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex, Weak,
    },
    time::{Instant, SystemTime, UNIX_EPOCH},
};
use zbus::{
    connection,
    export::futures_util::StreamExt,
    fdo::{DBusProxy, NameOwnerChangedStream},
    interface,
    names::BusName,
    object_server::SignalContext,
    zvariant::{self, ObjectPath, OwnedObjectPath},
    ObjectServer,
};

type ContextOwners = Arc<Mutex<HashMap<String, HashSet<OwnedObjectPath>>>>;
type ActiveContext = Arc<tokio::sync::Mutex<Option<FocusedContext>>>;

struct FocusedContext {
    id: u64,
    path: OwnedObjectPath,
    deployment: Weak<ibus_shared::IbusDeploymentHint>,
}

// ── InputContext D-Bus object ─────────────────────────────────────────────────

#[derive(Default)]
struct IbusUiState {
    preedit: Option<(String, usize, bool)>,
    lookup_visible: bool,
    kimpanel_lookup_visible: bool,
    last_kimpanel_spot: Option<(i32, i32)>,
}

impl IbusUiState {
    fn clear(&mut self) {
        self.preedit = None;
        self.lookup_visible = false;
        self.kimpanel_lookup_visible = false;
        self.last_kimpanel_spot = None;
    }
}

struct InputContext {
    id: u64,
    path: OwnedObjectPath,
    active: ActiveContext,
    menu_voice: Arc<ibus_shared::MenuVoiceSync>,
    closed: bool,
    session: ImeSession,
    control_alt_tap: ControlAltTap,
    swallowed_ai_keys: crate::ai_actions::SwallowedAiKeys,
    deployment: Arc<ibus_shared::IbusDeploymentHint>,
    kimpanel_ctxt: Option<SignalContext<'static>>,
    cursor: Arc<CursorLocation>,
    mode: ModeIndicator,
    x11_panel_tx: crate::panel::OverlaySender,
    theme_resolver: Arc<ThemeResolver>,
    content_type: ContentTypeState,
    surrounding_text: IbusSurroundingText,
    ui_state: Mutex<IbusUiState>,
    voice_task: Mutex<voice_wiring::VoiceTickerSlot<tokio::task::AbortHandle>>,
    /// Signal context for the paths the caller does not give one, such as the
    /// `ContentType` property setter.
    signal_ctxt: Option<SignalContext<'static>>,
}

impl InputContext {
    fn field_id(&self) -> FieldId {
        FieldId::IbusContext(self.id)
    }

    fn stop_voice_task(&self) -> bool {
        if let Some(handle) = self
            .voice_task
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
        {
            // Never abort the currently running task; returning `None` ends it
            // cleanly after UI teardown finishes.
            if tokio::task::try_id() != Some(handle.id()) {
                handle.abort();
            }
            true
        } else {
            false
        }
    }

    fn mark_voice_task_exiting(&self, token: u64) {
        self.voice_task
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .mark_exiting(token);
    }

    fn is_current_voice_task(&self, token: u64) -> bool {
        self.voice_task
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_current(token)
    }

    fn finish_voice_task(&self, token: u64) {
        self.voice_task
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .finish(token);
    }

    async fn hide_voice_ui(&self) {
        let _ = self.x11_panel_tx.send(OverlayPanelMessage::VoiceHide);
        self.deployment.set_voice_aux(None, false).await;
    }

    /// Single "this field has ended" entry point for IBus shim contexts.
    async fn end_voice_field(&self, reason: voice::FieldEnd) {
        let field = self.field_id();
        let ended = voice::global().end_field(field, reason);
        let stopped = self.stop_voice_task();
        if ended || stopped {
            self.hide_voice_ui().await;
        }
    }

    async fn is_active_now(&self) -> bool {
        let active = self.active.lock().await;
        self.is_active(&active)
    }

    fn has_open_composition(&self) -> bool {
        let state = self.session.peek_state();
        let theme = self.theme_resolver.current_for_key_path();
        panel_has_composition(&state, &theme.ui)
            || !state.preedit.is_empty()
            || !state.candidates.is_empty()
    }

    async fn apply_voice_tick(
        &self,
        tick: voice::VoiceTick,
        ctxt: &SignalContext<'_>,
        ticker_token: Option<u64>,
    ) -> Option<std::time::Duration> {
        let ui = voice_wiring::plan_ibus_ui(&tick, self.deployment.has_overlay());
        if ui.stop_ticker {
            if let Some(token) = ticker_token {
                self.mark_voice_task_exiting(token);
            }
        }
        let is_active = self.is_active_now().await;
        let step = voice_wiring::plan_ibus_commit_step(
            tick.commit,
            is_active,
            self.closed,
            self.session.input_policy().composing,
            crate::reload_bus::engine_enabled(),
            self.has_open_composition(),
        );
        match step {
            IbusCommitStep::None => {}
            IbusCommitStep::CancelSensitive => {
                self.end_voice_field(voice::FieldEnd::Other).await;
                return None;
            }
            IbusCommitStep::CancelDisabled => {
                voice::global().on_daemon_disabled();
                self.stop_voice_task();
                self.hide_voice_ui().await;
                return None;
            }
            IbusCommitStep::CommitComposition => {
                let kimpanel_ctxt = self.kimpanel_ctxt.as_ref().filter(|_| is_active);
                clear_preedit(ctxt, kimpanel_ctxt).await;
                if let Some(comp_text) = self
                    .session
                    .commit_composition()
                    .as_ref()
                    .and_then(|s| s.committed.as_deref())
                    .filter(|t| !t.is_empty())
                {
                    let _ = Self::commit_text(ctxt, ibus_text_variant(comp_text)).await;
                    self.surrounding_text.apply_commit("", comp_text);
                    let _ = Self::require_surrounding_text(ctxt).await;
                }
                self.clear_ui(ctxt, is_active).await;
            }
            IbusCommitStep::WriteText { id, text } => {
                // Never log recognized voice text; break habit chain on voice commit.
                self.session.invalidate_prediction_context();
                let ok = Self::commit_text(ctxt, ibus_text_variant(&text))
                    .await
                    .is_ok();
                if ok {
                    self.surrounding_text.apply_commit("", &text);
                    let _ = Self::require_surrounding_text(ctxt).await;
                }
                voice::global().report_commit_result(self.field_id(), id, ok);
            }
        }
        if ticker_token.is_some_and(|token| !self.is_current_voice_task(token)) {
            return None;
        }
        if let Some(frame) = ui.show_overlay {
            let _ = self.x11_panel_tx.send(OverlayPanelMessage::VoiceShow {
                owner: self.field_id(),
                frame,
                anchor: self.cursor.anchor(),
            });
        } else if ui.hide_overlay {
            let _ = self.x11_panel_tx.send(OverlayPanelMessage::VoiceHide);
        }
        self.deployment
            .set_voice_aux(ui.aux_text, ui.force_system_aux)
            .await;
        if ui.stop_ticker {
            if let Some(token) = ticker_token {
                self.finish_voice_task(token);
            } else {
                self.stop_voice_task();
            }
        }
        tick.next_poll
    }

    fn ensure_voice_ticker(&self, dictation: u64, initial_delay: std::time::Duration) {
        let Some(ctxt) = self.signal_ctxt.clone() else {
            return;
        };
        let mut slot = self
            .voice_task
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !slot.needs_spawn(dictation, tokio::task::AbortHandle::is_finished) {
            return;
        }
        let token = slot.reserve_token();
        let handle = tokio::spawn(async move {
            let mut delay = initial_delay;
            loop {
                tokio::time::sleep(delay).await;
                let server = ctxt.connection().object_server();
                let Ok(iface) = server.interface::<_, InputContext>(ctxt.path()).await else {
                    break;
                };
                let guard = iface.get().await;
                if guard.closed || !crate::reload_bus::engine_enabled() {
                    if !crate::reload_bus::engine_enabled() {
                        voice::global().on_daemon_disabled();
                    } else {
                        voice::global().end_field(guard.field_id(), voice::FieldEnd::Other);
                    }
                    guard.finish_voice_task(token);
                    guard.hide_voice_ui().await;
                    break;
                }
                let comp_open = guard.has_open_composition();
                let tick = voice::global().tick(guard.field_id(), comp_open);
                match guard.apply_voice_tick(tick, &ctxt, Some(token)).await {
                    Some(next) => delay = next,
                    None => {
                        guard.finish_voice_task(token);
                        break;
                    }
                }
            }
        })
        .abort_handle();
        if let Some(old) = slot.install(token, dictation, handle) {
            if tokio::task::try_id() != Some(old.id()) {
                old.abort();
            }
        }
    }

    async fn toggle_voice(
        &self,
        ctxt: &SignalContext<'_>,
        is_active: bool,
        trigger: voice_wiring::VoiceTrigger,
        committed: Option<&str>,
    ) -> bool {
        let is_menu = matches!(trigger, voice_wiring::VoiceTrigger::Menu { .. });
        if is_menu {
            crate::engine::sync_voice_available(&self.session, voice::global().is_available());
        }
        let Some(tick) = voice_wiring::handle_ibus_voice_toggle(
            self.field_id(),
            trigger,
            Some(&self.swallowed_ai_keys),
            self.session.input_policy().composing,
            crate::reload_bus::engine_enabled(),
            voice::global(),
        ) else {
            return false;
        };
        let menu_comp = is_menu.then(|| self.session.commit_composition()).flatten();
        let text = committed
            .or_else(|| menu_comp.as_ref().and_then(|s| s.committed.as_deref()))
            .filter(|t| !t.is_empty());
        if let Some(text) = text {
            let kimpanel_ctxt = self.kimpanel_ctxt.as_ref().filter(|_| is_active);
            clear_preedit(ctxt, kimpanel_ctxt).await;
            let _ = Self::commit_text(ctxt, ibus_text_variant(text)).await;
            self.surrounding_text.apply_commit("", text);
            let _ = Self::require_surrounding_text(ctxt).await;
        }
        self.clear_ui(ctxt, is_active).await;
        let dictation = tick.dictation;
        if let Some(delay) = self.apply_voice_tick(tick, ctxt, None).await {
            self.ensure_voice_ticker(dictation, delay);
        }
        true
    }

    fn is_active(&self, active: &Option<FocusedContext>) -> bool {
        active.as_ref().is_some_and(|context| context.id == self.id)
    }

    async fn activate_self(&self) {
        crate::engine::sync_voice_available(&self.session, voice::global().is_available());
        let previous = {
            let mut active = self.active.lock().await;
            if self.is_active(&active) {
                return;
            }
            let prev = active.take();
            *active = Some(FocusedContext {
                id: self.id,
                path: self.path.clone(),
                deployment: Arc::downgrade(&self.deployment),
            });
            prev
        };
        if let Some(previous) = previous {
            if let Some(deployment) = previous.deployment.upgrade() {
                deployment.discard().await;
            }
            self.hide_kimpanel_ui().await;
        }
    }

    async fn clear_ui(&self, ctxt: &SignalContext<'_>, is_active: bool) {
        self.ui_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clear();
        let _ = Self::hide_preedit_text(ctxt).await;
        let _ = Self::hide_lookup_table(ctxt).await;
        if is_active {
            self.hide_shared_ui().await;
            self.deployment
                .apply_state(&ImeState::empty(), false, false)
                .await;
        }
    }

    async fn hide_shared_ui(&self) {
        self.hide_kimpanel_ui().await;
        let _ = self.x11_panel_tx.send(OverlayPanelMessage::Hide);
    }

    async fn hide_kimpanel_ui(&self) {
        if let Some(kc) = &self.kimpanel_ctxt {
            let _ = Kimpanel::show_preedit(kc, false).await;
            let _ = Kimpanel::show_lookup_table(kc, false).await;
        }
    }

    async fn reset_ui(
        &self,
        ctxt: Option<&SignalContext<'_>>,
        deactivate: bool,
        reason: voice::FieldEnd,
    ) {
        self.end_voice_field(reason).await;
        let was_active = {
            let mut active = self.active.lock().await;
            let is_active = self.is_active(&active);
            if is_active && deactivate {
                *active = None;
                self.menu_voice.on_focus_out();
            }
            is_active
        };
        if let Some(ctxt) = ctxt {
            let _ = Self::hide_preedit_text(ctxt).await;
            let _ = Self::hide_lookup_table(ctxt).await;
        }
        self.ui_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clear();
        if was_active {
            self.deployment.reset().await;
            self.hide_shared_ui().await;
        } else {
            self.deployment.discard().await;
        }
    }

    fn show_mode_hint(&self, ascii_mode: bool) {
        let _ = self.x11_panel_tx.send(OverlayPanelMessage::ModeHint {
            ascii_mode,
            anchor: self.cursor.anchor(),
        });
    }

    /// Publish the conversion mode to the desktop indicator.  Without this the
    /// Kimpanel applet keeps showing whatever mode was registered at startup.
    async fn publish_mode_property(&self, ascii_mode: bool) {
        if let Some(kctxt) = &self.kimpanel_ctxt {
            let _ = Kimpanel::update_property(kctxt, &kimpanel_mode_property(ascii_mode)).await;
        }
    }

    /// Show the mode Rime is actually in, not the one this context last saw.
    async fn publish_current_mode(&self) {
        let ascii_mode = self.session.state().is_english_mode();
        self.mode.adopt(ascii_mode);
        self.publish_mode_property(ascii_mode).await;
    }

    async fn apply_mode_change(&self, ascii_mode: bool, show_hint: bool) {
        let Some(change) = self.mode.update(ascii_mode, show_hint) else {
            return;
        };
        self.publish_mode_property(change.ascii_mode).await;
        if change.hint {
            self.show_mode_hint(change.ascii_mode);
        }
    }

    /// Apply an IBus content-type: password and PIN fields stop composing so
    /// that no secret ever reaches librime or the user dictionary.
    async fn apply_content_type(&self, purpose: u32, hints: u32) {
        let _activity = crate::hot_update::activity();
        let change = self.content_type.set(purpose, hints);
        if change.turned_sensitive {
            self.control_alt_tap.clear();
            self.swallowed_ai_keys.clear();
        }
        self.session.set_input_policy(change.policy);
        if !change.policy.composing {
            self.surrounding_text.invalidate();
        }
        if change.turned_sensitive {
            tracing::debug!("IBus InputContext: sensitive content type, passing keys through");
            self.reset_ui(self.signal_ctxt.as_ref(), false, voice::FieldEnd::Other).await;
        } else if change.policy.composing {
            self.menu_voice.notify_if_waiting();
        }
    }

    fn note_key_left_to_application(&self, keyval: u32, state: u32) {
        if state & keytao_core::RIME_RELEASE_MASK != 0
            || keytao_core::key_policy::is_modifier_keysym(keyval)
        {
            return;
        }
        self.surrounding_text.invalidate();
        self.session
            .key_left_to_application(keyval, ibus_shared::normalize_ibus_mods(state));
    }

    async fn apply_ime_state(
        &self,
        mut ime_state: ImeState,
        ctxt: &SignalContext<'_>,
        is_active: bool,
    ) {
        if self.closed {
            return;
        }
        let kimpanel_ctxt = self.kimpanel_ctxt.as_ref().filter(|_| is_active);
        let ascii_mode = ime_state.is_english_mode();
        let theme = self.theme_resolver.current_for_key_path();
        let hide_candidate_panel =
            theme.ui.hide_candidate_panel && !ime_state.is_package_switcher();
        let allow_inline_replacement = ime_state.delete_before > 0
            && self
                .surrounding_text
                .allows_inline_replacement(ime_state.replace_original.as_deref());
        if let Some(ref text) = ime_state.committed {
            if !text.is_empty() {
                tracing::debug!("IBus CommitText: {} chars", text.chars().count());
                tracing::trace!("IBus CommitText: {text:?}");
                clear_preedit(ctxt, kimpanel_ctxt).await;
                self.ui_state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .preedit = None;
                if ime_state.delete_before > 0 {
                    if !allow_inline_replacement {
                        tracing::debug!(
                            "IBus inline correction skipped: surrounding text unverified"
                        );
                    } else if let Some(original) = ime_state
                        .replace_original
                        .as_deref()
                        .filter(|s| !s.is_empty())
                    {
                        let (del_suffix, ins_suffix) =
                            crate::surrounding::minimal_inline_replacement(original, text);
                        let delete_chars = del_suffix.chars().count();
                        if delete_chars > 0 {
                            let _ = Self::delete_surrounding_text(
                                ctxt,
                                -(delete_chars as i32),
                                delete_chars as u32,
                            )
                            .await;
                        }
                        if !ins_suffix.is_empty() {
                            let _ =
                                Self::commit_text(ctxt, ibus_text_variant(ins_suffix)).await;
                        }
                        self.surrounding_text.apply_commit(del_suffix, ins_suffix);
                        let _ = Self::require_surrounding_text(ctxt).await;
                    }
                } else {
                    let _ = Self::commit_text(ctxt, ibus_text_variant(text)).await;
                    self.surrounding_text.apply_commit("", text);
                    let _ = Self::require_surrounding_text(ctxt).await;
                }
            }
        }
        self.surrounding_text.strip_unverified(&mut ime_state);
        let has_content = panel_has_composition(&ime_state, &theme.ui);

        let (preedit, cursor) =
            client_preedit(&ime_state, &theme.ui, self.deployment.has_overlay());
        if preedit.is_empty() {
            let had_preedit = self
                .ui_state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .preedit
                .take()
                .is_some();
            if had_preedit {
                let _ = Self::hide_preedit_text(ctxt).await;
            }
        } else {
            let next_preedit = (preedit.to_owned(), cursor, hide_candidate_panel);
            let preedit_changed = {
                let mut ui = self
                    .ui_state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if ui.preedit.as_ref() == Some(&next_preedit) {
                    false
                } else {
                    ui.preedit = Some(next_preedit);
                    true
                }
            };
            if preedit_changed {
                clear_preedit(ctxt, None).await;

                let _ = Self::update_preedit_text(
                    ctxt,
                    ibus_preedit_text_variant(preedit, hide_candidate_panel, &self.theme_resolver),
                    cursor as u32,
                    true,
                )
                .await;
            }
        }

        if ime_state.candidates.is_empty() || hide_candidate_panel {
            let (was_lookup, was_kimpanel) = {
                let mut ui = self
                    .ui_state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let prev = (ui.lookup_visible, ui.kimpanel_lookup_visible);
                ui.lookup_visible = false;
                ui.kimpanel_lookup_visible = false;
                ui.last_kimpanel_spot = None;
                prev
            };
            if was_lookup {
                let _ = Self::hide_lookup_table(ctxt).await;
            }
            if was_kimpanel {
                if let Some(kctxt) = kimpanel_ctxt {
                    let _ = Kimpanel::show_lookup_table(kctxt, false).await;
                }
            }
        } else {
            let model = state_to_panel_model(&ime_state, &self.theme_resolver);
            let _ = Self::update_lookup_table(ctxt, ibus_lookup_table_value(&model), true).await;
            let (need_show_kimpanel, need_spot) = {
                let mut ui = self
                    .ui_state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                ui.lookup_visible = true;
                let spot = self.cursor.kimpanel_spot();
                let show = !ui.kimpanel_lookup_visible;
                let spot_changed = ui.last_kimpanel_spot != Some(spot);
                if kimpanel_ctxt.is_some() {
                    ui.kimpanel_lookup_visible = true;
                    ui.last_kimpanel_spot = Some(spot);
                }
                (show, spot_changed.then_some(spot))
            };
            if let Some(kctxt) = kimpanel_ctxt {
                let labels: Vec<String> = model
                    .candidates
                    .iter()
                    .map(|candidate| candidate.label.clone())
                    .collect();
                let cands: Vec<String> = model
                    .candidates
                    .iter()
                    .map(candidate_display_text)
                    .collect();
                let labels_ref: Vec<&str> = labels.iter().map(|s| s.as_str()).collect();
                let cands_ref: Vec<&str> = cands.iter().map(|s| s.as_str()).collect();
                let attrs: Vec<&str> = vec![];
                let _ = Kimpanel::update_lookup_table(
                    kctxt,
                    &labels_ref,
                    &cands_ref,
                    &attrs,
                    model.navigation.can_go_previous,
                    model.navigation.can_go_next,
                )
                .await;
                if need_show_kimpanel {
                    let _ = Kimpanel::show_lookup_table(kctxt, true).await;
                }
                if let Some((spot_x, spot_y)) = need_spot {
                    let _ = Kimpanel::update_spot_location(kctxt, spot_x, spot_y).await;
                }
            }
        }

        if !is_active {
            return;
        }
        let message = if has_content {
            OverlayPanelMessage::Show {
                menu: self.deployment.word_menu.clone(),
                session: self.session.clone(),
                state: ime_state.clone(),
                anchor: self.cursor.anchor(),
            }
        } else {
            OverlayPanelMessage::Hide
        };
        let _ = self.x11_panel_tx.send(message);

        self.apply_mode_change(ascii_mode, !has_content).await;
        self.deployment
            .apply_state(&ime_state, has_content, false)
            .await;
    }

    async fn select_candidate_at(&self, index: usize, ctxt: &SignalContext<'_>) {
        let _activity = crate::hot_update::activity();
        if self.surrounding_text.prune_session(&self.session) {
            let is_active = self.is_active_now().await;
            self.apply_ime_state(self.session.peek_state(), ctxt, is_active)
                .await;
            return;
        }
        if let Some(ime_state) = ibus_shared::select_candidate(&self.session, index) {
            let is_active = self.is_active_now().await;
            self.apply_ime_state(ime_state, ctxt, is_active).await;
        }
    }

    async fn change_page(&self, backward: bool, ctxt: &SignalContext<'_>) {
        let _activity = crate::hot_update::activity();
        if let Some(ime_state) = ibus_shared::change_page(&self.session, backward) {
            let is_active = self.is_active_now().await;
            self.apply_ime_state(ime_state, ctxt, is_active).await;
        }
    }

    async fn process_navigation_key(&self, keyval: u32, ctxt: &SignalContext<'_>) {
        let _activity = crate::hot_update::activity();
        if let Some(ime_state) = ibus_shared::navigation_key(&self.session, keyval) {
            let is_active = self.is_active_now().await;
            self.apply_ime_state(ime_state, ctxt, is_active).await;
        }
    }
}

// zbus 4.4's macro inverts the explicit `spawn` flag: true generates
// spawn_tasks_for_methods() == false. Keep key/focus/reset calls serialized
// across signal publication. ibus_shared tests guard this dependency behavior.
#[interface(name = "org.freedesktop.IBus.InputContext", spawn = true)]
impl InputContext {
    async fn focus_in(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        if self.closed {
            return;
        }
        self.activate_self().await;
        self.menu_voice.on_focus_in();
        crate::engine::sync_voice_available(&self.session, voice::global().is_available());
        if voice::global().on_focus_in(self.field_id()) {
            self.hide_voice_ui().await;
        }
        self.control_alt_tap.clear();
        self.swallowed_ai_keys.clear();
        self.surrounding_text.invalidate();
        self.session.clear_inline_corrections();
        tracing::debug!("IBus InputContext: FocusIn");
        self.deployment.reset().await;
        let _ = Self::require_surrounding_text(&ctxt).await;
        self.publish_current_mode().await;
    }

    async fn focus_out(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        self.control_alt_tap.clear();
        self.swallowed_ai_keys.clear();
        self.surrounding_text.invalidate();
        let _activity = crate::hot_update::activity();
        tracing::debug!("IBus InputContext: FocusOut");
        self.session.clear_composition();
        self.reset_ui(Some(&ctxt), true, voice::FieldEnd::FocusOut).await;
        runtime_log::drain_key_stats();
    }

    async fn reset(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        if self.closed {
            return;
        }
        self.control_alt_tap.clear();
        self.swallowed_ai_keys.clear();
        self.surrounding_text.invalidate();
        let _activity = crate::hot_update::activity();
        tracing::debug!("IBus InputContext: Reset");
        self.session.clear_composition();
        self.reset_ui(Some(&ctxt), false, voice::FieldEnd::Other).await;
    }

    async fn set_cursor_location(&self, x: i32, y: i32, _w: i32, h: i32) {
        let anchor = self.cursor.set(x, y, h);
        if !self.is_active_now().await {
            return;
        }
        if let Some(kctxt) = &self.kimpanel_ctxt {
            let (spot_x, spot_y) = self.cursor.kimpanel_spot();
            let _ = Kimpanel::update_spot_location(kctxt, spot_x, spot_y).await;
        }
        let _ = self
            .x11_panel_tx
            .send(OverlayPanelMessage::Move { anchor });
    }
    async fn set_cursor_location_relative(&self, _x: i32, _y: i32, _w: i32, _h: i32) {}
    async fn set_capabilities(&self, _caps: u32) {}
    async fn set_surrounding_text(
        &self,
        text: zvariant::Value<'_>,
        cursor: u32,
        anchor: u32,
        #[zbus(signal_context)] ctxt: SignalContext<'_>,
    ) {
        if self.closed {
            return;
        }
        self.surrounding_text.set_ibus(&text, cursor, anchor);
        if self.surrounding_text.prune_session(&self.session) && self.is_active_now().await {
            self.apply_ime_state(self.session.peek_state(), &ctxt, true)
                .await;
        }
    }

    /// GTK and Chromium set the content type through `Properties.Set`, so this
    /// has to be a property; the method below stays for older callers.
    #[zbus(property(emits_changed_signal = "false"))]
    fn content_type(&self) -> (u32, u32) {
        self.content_type.get()
    }

    #[zbus(property)]
    async fn set_content_type(&mut self, value: (u32, u32)) {
        let (purpose, hints) = value;
        self.apply_content_type(purpose, hints).await;
    }

    #[zbus(name = "SetContentType")]
    async fn set_content_type_method(&self, purpose: u32, hints: u32) {
        self.apply_content_type(purpose, hints).await;
    }

    async fn enable(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        if self.closed {
            return;
        }
        crate::engine::sync_voice_available(&self.session, voice::global().is_available());
        self.control_alt_tap.clear();
        self.swallowed_ai_keys.clear();
        self.surrounding_text.invalidate();
        self.session.clear_inline_corrections();
        tracing::debug!("IBus InputContext: Enable");
        self.deployment.reset().await;
        let _ = Self::require_surrounding_text(&ctxt).await;
        self.publish_current_mode().await;
    }

    async fn disable(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        self.control_alt_tap.clear();
        self.swallowed_ai_keys.clear();
        self.surrounding_text.invalidate();
        let _activity = crate::hot_update::activity();
        tracing::debug!("IBus InputContext: Disable");
        self.session.clear_composition();
        self.reset_ui(Some(&ctxt), true, voice::FieldEnd::Other).await;
        runtime_log::drain_key_stats();
    }

    async fn page_up(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        self.change_page(true, &ctxt).await;
    }

    async fn page_down(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        self.change_page(false, &ctxt).await;
    }

    async fn cursor_up(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        self.process_navigation_key(0xff52, &ctxt).await;
    }

    async fn cursor_down(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        self.process_navigation_key(0xff54, &ctxt).await;
    }

    async fn candidate_clicked(
        &self,
        index: u32,
        button: u32,
        _state: u32,
        #[zbus(signal_context)] ctxt: SignalContext<'_>,
    ) {
        match self
            .deployment
            .word_click(&self.session, button, index as usize)
        {
            ibus_shared::LookupClick::Select => {
                self.select_candidate_at(index as usize, &ctxt).await
            }
            ibus_shared::LookupClick::Display(display) => {
                let model = state_to_panel_model(&display, &self.theme_resolver);
                let _ = Self::update_lookup_table(
                    &ctxt,
                    ibus_lookup_table_value(&model),
                    !model.candidates.is_empty(),
                )
                .await;
            }
            ibus_shared::LookupClick::Ignore => {}
        }
    }

    async fn property_activate(&self, _name: &str, _state: u32) {}
    async fn property_show(&self, _name: &str) {}
    async fn property_hide(&self, _name: &str) {}

    /// Process a key event. Returns true if consumed by the IME.
    async fn process_key_event(
        &self,
        keyval: u32,
        keycode: u32,
        state: u32,
        #[zbus(signal_context)] ctxt: SignalContext<'_>,
    ) -> crate::hot_update::KeyReply {
        let activity = crate::hot_update::activity();
        if self.closed || !crate::reload_bus::engine_enabled() {
            if !self.closed {
                self.note_key_left_to_application(keyval, state);
            }
            return crate::hot_update::KeyReply::new(false, activity);
        }
        let started = Instant::now();
        let needs_activate = self.active.lock().await.is_none();
        if needs_activate {
            self.activate_self().await;
        }
        let is_active = self.is_active_now().await;
        if is_active
            && state & keytao_core::RIME_RELEASE_MASK == 0
            && self.session.input_policy().composing
        {
            if let Some(handled) = self.deployment.word_key(keyval) {
                self.apply_ime_state(self.session.peek_state(), &ctxt, is_active)
                    .await;
                if handled {
                    return crate::hot_update::KeyReply::new(true, activity);
                }
            }
            self.deployment.key_pressed().await;
        }
        self.surrounding_text.prune_session(&self.session);
        // The decision is shared with the GNOME engine backend; this object only
        // publishes the outcome over org.freedesktop.IBus.InputContext.
        let dispatch = ibus_shared::process_key_event(
            self.field_id(),
            &self.session,
            &self.control_alt_tap,
            &self.swallowed_ai_keys,
            keyval,
            keycode,
            state,
            &self.theme_resolver,
        );
        if voice_wiring::should_hide_voice_on_key(dispatch.dismissed_voice_error) {
            self.stop_voice_task();
            self.hide_voice_ui().await;
        }
        let outcome = dispatch.outcome;
        let accepted = outcome.accepted();
        let forwarded_without_ui = matches!(outcome, KeyOutcome::Forward);
        match outcome {
            KeyOutcome::Forward | KeyOutcome::Consumed => {}
            KeyOutcome::VoiceCancelled => {
                let tick = voice::global().tick(self.field_id(), false);
                let dictation = tick.dictation;
                if let Some(delay) = self.apply_voice_tick(tick, &ctxt, None).await {
                    self.ensure_voice_ticker(dictation, delay);
                }
            }
            KeyOutcome::VoiceToggle {
                state: ime_state,
                physical_key,
            } => {
                if !self
                    .toggle_voice(
                        &ctxt,
                        is_active,
                        voice_wiring::VoiceTrigger::Key(physical_key),
                        ime_state.committed.as_deref(),
                    )
                    .await
                {
                    return crate::hot_update::KeyReply::new(false, activity);
                }
            }
            KeyOutcome::ClearUi => {
                self.clear_ui(&ctxt, is_active).await;
            }
            KeyOutcome::Publish { state, .. } => {
                self.apply_ime_state(*state, &ctxt, is_active).await;
                runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
            }
        }
        if !accepted {
            self.note_key_left_to_application(keyval, state);
            if forwarded_without_ui
                && self.deployment.showing_prediction()
                && !self.session.peek_state().prediction
            {
                self.clear_ui(&ctxt, is_active).await;
            }
        }
        crate::hot_update::KeyReply::new(accepted, activity)
    }

    // ── Signals ──────────────────────────────────────────────────────────────

    #[zbus(signal)]
    async fn commit_text(ctxt: &SignalContext<'_>, text: zvariant::Value<'_>) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn delete_surrounding_text(
        ctxt: &SignalContext<'_>,
        offset: i32,
        nchars: u32,
    ) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn require_surrounding_text(ctxt: &SignalContext<'_>) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn update_preedit_text(
        ctxt: &SignalContext<'_>,
        text: zvariant::Value<'_>,
        cursor_pos: u32,
        visible: bool,
    ) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn hide_preedit_text(ctxt: &SignalContext<'_>) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn update_lookup_table(
        ctxt: &SignalContext<'_>,
        table: zvariant::Value<'_>,
        visible: bool,
    ) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn hide_lookup_table(ctxt: &SignalContext<'_>) -> zbus::Result<()>;
}

/// `org.freedesktop.IBus.Service` for an input context object.
///
/// GTK and Chromium release their context through `IBusProxy`, which calls
/// `org.freedesktop.IBus.Service.Destroy`; `org.freedesktop.IBus.InputContext`
/// has no Destroy of its own, so without this interface every context the
/// client drops leaks a D-Bus object and a librime session.
struct InputContextService {
    owner: String,
    contexts: ContextOwners,
}

// Use the same serialized dispatch as InputContext, including Destroy.
#[interface(name = "org.freedesktop.IBus.Service", spawn = true)]
impl InputContextService {
    async fn destroy(
        &self,
        #[zbus(object_server)] server: &zbus::ObjectServer,
        #[zbus(signal_context)] ctxt: SignalContext<'_>,
    ) -> zbus::fdo::Result<()> {
        tracing::info!("IBus InputContext: Destroy {}", ctxt.path());
        let path = OwnedObjectPath::from(ctxt.path().clone());
        if untrack_context(&self.contexts, &self.owner, &path) {
            remove_input_context(server, &path)
                .await
                .map_err(|e| zbus::fdo::Error::Failed(e.to_string()))?;
        }
        Ok(())
    }
}

fn untrack_context(contexts: &ContextOwners, owner: &str, path: &OwnedObjectPath) -> bool {
    let mut contexts = contexts.lock().unwrap();
    let Some(paths) = contexts.get_mut(owner) else {
        return false;
    };
    let removed = paths.remove(path);
    if paths.is_empty() {
        contexts.remove(owner);
    }
    removed
}

async fn remove_input_context(server: &ObjectServer, path: &ObjectPath<'_>) -> zbus::Result<()> {
    let _activity = crate::hot_update::activity();
    let context = server.interface::<_, InputContext>(path).await;
    // Detach both interfaces before locking the context to drain any in-flight key handling.
    let input = server.remove::<InputContext, _>(path).await;
    let service = server.remove::<InputContextService, _>(path).await;
    if let Ok(context) = context {
        let mut input = context.get_mut().await;
        input.closed = true;
        runtime_log::drain_key_stats();
        input.session.clear_composition();
        input.reset_ui(None, true, voice::FieldEnd::Other).await;
    }
    input?;
    service?;
    Ok(())
}

async fn watch_context_owners(
    mut changes: NameOwnerChangedStream<'_>,
    server: &ObjectServer,
    contexts: &ContextOwners,
) {
    while let Some(change) = changes.next().await {
        let Ok(args) = change.args() else { continue };
        if let (BusName::Unique(owner), None) = (args.name(), args.new_owner().as_ref()) {
            let paths = contexts.lock().unwrap().remove(owner.as_str());
            for path in paths.into_iter().flatten() {
                if let Err(e) = remove_input_context(server, &path).await {
                    tracing::warn!("IBus: could not remove disconnected context {path}: {e}");
                }
            }
        }
    }
}

/// Send an empty UpdatePreeditText to tell the client the composition ended
/// before committing. This is the sequence Chromium/CEF requires so that it
/// can correctly place the committed text without conflating it with the
/// still-active preedit region.
async fn clear_preedit(ctxt: &SignalContext<'_>, kctxt: Option<&SignalContext<'_>>) {
    let _ = InputContext::update_preedit_text(ctxt, ibus_text_variant(""), 0, false).await;
    if let Some(kc) = kctxt {
        let _ = Kimpanel::update_preedit_text(kc, "", "").await;
        let _ = Kimpanel::show_preedit(kc, false).await;
    }
}

// ── IBusBus D-Bus object ──────────────────────────────────────────────────────

struct IBusBus {
    engine: CoreEngine,
    ctx_counter: Arc<AtomicU64>,
    contexts: ContextOwners,
    active: ActiveContext,
    menu_voice: Arc<ibus_shared::MenuVoiceSync>,
    kimpanel_ctxt: Option<SignalContext<'static>>,
    x11_panel_tx: crate::panel::OverlaySender,
    x11_panel_available: bool,
    theme_resolver: Arc<ThemeResolver>,
}

#[interface(name = "org.freedesktop.IBus")]
impl IBusBus {
    /// CreateInputContext(client_name) → object_path
    async fn create_input_context(
        &self,
        client_name: &str,
        #[zbus(object_server)] server: &zbus::ObjectServer,
        #[zbus(connection)] connection: &zbus::Connection,
        #[zbus(header)] header: zbus::message::Header<'_>,
    ) -> zbus::fdo::Result<OwnedObjectPath> {
        let sender = header
            .sender()
            .ok_or_else(|| zbus::fdo::Error::Failed("Missing input context owner".into()))?;
        let owner = sender.as_str().to_owned();
        let n = self.ctx_counter.fetch_add(1, Ordering::SeqCst);
        let path_str = format!("/org/freedesktop/IBus/InputContext_{n}");
        let path = OwnedObjectPath::try_from(path_str.clone())
            .map_err(|e| zbus::fdo::Error::Failed(e.to_string()))?;

        tracing::info!("IBus CreateInputContext client={client_name:?} -> {path_str}");

        let session = crate::engine::create_session(&self.engine)
            .map_err(|e| zbus::fdo::Error::Failed(e.to_string()))?;
        let cursor = Arc::new(CursorLocation::default());
        let signal_ctxt = SignalContext::new(connection, path_str.clone()).ok();
        let deployment = ibus_shared::IbusDeploymentHint::new(
            session.clone(),
            signal_ctxt.clone(),
            self.kimpanel_ctxt.clone(),
            "org.freedesktop.IBus.InputContext",
            self.x11_panel_available.then(|| self.x11_panel_tx.clone()),
            cursor.clone(),
        );
        let ctx = InputContext {
            id: n,
            path: path.clone(),
            active: self.active.clone(),
            menu_voice: self.menu_voice.clone(),
            closed: false,
            session,
            control_alt_tap: ControlAltTap::default(),
            swallowed_ai_keys: crate::ai_actions::SwallowedAiKeys::default(),
            deployment: deployment.clone(),
            kimpanel_ctxt: self.kimpanel_ctxt.clone(),
            cursor,
            mode: ModeIndicator::new(),
            x11_panel_tx: self.x11_panel_tx.clone(),
            theme_resolver: self.theme_resolver.clone(),
            content_type: ContentTypeState::new(),
            surrounding_text: IbusSurroundingText::default(),
            ui_state: Mutex::new(IbusUiState::default()),
            voice_task: Mutex::new(voice_wiring::VoiceTickerSlot::default()),
            signal_ctxt,
        };
        server
            .at(path.clone(), ctx)
            .await
            .map_err(|e| zbus::fdo::Error::Failed(e.to_string()))?;
        // Clients drop the context through org.freedesktop.IBus.Service, so that
        // interface has to live at the same path as the context.
        if let Err(e) = server
            .at(
                path.clone(),
                InputContextService {
                    owner: owner.clone(),
                    contexts: self.contexts.clone(),
                },
            )
            .await
        {
            let _ = server.remove::<InputContext, _>(&path).await;
            return Err(zbus::fdo::Error::Failed(e.to_string()));
        }
        deployment.watch_reload(|ctxt| async move {
            if !crate::reload_bus::engine_enabled() {
                voice::global().on_daemon_disabled();
            }
            let server = ctxt.connection().object_server();
            if let Ok(context) = server.interface::<_, InputContext>(ctxt.path()).await {
                // Serialize reset with key replies that may still be publishing.
                context.get_mut().await.reset(ctxt.clone()).await;
            }
        });
        deployment.watch_prediction(|ctxt| async move {
            let server = ctxt.connection().object_server();
            if let Ok(context) = server.interface::<_, InputContext>(ctxt.path()).await {
                let guard = context.get().await;
                if guard.closed || !crate::reload_bus::engine_enabled() {
                    return;
                }
                if !guard.is_active_now().await {
                    return;
                }
                let pruned = guard.surrounding_text.prune_session(&guard.session);
                let state = guard.session.peek_state();
                if state.prediction || state.cloud_start.is_some() || state.prediction_loading || pruned {
                    guard.apply_ime_state(state, &ctxt, true).await;
                }
            }
        });

        self.contexts
            .lock()
            .unwrap()
            .entry(owner.clone())
            .or_default()
            .insert(path.clone());
        // A disconnect can arrive while the two interfaces are being registered.
        let still_connected = async {
            DBusProxy::new(connection)
                .await?
                .name_has_owner(BusName::Unique(sender.clone()))
                .await
        }
        .await;
        match still_connected {
            Ok(true) => Ok(path),
            result => {
                if untrack_context(&self.contexts, &owner, &path) {
                    if let Err(e) = remove_input_context(server, &path).await {
                        tracing::warn!("IBus: could not remove unclaimed context {path}: {e}");
                    }
                }
                Err(result
                    .err()
                    .unwrap_or_else(|| zbus::fdo::Error::NameHasNoOwner(owner)))
            }
        }
    }

    async fn is_global_engine(&self) -> bool {
        true
    }

    async fn get_engines(&self) -> Vec<zvariant::OwnedValue> {
        vec![ibus_engine_desc()]
    }

    async fn list_active_engines(&self) -> Vec<zvariant::OwnedValue> {
        vec![ibus_engine_desc()]
    }

    async fn get_global_engine(&self) -> zbus::fdo::Result<zvariant::OwnedValue> {
        Ok(ibus_engine_desc())
    }

    async fn set_global_engine(&self, name: &str) -> zbus::fdo::Result<()> {
        tracing::info!("IBus SetGlobalEngine: {name}");
        Ok(())
    }

    async fn register_component(&self, _component: zvariant::Value<'_>) -> zbus::fdo::Result<()> {
        tracing::info!("IBus RegisterComponent");
        Ok(())
    }

    async fn exit(&self, restart: bool) {
        tracing::info!("IBus Exit requested restart={restart}");
    }

    #[zbus(signal)]
    async fn global_engine_changed(ctxt: &SignalContext<'_>, name: &str) -> zbus::Result<()>;
}

// ── IBus address file management ──────────────────────────────────────────────

fn write_ibus_address_files(dbus_address: &str) {
    let machine_id = read_machine_id();
    let pid = std::process::id();

    let bus_dir = match dirs::config_dir() {
        Some(d) => d.join("ibus").join("bus"),
        None => {
            tracing::warn!("cannot determine config dir; skipping IBus address files");
            return;
        }
    };
    if let Err(e) = fs::create_dir_all(&bus_dir) {
        tracing::warn!("failed to create {}: {e}", bus_dir.display());
        return;
    }

    let content = format!(
        "# This file is created by keytao-ime (IBus compatible)\nIBUS_ADDRESS={dbus_address}\nIBUS_DAEMON_PID={pid}\n"
    );

    let display_num = display_number();
    let wayland_num = wayland_display_number();

    let mut names = vec![
        format!("{machine_id}-unix-{display_num}"),
        format!("{machine_id}-unix-wayland-0"),
        format!("{machine_id}-unix-wayland-1"),
    ];
    if let Some(wn) = wayland_num {
        names.push(format!("{machine_id}-unix-wayland-{wn}"));
    }
    names.sort();
    names.dedup();

    for name in names {
        let path = bus_dir.join(&name);
        if let Err(e) = fs::write(&path, &content) {
            tracing::warn!("failed to write {}: {e}", path.display());
        } else {
            tracing::debug!("wrote IBus address file: {}", path.display());
        }
    }
}

fn session_bus_address() -> String {
    let uid = unsafe { libc::geteuid() };
    session_bus_address_from(
        std::env::var("DBUS_SESSION_BUS_ADDRESS").ok(),
        std::env::var("XDG_RUNTIME_DIR").ok(),
        uid,
    )
}

fn session_bus_address_from(
    dbus_session_bus_address: Option<String>,
    xdg_runtime_dir: Option<String>,
    uid: u32,
) -> String {
    dbus_session_bus_address
        .filter(|value| !value.trim().is_empty())
        .or_else(|| {
            xdg_runtime_dir
                .filter(|value| !value.trim().is_empty())
                .map(|runtime_dir| format!("unix:path={runtime_dir}/bus"))
        })
        .unwrap_or_else(|| format!("unix:path=/run/user/{uid}/bus"))
}

pub(crate) fn read_machine_id() -> String {
    for path in &["/etc/machine-id", "/var/lib/dbus/machine-id"] {
        if let Ok(s) = fs::read_to_string(path) {
            let id = s.trim().to_owned();
            if !id.is_empty() {
                return id;
            }
        }
    }
    "unknown".to_owned()
}

pub(crate) fn display_number() -> u32 {
    std::env::var("DISPLAY")
        .ok()
        .and_then(|d| {
            d.rsplit(':')
                .next()
                .and_then(|s| s.split('.').next())
                .and_then(|s| s.parse().ok())
        })
        .unwrap_or(0)
}

pub(crate) fn wayland_display_number() -> Option<u32> {
    std::env::var("WAYLAND_DISPLAY")
        .ok()
        .and_then(|d| d.rsplit('-').next().and_then(|s| s.parse().ok()))
}

// ── Public entry point ────────────────────────────────────────────────────────

pub async fn run(engine: CoreEngine, frontend: crate::frontend::Frontend) {
    tracing::info!("IBus D-Bus backend starting");

    let builder = match connection::Builder::session() {
        Ok(b) => b,
        Err(e) => {
            tracing::error!("IBus: failed to get session bus builder: {e}");
            return;
        }
    };
    let theme_resolver = Arc::new(ThemeResolver::from_default_locations());
    let builder = match builder.serve_at("/org/kde/kimpanel/inputmethod", Kimpanel) {
        Ok(b) => b,
        Err(e) => {
            tracing::warn!("Failed to serve Kimpanel: {e}");
            return;
        }
    };

    let (tx, rx) = std::sync::mpsc::channel::<OverlayPanelMessage>();
    let tx = Arc::new(tx);
    let x11_panel_available = spawn_x11_overlay_panel(rx, &tx);
    let guard_tx = Arc::clone(&tx);
    let _voice_guard = BackendVoiceGuard::new(move || {
        voice::global().end_backend(BackendKind::IbusShim);
        let _ = guard_tx.send(OverlayPanelMessage::VoiceHide);
    });

    // Avoid reusing paths held by clients across re-exec, which keeps the PID.
    let ctx_seed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos() as u64
        ^ (u64::from(std::process::id()) << 32);
    let ctx_counter = Arc::new(AtomicU64::new(ctx_seed));
    let conn = match builder.build().await {
        Ok(c) => c,
        Err(e) => {
            tracing::error!("IBus D-Bus backend failed to connect: {e}");
            return;
        }
    };
    let contexts = ContextOwners::default();
    let active = ActiveContext::default();
    let menu_voice = Arc::new(ibus_shared::MenuVoiceSync::default());
    let changes = match context_owner_changes(&conn).await {
        Ok(changes) => changes,
        Err(e) => {
            tracing::error!("IBus: failed to watch input context owners: {e}");
            return;
        }
    };

    let kimpanel_ctxt = SignalContext::new(&conn, "/org/kde/kimpanel/inputmethod").ok();
    if let Err(e) = conn
        .object_server()
        .at(
            "/org/freedesktop/IBus",
            IBusBus {
                engine,
                ctx_counter,
                contexts: contexts.clone(),
                active: active.clone(),
                menu_voice: menu_voice.clone(),
                kimpanel_ctxt: kimpanel_ctxt.clone(),
                x11_panel_tx: tx,
                x11_panel_available,
                theme_resolver,
            },
        )
        .await
    {
        tracing::error!("IBus: failed to register bus object: {e}");
        return;
    }

    if let Err(e) = conn.request_name("org.freedesktop.IBus").await {
        tracing::error!("IBus: failed to request IBus name: {e}");
        return;
    }

    if let Err(e) = conn.request_name("org.kde.kimpanel.inputmethod").await {
        tracing::warn!("Kimpanel: failed to request Kimpanel name (running as secondary?): {e}");
    }

    let dbus_address = session_bus_address();
    write_ibus_address_files(&dbus_address);

    // Announce the conversion-mode indicator once; every input context then
    // keeps it current with UpdateProperty.
    if let Some(kctxt) = &kimpanel_ctxt {
        let status = kimpanel_mode_property(false);
        let props = [status.as_str()];
        if let Err(e) = Kimpanel::register_properties(kctxt, &props).await {
            tracing::warn!("Kimpanel: register_properties failed: {e}");
        }
        if let Err(e) = Kimpanel::update_property(kctxt, &status).await {
            tracing::warn!("Kimpanel: update_property failed: {e}");
        }
    }

    // Notify any already-connected IBus clients that the keytao engine is active.
    // Chromium/CEF clients that connected before this signal can use GetGlobalEngine instead.
    if let Ok(signal_ctx) = SignalContext::new(&conn, "/org/freedesktop/IBus") {
        IBusBus::global_engine_changed(&signal_ctx, "keytao")
            .await
            .ok();
    }

    tracing::info!("IBus D-Bus backend ready ({})", dbus_address);
    frontend.connected();
    let server = conn.object_server();
    tokio::select! {
        () = watch_context_owners(changes, &server, &contexts) => {
            tracing::warn!("IBus D-Bus owner watch closed");
        }
        () = menu_voice.run_watcher(|| async {
            let Some(path) = active.lock().await.as_ref().map(|c| c.path.clone()) else {
                return std::ops::ControlFlow::Continue(None);
            };
            let Ok(iface) = server.interface::<_, InputContext>(&path).await else {
                return std::ops::ControlFlow::Continue(None);
            };
            let guard = iface.get().await;
            let ready = !guard.closed && guard.is_active_now().await && guard.session.input_policy().composing;
            let (clicked, wait) = menu_voice.try_claim(ready);
            if let (Some(clicked_at_ms), Some(ctxt)) = (clicked, guard.signal_ctxt.clone()) {
                guard.toggle_voice(&ctxt, true, voice_wiring::VoiceTrigger::Menu { clicked_at_ms }, None).await;
            }
            std::ops::ControlFlow::Continue(wait)
        }) => tracing::warn!("IBus voice toggle watch closed"),
        () = async {
            let mut messages = zbus::MessageStream::from(&conn);
            while let Some(message) = messages.next().await {
                if let Err(error) = message {
                    tracing::error!("IBus D-Bus connection lost: {error}");
                    return;
                }
            }
            tracing::warn!("IBus D-Bus connection closed");
        } => {}
    }
}

async fn context_owner_changes(
    conn: &zbus::Connection,
) -> zbus::Result<NameOwnerChangedStream<'static>> {
    DBusProxy::new(conn)
        .await?
        .receive_name_owner_changed_with_args(&[(2, "")])
        .await
}

#[cfg(test)]
#[path = "../../keytao-core/tests/support/smoke_fixture.rs"]
mod smoke_fixture;

#[cfg(test)]
mod tests {
    use super::*;
    use keytao_core::{key_policy, Candidate};
    use std::{process::Stdio, time::Duration};
    use tokio::io::{AsyncBufReadExt, BufReader};

    async fn create_test_context(client: &zbus::Connection, service: &str) -> OwnedObjectPath {
        client
            .call_method(
                Some(service),
                "/org/freedesktop/IBus",
                Some("org.freedesktop.IBus"),
                "CreateInputContext",
                &("disconnect-test",),
            )
            .await
            .unwrap()
            .body()
            .deserialize()
            .unwrap()
    }

    #[tokio::test]
    async fn disconnect_removes_all_client_contexts_and_releases_sessions() {
        let mut daemon = tokio::process::Command::new("dbus-daemon")
            .args(["--session", "--nofork", "--print-address=1"])
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .expect("start isolated D-Bus daemon");
        let mut address = String::new();
        tokio::time::timeout(
            Duration::from_secs(5),
            BufReader::new(daemon.stdout.take().unwrap()).read_line(&mut address),
        )
        .await
        .expect("D-Bus daemon start timeout")
        .unwrap();
        let connect = || {
            connection::Builder::address(address.trim())
                .unwrap()
                .build()
        };
        let server = connect().await.unwrap();
        let changes = context_owner_changes(&server).await.unwrap();
        let dir = smoke_fixture::scratch_dir("ibus-disconnect");
        keytao_core::engine_choice::set_enabled(&dir, false).unwrap();
        let contexts = ContextOwners::default();
        let objects = server.object_server();
        let (x11_panel_tx, panel_events) = std::sync::mpsc::channel();
        let kimpanel_path = "/org/kde/kimpanel/inputmethod";
        objects
            .at(
                "/org/freedesktop/IBus",
                IBusBus {
                    engine: CoreEngine::with_dirs(&dir, dir.to_string_lossy()),
                    ctx_counter: Arc::new(AtomicU64::new(1)),
                    contexts: contexts.clone(),
                    active: ActiveContext::default(),
                    menu_voice: Arc::new(ibus_shared::MenuVoiceSync::default()),
                    kimpanel_ctxt: Some(SignalContext::new(&server, kimpanel_path).unwrap()),
                    x11_panel_tx: Arc::new(x11_panel_tx),
                    x11_panel_available: true,
                    theme_resolver: Arc::new(ThemeResolver::with_system_scheme(
                        None,
                        None,
                        Some(keytao_theme::EffectiveColorScheme::Light),
                    )),
                },
            )
            .await
            .unwrap();

        let exercise = async {
            let client = connect().await.unwrap();
            let other = connect().await.unwrap();
            let service = server.unique_name().unwrap().as_str();
            let kimpanel = zbus::Proxy::new(
                &other,
                service,
                kimpanel_path,
                "org.kde.kimpanel.inputmethod",
            )
            .await
            .unwrap();
            let mut lookup_visibility = kimpanel.receive_signal("ShowLookupTable").await.unwrap();
            let mut sessions = Vec::new();
            for _ in 0..2 {
                let path = create_test_context(&client, service).await;
                let context = objects.interface::<_, InputContext>(&path).await.unwrap();
                let session = Arc::downgrade(&context.get().await.session);
                sessions.push((path, session));
            }
            let other_path = create_test_context(&other, service).await;
            for (connection, path) in [(&client, &sessions[0].0), (&other, &other_path)] {
                connection
                    .call_method(
                        Some(service),
                        path,
                        Some("org.freedesktop.IBus.InputContext"),
                        "FocusIn",
                        &(),
                    )
                    .await
                    .unwrap();
            }
            assert_eq!(panel_events.try_iter().count(), 2);
            let signal = lookup_visibility.next().await.unwrap();
            assert!(!signal.body().deserialize::<bool>().unwrap());

            {
                let context = objects
                    .interface::<_, InputContext>(&sessions[0].0)
                    .await
                    .unwrap();
                let input = context.get().await;
                let is_active = input.is_active_now().await;
                let mut state = ImeState::empty();
                state.candidates.push(Candidate {
                    text: "你".to_owned(),
                    comment: None,
                    ..Candidate::default()
                });
                input
                    .apply_ime_state(state, context.signal_context(), is_active)
                    .await;
            }
            assert!(panel_events.try_recv().is_err());

            client.close().await.unwrap();
            while sessions
                .iter()
                .any(|(_, session)| session.strong_count() != 0)
            {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            for (path, _) in &sessions {
                assert!(matches!(
                    objects.interface::<_, InputContext>(path).await,
                    Err(zbus::Error::InterfaceNotFound)
                ));
                assert!(matches!(
                    objects.interface::<_, InputContextService>(path).await,
                    Err(zbus::Error::InterfaceNotFound)
                ));
            }
            assert!(panel_events.try_recv().is_err());
            assert!(objects
                .interface::<_, InputContext>(&other_path)
                .await
                .is_ok());

            other
                .call_method(
                    Some(service),
                    &other_path,
                    Some("org.freedesktop.IBus.Service"),
                    "Destroy",
                    &(),
                )
                .await
                .unwrap();
            assert!(matches!(
                panel_events.try_recv(),
                Ok(OverlayPanelMessage::Hide)
            ));
            assert!(matches!(
                objects.interface::<_, InputContext>(&other_path).await,
                Err(zbus::Error::InterfaceNotFound)
            ));
            assert!(contexts.lock().unwrap().is_empty());
        };
        let result = tokio::select! {
            () = watch_context_owners(changes, &objects, &contexts) => panic!("D-Bus owner watch closed"),
            result = tokio::time::timeout(Duration::from_secs(5), exercise) => result,
        };
        fs::remove_dir_all(dir).unwrap();
        result.expect("client contexts were not released on disconnect");
    }

    #[test]
    fn empty_composition_backspace_bypasses_to_client() {
        let state = ImeState::empty();
        assert!(key_policy::should_bypass_empty_composition(
            0xff08, 0x10, &state
        ));
    }

    #[test]
    fn digits_are_not_intercepted_as_select_keys() {
        // The schema decides whether a digit selects a candidate; the shim must
        // never take that decision away from librime.
        let mut state = ImeState::empty();
        state.preedit = "ni".to_owned();
        state.candidates = vec![Candidate {
            text: "你".to_owned(),
            comment: None,
            ..Candidate::default()
        }];
        assert!(!key_policy::should_bypass_empty_composition(
            0x31, 0, &state
        ));
    }

    #[test]
    fn highlighted_candidate_requires_candidates() {
        let state = ImeState::empty();
        assert_eq!(key_policy::highlighted_candidate_index(&state), None);

        let mut state = ImeState::empty();
        state.candidates = vec![Candidate {
            text: "first".to_owned(),
            comment: None,
            ..Candidate::default()
        }];
        state.highlighted_candidate_index = 9;
        assert_eq!(key_policy::highlighted_candidate_index(&state), Some(0));
    }

    #[test]
    fn session_bus_address_uses_current_uid_fallback() {
        assert_eq!(
            session_bus_address_from(None, None, 501),
            "unix:path=/run/user/501/bus"
        );
        assert_eq!(
            session_bus_address_from(None, Some("/run/user/502".to_owned()), 501),
            "unix:path=/run/user/502/bus"
        );
        assert_eq!(
            session_bus_address_from(Some("unix:path=/tmp/bus".to_owned()), None, 501),
            "unix:path=/tmp/bus"
        );
    }

    #[tokio::test]
    async fn ibus_correction_requires_matching_surrounding_text_and_clears_when_missing_or_mismatched()
    {
        struct StaticProvider(Vec<keytao_core::PredictionItem>);
        impl keytao_core::PredictionProvider for StaticProvider {
            fn predict(
                &self,
                _request: &keytao_core::PredictionRequest,
            ) -> Result<Vec<keytao_core::PredictionItem>, String> {
                Ok(self.0.clone())
            }
        }

        let mut daemon = tokio::process::Command::new("dbus-daemon")
            .args(["--session", "--nofork", "--print-address=1"])
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .expect("start isolated D-Bus daemon");
        let mut address = String::new();
        tokio::time::timeout(
            Duration::from_secs(5),
            BufReader::new(daemon.stdout.take().unwrap()).read_line(&mut address),
        )
        .await
        .expect("D-Bus daemon start timeout")
        .unwrap();
        let connect = || {
            connection::Builder::address(address.trim())
                .unwrap()
                .build()
        };
        let server = connect().await.unwrap();
        let dir = smoke_fixture::scratch_dir("ibus-surrounding");
        smoke_fixture::write(&dir).unwrap();
        let dict = dir.join(format!("{}.dict.yaml", smoke_fixture::SCHEMA_ID));
        let text = fs::read_to_string(&dict).unwrap();
        fs::write(&dict, text.replace("甲\taa", "格试文本\taa")).unwrap();
        fs::write(
            dir.join(keytao_core::english_mode::SETTINGS_FILE),
            r#"{"cloudPrediction":{"enabled":true,"delayMs":0,"contextChars":8,"composing":false},"inputHabits":{"enabled":false}}"#,
        )
        .unwrap();
        let engine = CoreEngine::with_dirs(&dir, dir.to_string_lossy());
        engine.init().unwrap();
        engine.set_prediction_provider(Some(Arc::new(StaticProvider(vec![
            keytao_core::PredictionItem {
                text: "格式".into(),
                kind: keytao_core::PredictionKind::Correction,
                replace: Some("格试".into()),
                delete_chars: Some(4),
                commit_text: Some("格式文本".into()),
            },
            keytao_core::PredictionItem {
                text: "继续".into(),
                kind: keytao_core::PredictionKind::Phrase,
                replace: None,
                delete_chars: None,
                commit_text: None,
            },
        ]))));

        let contexts = ContextOwners::default();
        let objects = server.object_server();
        let (x11_panel_tx, _panel_events) = std::sync::mpsc::channel();
        objects
            .at(
                "/org/freedesktop/IBus",
                IBusBus {
                    engine,
                    ctx_counter: Arc::new(AtomicU64::new(1)),
                    contexts: contexts.clone(),
                    active: ActiveContext::default(),
                    menu_voice: Arc::new(ibus_shared::MenuVoiceSync::default()),
                    kimpanel_ctxt: None,
                    x11_panel_tx: Arc::new(x11_panel_tx),
                    x11_panel_available: false,
                    theme_resolver: Arc::new(ThemeResolver::with_system_scheme(
                        None,
                        None,
                        Some(keytao_theme::EffectiveColorScheme::Light),
                    )),
                },
            )
            .await
            .unwrap();

        let client = connect().await.unwrap();
        let service = server.unique_name().unwrap().as_str();
        let path = create_test_context(&client, service).await;
        client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "FocusIn",
                &(),
            )
            .await
            .unwrap();

        let ic_proxy = zbus::Proxy::new(
            &client,
            service,
            &path,
            "org.freedesktop.IBus.InputContext",
        )
        .await
        .unwrap();
        let mut delete_stream = ic_proxy
            .receive_signal("DeleteSurroundingText")
            .await
            .unwrap();
        let mut commit_stream = ic_proxy.receive_signal("CommitText").await.unwrap();

        let ctx_iface = objects.interface::<_, InputContext>(&path).await.unwrap();
        let session = ctx_iface.get().await.session.clone();
        session.select_schema(smoke_fixture::SCHEMA_ID).unwrap();
        session.set_ascii_mode(false);

        // Helper to trigger prediction by committing "格试文本".
        async fn trigger_prediction(session: &ImeSession) {
            let _ = session.process_key_result(b'a' as u32, 0);
            let _ = session.process_key_result(b'a' as u32, 0);
            let commit = session.select_candidate_on_page(0).unwrap();
            assert_eq!(commit.committed.as_deref(), Some("格试文本"));
            let deadline = Instant::now() + Duration::from_secs(5);
            while !session.peek_state().prediction {
                assert!(Instant::now() < deadline, "timed out waiting for prediction");
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        }

        // 1. Without SetSurroundingText: correction must be stripped, pure suggestion kept, no deletion.
        trigger_prediction(&session).await;
        {
            let input = ctx_iface.get().await;
            let is_active = input.is_active_now().await;
            input.surrounding_text.prune_session(&input.session);
            let state = input.session.peek_state();
            input
                .apply_ime_state(state, ctx_iface.signal_context(), is_active)
                .await;
        }
        let after_missing = session.peek_state();
        assert_eq!(
            after_missing.candidates.len(),
            1,
            "without surrounding text, correction must be cleared while pure suggestion remains: {:?}",
            after_missing.candidates
        );
        assert_eq!(after_missing.candidates[0].text, "继续");

        // 2. With matching SetSurroundingText (char offset 4, collapsed): correction IS shown and accepted.
        client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "SetSurroundingText",
                &(ibus_text_variant("格试文本"), 4u32, 4u32),
            )
            .await
            .unwrap();
        trigger_prediction(&session).await;
        {
            let input = ctx_iface.get().await;
            let is_active = input.is_active_now().await;
            let state = input.session.peek_state();
            assert_eq!(state.candidates.len(), 2);
            input
                .apply_ime_state(state, ctx_iface.signal_context(), is_active)
                .await;
        }
        // Accept candidate 0 ("格式" replacing "格试" -> deletes 3 chars "试文本", commits "式文本").
        client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "CandidateClicked",
                &(0u32, 1u32, 0u32),
            )
            .await
            .unwrap();
        let del = tokio::time::timeout(Duration::from_secs(2), delete_stream.next())
            .await
            .expect("expected DeleteSurroundingText for verified correction")
            .unwrap();
        assert_eq!(del.body().deserialize::<(i32, u32)>().unwrap(), (-3, 3));
        let _commit = tokio::time::timeout(Duration::from_secs(2), commit_stream.next())
            .await
            .expect("expected CommitText for verified correction")
            .unwrap();

        // 3. Mismatched SetSurroundingText clears correction and keeps pure suggestion.
        client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "SetSurroundingText",
                &(ibus_text_variant("格试文本"), 4u32, 4u32),
            )
            .await
            .unwrap();
        trigger_prediction(&session).await;
        assert_eq!(session.peek_state().candidates.len(), 2);
        client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "SetSurroundingText",
                &(ibus_text_variant("重要内容"), 4u32, 4u32),
            )
            .await
            .unwrap();
        let after_mismatch = session.peek_state();
        assert_eq!(after_mismatch.candidates.len(), 1);
        assert_eq!(after_mismatch.candidates[0].text, "继续");

        // 4. Selection in SetSurroundingText clears correction and keeps pure suggestion.
        client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "SetSurroundingText",
                &(ibus_text_variant("格试文本"), 4u32, 4u32),
            )
            .await
            .unwrap();
        trigger_prediction(&session).await;
        assert_eq!(session.peek_state().candidates.len(), 2);
        client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "SetSurroundingText",
                &(ibus_text_variant("格试文本"), 4u32, 2u32),
            )
            .await
            .unwrap();
        let after_selection = session.peek_state();
        assert_eq!(after_selection.candidates.len(), 1);
        assert_eq!(after_selection.candidates[0].text, "继续");

        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn ibus_forwarded_key_and_arrival_orders_and_require_surrounding_after_commit() {
        struct StaticProvider(Vec<keytao_core::PredictionItem>);
        impl keytao_core::PredictionProvider for StaticProvider {
            fn predict(
                &self,
                _request: &keytao_core::PredictionRequest,
            ) -> Result<Vec<keytao_core::PredictionItem>, String> {
                Ok(self.0.clone())
            }
        }

        let mut daemon = tokio::process::Command::new("dbus-daemon")
            .args(["--session", "--nofork", "--print-address=1"])
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .expect("start isolated D-Bus daemon");
        let mut address = String::new();
        tokio::time::timeout(
            Duration::from_secs(5),
            BufReader::new(daemon.stdout.take().unwrap()).read_line(&mut address),
        )
        .await
        .expect("D-Bus daemon start timeout")
        .unwrap();
        let connect = || {
            connection::Builder::address(address.trim())
                .unwrap()
                .build()
        };
        let server = connect().await.unwrap();
        let dir = smoke_fixture::scratch_dir("ibus-fwd-orders");
        smoke_fixture::write(&dir).unwrap();
        let dict = dir.join(format!("{}.dict.yaml", smoke_fixture::SCHEMA_ID));
        let text = fs::read_to_string(&dict).unwrap();
        fs::write(&dict, text.replace("甲\taa", "格试文本\taa")).unwrap();
        fs::write(
            dir.join(keytao_core::english_mode::SETTINGS_FILE),
            r#"{"cloudPrediction":{"enabled":true,"delayMs":0,"contextChars":8,"composing":false}}"#,
        )
        .unwrap();
        let engine = CoreEngine::with_dirs(&dir, dir.to_string_lossy());
        engine.init().unwrap();
        engine.set_prediction_provider(Some(Arc::new(StaticProvider(vec![
            keytao_core::PredictionItem {
                text: "格式".into(),
                kind: keytao_core::PredictionKind::Correction,
                replace: Some("格试".into()),
                delete_chars: Some(4),
                commit_text: Some("格式文本".into()),
            },
        ]))));

        let contexts = ContextOwners::default();
        let objects = server.object_server();
        let (x11_panel_tx, _panel_events) = std::sync::mpsc::channel();
        objects
            .at(
                "/org/freedesktop/IBus",
                IBusBus {
                    engine,
                    ctx_counter: Arc::new(AtomicU64::new(1)),
                    contexts: contexts.clone(),
                    active: ActiveContext::default(),
                    menu_voice: Arc::new(ibus_shared::MenuVoiceSync::default()),
                    kimpanel_ctxt: None,
                    x11_panel_tx: Arc::new(x11_panel_tx),
                    x11_panel_available: false,
                    theme_resolver: Arc::new(ThemeResolver::with_system_scheme(
                        None,
                        None,
                        Some(keytao_theme::EffectiveColorScheme::Light),
                    )),
                },
            )
            .await
            .unwrap();

        let client = connect().await.unwrap();
        let service = server.unique_name().unwrap().as_str();
        let path = create_test_context(&client, service).await;
        let ic_proxy = zbus::Proxy::new(
            &client,
            service,
            &path,
            "org.freedesktop.IBus.InputContext",
        )
        .await
        .unwrap();
        let mut require_surr_stream = ic_proxy
            .receive_signal("RequireSurroundingText")
            .await
            .unwrap();
        let mut delete_stream = ic_proxy
            .receive_signal("DeleteSurroundingText")
            .await
            .unwrap();

        client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "FocusIn",
                &(),
            )
            .await
            .unwrap();
        let _ = tokio::time::timeout(Duration::from_secs(2), require_surr_stream.next())
            .await
            .expect("FocusIn RequireSurroundingText");

        let ctx_iface = objects.interface::<_, InputContext>(&path).await.unwrap();
        let session = ctx_iface.get().await.session.clone();
        session.select_schema(smoke_fixture::SCHEMA_ID).unwrap();
        session.set_ascii_mode(false);

        // 1. PROBE ibus_forwarded_key: BackSpace, Left, Ctrl+A, Ctrl+Z, Ctrl+V
        // answered "not accepted" must invalidate surrounding_text and end prediction.
        for (keyval, mods) in [
            (key_policy::XK_BACK_SPACE, 0u32),
            (key_policy::XK_LEFT, 0u32),
            (b'a' as u32, keytao_core::RIME_MOD_CONTROL),
            (b'z' as u32, keytao_core::RIME_MOD_CONTROL),
            (b'v' as u32, keytao_core::RIME_MOD_CONTROL),
        ] {
            client
                .call_method(
                    Some(service),
                    &path,
                    Some("org.freedesktop.IBus.InputContext"),
                    "SetSurroundingText",
                    &(ibus_text_variant("格试文本"), 4u32, 4u32),
                )
                .await
                .unwrap();
            let accepted: bool = client
                .call_method(
                    Some(service),
                    &path,
                    Some("org.freedesktop.IBus.InputContext"),
                    "ProcessKeyEvent",
                    &(keyval, 0u32, mods),
                )
                .await
                .unwrap()
                .body()
                .deserialize()
                .unwrap();
            assert!(!accepted);
            let allows = ctx_iface
                .get()
                .await
                .surrounding_text
                .allows_inline_replacement(Some("格试文本"));
            assert!(
                !allows,
                "ibus_forwarded_key: keyval={keyval:#x} mods={mods:#x} must invalidate surrounding_text"
            );
        }

        // 2. Order B (prediction before echo) + RequireSurroundingText after CommitText.
        client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "SetSurroundingText",
                &(ibus_text_variant(""), 0u32, 0u32),
            )
            .await
            .unwrap();
        // Commit "格试文本" through ProcessKeyEvent ('a', 'a', Space).
        for keyval in [b'a' as u32, b'a' as u32, key_policy::XK_SPACE] {
            let _: bool = client
                .call_method(
                    Some(service),
                    &path,
                    Some("org.freedesktop.IBus.InputContext"),
                    "ProcessKeyEvent",
                    &(keyval, 0u32, 0u32),
                )
                .await
                .unwrap()
                .body()
                .deserialize()
                .unwrap();
        }
        // Must emit RequireSurroundingText after CommitText.
        tokio::time::timeout(Duration::from_secs(2), require_surr_stream.next())
            .await
            .expect("IBus must emit RequireSurroundingText after CommitText")
            .unwrap();
        // Wait for prediction to arrive BEFORE client echoes SetSurroundingText.
        let deadline = Instant::now() + Duration::from_secs(5);
        while !session.peek_state().prediction {
            assert!(Instant::now() < deadline, "timed out waiting for IBus Order B prediction");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        // Expected snapshot keeps card visible in Order B; real echo then permits Tab accept & delete.
        client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "SetSurroundingText",
                &(ibus_text_variant("格试文本"), 4u32, 4u32),
            )
            .await
            .unwrap();
        let tab_accepted: bool = client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "ProcessKeyEvent",
                &(key_policy::XK_TAB, 0u32, 0u32),
            )
            .await
            .unwrap()
            .body()
            .deserialize()
            .unwrap();
        assert!(tab_accepted, "IBus Order B: Tab must accept verified correction");
        let del = tokio::time::timeout(Duration::from_secs(2), delete_stream.next())
            .await
            .expect("IBus Order B: expected DeleteSurroundingText")
            .unwrap();
        assert_eq!(del.body().deserialize::<(i32, u32)>().unwrap(), (-3, 3));

        // 3. Order A (echo before prediction) + click (new SetSurroundingText) clears card.
        client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "SetSurroundingText",
                &(ibus_text_variant(""), 0u32, 0u32),
            )
            .await
            .unwrap();
        for keyval in [b'a' as u32, b'a' as u32, key_policy::XK_SPACE] {
            let _: bool = client
                .call_method(
                    Some(service),
                    &path,
                    Some("org.freedesktop.IBus.InputContext"),
                    "ProcessKeyEvent",
                    &(keyval, 0u32, 0u32),
                )
                .await
                .unwrap()
                .body()
                .deserialize()
                .unwrap();
        }
        client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "SetSurroundingText",
                &(ibus_text_variant("格试文本"), 4u32, 4u32),
            )
            .await
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while !session.peek_state().prediction {
            assert!(Instant::now() < deadline, "timed out waiting for IBus Order A prediction");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        // Click moves caret to unrelated text -> clears card; Tab is not accepted and deletes nothing.
        client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "SetSurroundingText",
                &(ibus_text_variant("别的内容"), 4u32, 4u32),
            )
            .await
            .unwrap();
        assert!(!session.peek_state().prediction);
        let tab_after_click: bool = client
            .call_method(
                Some(service),
                &path,
                Some("org.freedesktop.IBus.InputContext"),
                "ProcessKeyEvent",
                &(key_policy::XK_TAB, 0u32, 0u32),
            )
            .await
            .unwrap()
            .body()
            .deserialize()
            .unwrap();
        assert!(!tab_after_click);

        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn process_key_event_voice_toggle_disable_and_self_abort_never_deadlock_or_drop_hide() {
        let dir = smoke_fixture::scratch_dir("ibus-voice-b1");
        smoke_fixture::write(&dir).expect("write isolated Rime fixture");
        let _voice_guard = crate::voice::install_test_global_voice(
            Some(crate::voice::test_fake_helper(&dir, Some("语音测试"))),
            Some(std::path::PathBuf::from("/fake/model.gguf")),
        );
        crate::reload_bus::set_engine_enabled(true);

        let mut daemon = tokio::process::Command::new("dbus-daemon")
            .args(["--session", "--nofork", "--print-address=1"])
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .expect("start isolated D-Bus daemon");
        let mut address = String::new();
        tokio::time::timeout(
            Duration::from_secs(5),
            BufReader::new(daemon.stdout.take().unwrap()).read_line(&mut address),
        )
        .await
        .expect("D-Bus daemon start timeout")
        .unwrap();
        let conn = connection::Builder::address(address.trim())
            .unwrap()
            .build()
            .await
            .unwrap();
        let engine = CoreEngine::with_dirs(&dir, dir.to_string_lossy()).with_ime_host();
        engine.init().expect("init isolated Rime fixture");
        let session = crate::engine::create_session(&engine).unwrap();
        let cursor = Arc::new(CursorLocation::default());
        let path = "/org/freedesktop/IBus/InputContext_999";
        let signal_ctxt = SignalContext::new(&conn, path).unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        let tx = Arc::new(tx);
        let deployment = ibus_shared::IbusDeploymentHint::new(
            session.clone(),
            Some(signal_ctxt.clone()),
            None,
            "org.freedesktop.IBus.InputContext",
            Some(tx.clone()),
            cursor.clone(),
        );
        let ctx = InputContext {
            id: 999,
            path: OwnedObjectPath::try_from(path).unwrap(),
            active: ActiveContext::default(),
            menu_voice: Arc::new(ibus_shared::MenuVoiceSync::default()),
            closed: false,
            session,
            control_alt_tap: ControlAltTap::default(),
            swallowed_ai_keys: crate::ai_actions::SwallowedAiKeys::default(),
            deployment,
            kimpanel_ctxt: None,
            cursor,
            mode: ModeIndicator::new(),
            x11_panel_tx: tx,
            theme_resolver: Arc::new(ThemeResolver::with_system_scheme(
                None,
                None,
                Some(keytao_theme::EffectiveColorScheme::Light),
            )),
            content_type: ContentTypeState::new(),
            surrounding_text: IbusSurroundingText::default(),
            ui_state: Mutex::new(IbusUiState::default()),
            voice_task: Mutex::new(voice_wiring::VoiceTickerSlot::default()),
            signal_ctxt: Some(signal_ctxt.clone()),
        };

        // B1: exercise the REAL `InputContext::process_key_event` entry point with an
        // open composition + waiting finished voice text + Ctrl+Alt+R shortcut, under a
        // strict 5 s timeout so re-introducing the `self.active` lock deadlock fails here.
        let ctrl_alt = keytao_core::RIME_MOD_CONTROL | keytao_core::RIME_MOD_ALT;
        tokio::time::timeout(Duration::from_secs(5), async {
            // 1. Open a composition via real process_key_event.
            let _ = ctx
                .process_key_event(b'a' as u32, 38, 0, signal_ctxt.clone())
                .await;
            assert!(ctx.is_active_now().await);

            // 2. Press Ctrl+Alt+R via real process_key_event -> commits composition & starts voice.
            let _ = ctx
                .process_key_event(b'r' as u32, 27, ctrl_alt, signal_ctxt.clone())
                .await;
            // Release Ctrl+Alt+R so the shortcut key is not stuck swallowed.
            let _ = ctx
                .process_key_event(
                    b'r' as u32,
                    27,
                    ctrl_alt | keytao_core::RIME_RELEASE_MASK,
                    signal_ctxt.clone(),
                )
                .await;

            // 3. Wait until fake helper's Done text arrives (bounded condition wait,
            //    no fixed sleep), open a new composition, then press Ctrl+Alt+R again
            //    so WriteText fires inside process_key_event -> apply_voice_tick -> is_active_now().
            let deadline = Instant::now() + Duration::from_secs(3);
            while !voice::global().has_pending_text_for(ctx.field_id()) {
                assert!(
                    Instant::now() < deadline,
                    "timed out waiting for fake helper Done text"
                );
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            let _ = ctx
                .process_key_event(b'a' as u32, 38, 0, signal_ctxt.clone())
                .await;
            let _ = ctx
                .process_key_event(b'r' as u32, 27, ctrl_alt, signal_ctxt.clone())
                .await;

            // 4. Disable must cancel voice and deactivate cleanly without deadlock.
            ctx.disable(signal_ctxt.clone()).await;
            assert!(!ctx.is_active_now().await);
            assert!(!voice::global().is_active_for(ctx.field_id()));
        })
        .await
        .expect("IBus process_key_event / disable deadlocked on self.active");

        // Finding 5 & 7: verify a voice_task hitting CancelSensitive never aborts itself
        // before hide_voice_ui() finishes. Drain `rx` BEFORE arming the ticker and wait
        // for the condition with a strict deadline instead of a fixed sleep.
        conn.object_server().at(path, ctx).await.unwrap();
        let iface = conn
            .object_server()
            .interface::<_, InputContext>(path)
            .await
            .unwrap();
        let field = {
            let guard = iface.get().await;
            guard.activate_self().await;
            guard
                .apply_content_type(crate::engine::IBUS_INPUT_PURPOSE_PASSWORD, 0)
                .await;
            // Re-arm voice directly to simulate a dictation that was already running
            // when the field turned sensitive so the ticker hits CancelSensitive.
            let dictation = match voice::global().on_voice_toggle(guard.field_id(), true, true) {
                voice::ToggleOutcome::Handled(tick) => tick.dictation,
                other => panic!("expected Handled, got {other:?}"),
            };
            let deadline = Instant::now() + Duration::from_secs(3);
            while !voice::global().has_pending_text_for(guard.field_id()) {
                assert!(
                    Instant::now() < deadline,
                    "timed out waiting for fake helper Done text before CancelSensitive"
                );
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            // Drain any earlier VoiceHide emitted by disable / apply_content_type so the
            // assertion below only observes the hide sent by the voice_task itself.
            while rx.try_recv().is_ok() {}
            guard.ensure_voice_ticker(dictation, Duration::from_millis(10));
            guard.field_id()
        };
        let deadline = Instant::now() + Duration::from_secs(3);
        let mut saw_hide = false;
        while !(saw_hide && !voice::global().is_active_for(field)) {
            assert!(
                Instant::now() < deadline,
                "voice_task must complete hide_voice_ui and end dictation without self-aborting (saw_hide={saw_hide})"
            );
            while let Ok(msg) = rx.try_recv() {
                if matches!(msg, OverlayPanelMessage::VoiceHide) {
                    saw_hide = true;
                }
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }

        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn focus_in_and_enable_sync_voice_shortcut_gate() {
        let dir = smoke_fixture::scratch_dir("ibus-voice-gate");
        smoke_fixture::write(&dir).expect("write isolated Rime fixture");
        let guard = crate::voice::install_test_global_voice(None, None);

        let mut daemon = tokio::process::Command::new("dbus-daemon")
            .args(["--session", "--nofork", "--print-address=1"])
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .expect("start isolated D-Bus daemon");
        let mut address = String::new();
        tokio::time::timeout(
            Duration::from_secs(5),
            BufReader::new(daemon.stdout.take().unwrap()).read_line(&mut address),
        )
        .await
        .expect("D-Bus daemon start timeout")
        .unwrap();
        let conn = connection::Builder::address(address.trim())
            .unwrap()
            .build()
            .await
            .unwrap();
        let engine = CoreEngine::with_dirs(&dir, dir.to_string_lossy());
        engine.init().expect("init isolated Rime fixture");
        let session = crate::engine::create_session(&engine).unwrap();
        assert!(!session.voice_available());

        let cursor = Arc::new(CursorLocation::default());
        let path = "/org/freedesktop/IBus/InputContext_gate";
        let signal_ctxt = SignalContext::new(&conn, path).unwrap();
        let (tx, _rx) = std::sync::mpsc::channel();
        let tx = Arc::new(tx);
        let deployment = ibus_shared::IbusDeploymentHint::new(
            session.clone(),
            Some(signal_ctxt.clone()),
            None,
            "org.freedesktop.IBus.InputContext",
            Some(tx.clone()),
            cursor.clone(),
        );
        let ctx = InputContext {
            id: 998,
            path: OwnedObjectPath::try_from(path).unwrap(),
            active: ActiveContext::default(),
            menu_voice: Arc::new(ibus_shared::MenuVoiceSync::default()),
            closed: false,
            session,
            control_alt_tap: ControlAltTap::default(),
            swallowed_ai_keys: crate::ai_actions::SwallowedAiKeys::default(),
            deployment,
            kimpanel_ctxt: None,
            cursor,
            mode: ModeIndicator::new(),
            x11_panel_tx: tx,
            theme_resolver: Arc::new(ThemeResolver::with_system_scheme(
                None,
                None,
                Some(keytao_theme::EffectiveColorScheme::Light),
            )),
            content_type: ContentTypeState::new(),
            surrounding_text: IbusSurroundingText::default(),
            ui_state: Mutex::new(IbusUiState::default()),
            voice_task: Mutex::new(voice_wiring::VoiceTickerSlot::default()),
            signal_ctxt: Some(signal_ctxt.clone()),
        };

        guard.set_resolvers(
            Some(keytao_voice::HelperSpec {
                program: std::path::PathBuf::from("/usr/bin/true"),
                args: Vec::new(),
                mic: true,
            }),
            None,
        );
        ctx.focus_in(signal_ctxt.clone()).await;
        assert!(ctx.session.voice_available());

        guard.set_resolvers(None, None);
        ctx.enable(signal_ctxt).await;
        assert!(!ctx.session.voice_available());

        let _ = fs::remove_dir_all(dir);
    }
}
