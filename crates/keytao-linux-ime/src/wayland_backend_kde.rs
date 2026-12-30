//! KDE/KWin Wayland backend: zwp_input_method_unstable_v1.
//!
//! KWin 6 still exposes input methods through input-method-v1. Applications talk
//! text-input-v1/v2/v3 to KWin; the IME process talks input-method-v1 to KWin.

use std::{
    collections::HashSet,
    os::fd::{AsFd, AsRawFd},
    time::{Duration, Instant},
};

use keytao_core::{
    key_policy, runtime_log, ImeState, InputContextPolicy, RIME_MOD_ALT, RIME_MOD_CONTROL,
    RIME_MOD_LOCK, RIME_MOD_SHIFT, RIME_MOD_SUPER, RIME_RELEASE_MASK,
};
use keytao_theme::{ResolvedImeTheme, ThemeResolver};
use wayland_client::{
    delegate_noop,
    globals::{registry_queue_init, GlobalListContents},
    protocol::{
        wl_buffer::{self, WlBuffer},
        wl_compositor::WlCompositor,
        wl_keyboard::{self, WlKeyboard},
        wl_output::{self, WlOutput},
        wl_pointer::{self, WlPointer},
        wl_region::WlRegion,
        wl_registry,
        wl_seat::{self, WlSeat},
        wl_shm::WlShm,
        wl_shm_pool::WlShmPool,
        wl_surface::{self, WlSurface},
    },
    Connection, Dispatch, EventQueue, Proxy, QueueHandle, WEnum,
};
use wayland_protocols::wp::input_method::zv1::client::{
    zwp_input_method_context_v1::{self, ZwpInputMethodContextV1},
    zwp_input_method_v1::{self, ZwpInputMethodV1},
    zwp_input_panel_surface_v1::ZwpInputPanelSurfaceV1,
    zwp_input_panel_v1::ZwpInputPanelV1,
};
use wayland_protocols::wp::{
    fractional_scale::v1::client::{
        wp_fractional_scale_manager_v1::WpFractionalScaleManagerV1,
        wp_fractional_scale_v1::{self, WpFractionalScaleV1},
    },
    viewporter::client::{wp_viewport::WpViewport, wp_viewporter::WpViewporter},
};
use wayland_protocols::xdg::xdg_output::zv1::client::{
    zxdg_output_manager_v1::ZxdgOutputManagerV1,
    zxdg_output_v1::{self, ZxdgOutputV1},
};
use xkbcommon::xkb;

use crate::{
    engine::{
        candidate_panel_layout, client_preedit, panel_has_composition, shift_key_modifiers,
        ControlAltTap, CoreEngine, ImeSession,
    },
    ibus_shared::is_shift_key,
    kimpanel::KimpanelHandle,
    panel::{load_font, CardEntrance, PanelPointerState, PanelRenderer, WaylandPanel},
    panel_hit::{PanelClick, PanelHitAreas, PanelRect},
    reload_bus,
    surrounding::SurroundingText,
    voice::{self, BackendKind, FieldId, KeyIntercept},
    voice_wiring::{self, BackendVoiceGuard, KdeVoiceHost, KdeVoiceState},
    wayland_common::{
        deadline_active, key_repeats, key_sym, mode_hint_deadline, panel_poll_timeout_ms,
        poll_timeout_ms, preedit_cursor_bytes, strip_stale_corrections, take_expired_deadline,
        KeyRepeat, WaylandPanelBuffers, WaylandPanelScale,
    },
};

/// `BTN_LEFT` from linux/input-event-codes.h.
const BTN_LEFT: u32 = 0x110;

/// `zwp_text_input_v1::content_purpose::password`.  Note that v1 has no `pin`
/// and numbers its later purposes one lower than `zwp_text_input_v3`, so the
/// v3/IBus tables must not be reused here.
const TEXT_INPUT_V1_PURPOSE_PASSWORD: u32 = 8;
/// `zwp_text_input_v1::content_hint`: `hidden_text | sensitive_data`, which is
/// also what the protocol's `password` shorthand (0xc0) expands to.
const TEXT_INPUT_V1_HINT_SECRET: u32 = 0x40 | 0x80;

/// `wl_keyboard` only gained `repeat_info` in version 4, and the keyboard KWin
/// hands out through `zwp_input_method_context_v1::grab_keyboard` is version 1.
/// Nothing will ever report the user's settings there, so keys the IME consumed
/// would simply never repeat.  These are the xkb/Plasma defaults.
const WL_KEYBOARD_REPEAT_INFO_SINCE: u32 = 4;
const FALLBACK_REPEAT_RATE: i32 = 25;
const FALLBACK_REPEAT_DELAY: i32 = 600;

/// The session policy a `zwp_input_method_context_v1` content type maps to.
fn content_type_policy(hint: u32, purpose: u32) -> InputContextPolicy {
    if purpose == TEXT_INPUT_V1_PURPOSE_PASSWORD || hint & TEXT_INPUT_V1_HINT_SECRET != 0 {
        InputContextPolicy::sensitive()
    } else {
        InputContextPolicy::default()
    }
}

/// KWin deletes the context and its keyboard resource on deactivate. Sending
/// context.destroy or keyboard.release afterwards hits an invalid object (and
/// release is not even a request on the v1 keyboard returned by grab_keyboard).
/// Retire the client-side proxy too, so already queued events are ignored.
fn retire_proxy(proxy: impl Proxy) {
    if let Some(backend) = proxy.backend().upgrade() {
        let _ = backend.destroy_object(&proxy.id());
    }
}

struct App {
    session: ImeSession,
    control_alt_tap: ControlAltTap,
    swallowed_ai_keys: crate::ai_actions::SwallowedAiKeys,
    deployment: crate::engine::DeploymentHint,
    deployment_text: Option<&'static str>,
    theme_resolver: ThemeResolver,
    seat: Option<WlSeat>,
    input_method: Option<ZwpInputMethodV1>,
    context: Option<ZwpInputMethodContextV1>,
    keyboard: Option<WlKeyboard>,
    serial: u32,
    active: bool,
    mode_hint_until: Option<Instant>,
    xkb_context: xkb::Context,
    xkb_keymap: Option<xkb::Keymap>,
    xkb_state: Option<xkb::State>,
    xkb_base_state: Option<xkb::State>,
    mods: u32,
    last_key_time: u32,
    /// Serial of the last `wl_keyboard::key`; `context.key` has to echo that
    /// one back, not the `commit_state` serial.
    last_key_serial: u32,
    surrounding_text: SurroundingText,
    /// Keys whose press was handed to the client, so their release can be too.
    forwarded_keys: HashSet<u32>,
    key_repeat: KeyRepeat,
    ascii_mode: bool,
    kimpanel: Option<KimpanelHandle>,
    pending_kimpanel_state: Option<(ImeState, ResolvedImeTheme)>,
    /// Conversion mode waiting to be pushed to the Kimpanel indicator; the
    /// Kimpanel calls are async, so the event loop drains this.
    pending_kimpanel_mode: Option<bool>,
    clear_kimpanel: bool,
    globals_seen: Vec<String>,

    renderer: Option<PanelRenderer>,
    panel_scale: WaylandPanelScale,
    compositor: Option<WlCompositor>,
    shm: Option<WlShm>,
    input_panel: Option<ZwpInputPanelV1>,
    panel_surface: Option<WlSurface>,
    panel_popup: Option<ZwpInputPanelSurfaceV1>,
    panel_buffers: WaylandPanelBuffers,
    panel_redraw_pending: bool,
    panel_visible: bool,
    panel_showing_voice: bool,
    last_panel_physical_size: Option<(i32, i32)>,
    idle_trim_until: Option<Instant>,
    /// Where the candidates on screen were drawn; empty unless candidates are.
    panel_hit_areas: PanelHitAreas,
    pointer: Option<WlPointer>,
    /// Pointer position over the panel surface, `None` when it is elsewhere.
    pointer_pos: Option<(f64, f64)>,
    panel_pointer: PanelPointerState,
    card_entrance: CardEntrance,
    word_menu: Option<crate::engine::WordMenu>,
    ime_state: Option<ImeState>,
    voice: KdeVoiceState,
    menu_voice_gate: voice_wiring::MenuVoiceGate,
    voice_buttons: Vec<(PanelRect, keytao_theme::voice_bar::VoiceBarButtonAction)>,
    voice_pressed: Option<keytao_theme::voice_bar::VoiceBarButtonAction>,
}

struct PopupBuffer<'a> {
    buffer: &'a WlBuffer,
    physical: (i32, i32),
    logical: (i32, i32),
    damage_physical: Option<(i32, i32, i32, i32)>,
}

impl App {
    fn new(session: ImeSession, kimpanel: Option<KimpanelHandle>) -> Self {
        Self {
            session,
            control_alt_tap: ControlAltTap::default(),
            swallowed_ai_keys: crate::ai_actions::SwallowedAiKeys::default(),
            deployment: crate::engine::DeploymentHint::default(),
            deployment_text: None,
            theme_resolver: ThemeResolver::from_default_locations(),
            seat: None,
            input_method: None,
            context: None,
            keyboard: None,
            serial: 0,
            active: false,
            mode_hint_until: None,
            xkb_context: xkb::Context::new(xkb::CONTEXT_NO_FLAGS),
            xkb_keymap: None,
            xkb_state: None,
            xkb_base_state: None,
            mods: 0,
            last_key_time: 0,
            last_key_serial: 0,
            surrounding_text: SurroundingText::default(),
            forwarded_keys: HashSet::new(),
            key_repeat: KeyRepeat::default(),
            ascii_mode: false,
            kimpanel,
            pending_kimpanel_state: None,
            pending_kimpanel_mode: None,
            clear_kimpanel: true,
            globals_seen: Vec::new(),

            renderer: None,
            panel_scale: WaylandPanelScale::default(),
            compositor: None,
            shm: None,
            input_panel: None,
            panel_surface: None,
            panel_popup: None,
            panel_buffers: WaylandPanelBuffers::default(),
            panel_redraw_pending: false,
            panel_visible: false,
            panel_showing_voice: false,
            last_panel_physical_size: None,
            idle_trim_until: None,
            panel_hit_areas: PanelHitAreas::default(),
            pointer: None,
            pointer_pos: None,
            panel_pointer: PanelPointerState::default(),
            card_entrance: CardEntrance::default(),
            word_menu: None,
            ime_state: None,
            voice: KdeVoiceState::new(),
            menu_voice_gate: voice_wiring::MenuVoiceGate::default(),
            voice_buttons: Vec::new(),
            voice_pressed: None,
        }
    }

    fn field_id(&self) -> FieldId {
        self.voice.field_id()
    }

    fn uses_kimpanel_only_for_voice(&self) -> bool {
        self.renderer.is_none()
            || self.compositor.is_none()
            || self.input_panel.is_none()
            || self.shm.is_none()
    }

    fn sync_kimpanel_voice_aux(&mut self, text: Option<String>) {
        if self.voice.voice_aux_last == text {
            return;
        }
        self.voice.voice_aux_last = text.clone();
        if self.uses_kimpanel_only_for_voice() {
            if let Some(kimpanel) = &self.kimpanel {
                kimpanel.show_deployment_hint(text.as_deref());
            }
        }
    }

    fn clear_voice_ui(&mut self) {
        self.voice.voice_bar = None;
        self.voice.voice_poll_ms = -1;
        self.voice_buttons.clear();
        self.voice_pressed = None;
        self.sync_kimpanel_voice_aux(None);
    }

    /// Single "this field has ended" entry point for KDE Wayland (called by
    /// `Activate`, `Deactivate`, `Reset`, and sensitive `ContentType`).
    fn end_voice_field(&mut self, reason: voice::FieldEnd) -> bool {
        let ended = self.voice.end_field(voice::global(), reason);
        self.voice_buttons.clear();
        self.voice_pressed = None;
        self.sync_kimpanel_voice_aux(None);
        ended
    }

    fn has_open_composition(&self) -> bool {
        let state = self.session.peek_state();
        let theme = self.theme_resolver.current_for_key_path();
        panel_has_composition(&state, &theme.ui)
            || !state.preedit.is_empty()
            || !state.candidates.is_empty()
    }

    fn voice_button_at(
        &self,
        x: f64,
        y: f64,
    ) -> Option<keytao_theme::voice_bar::VoiceBarButtonAction> {
        let fx = x as f32;
        let fy = y as f32;
        self.voice_buttons.iter().find_map(|(r, action)| {
            (fx >= r.x && fx <= r.x + r.width && fy >= r.y && fy <= r.y + r.height)
                .then_some(*action)
        })
    }

    fn sync_voice_bar_ui(&mut self, has_bar: bool, had_bar: bool, qh: &QueueHandle<Self>) {
        if has_bar {
            if self.panel_surface.is_none() {
                self.create_panel_popup(qh);
            }
            let theme = self.theme_resolver.current_for_key_path();
            self.redraw_panel_with_theme(&theme, qh);
        } else if had_bar {
            self.voice_buttons.clear();
            self.voice_pressed = None;
            let theme = self.theme_resolver.current_for_key_path();
            self.redraw_panel_with_theme(&theme, qh);
        }
    }

    fn with_voice_host<F>(&mut self, qh: &QueueHandle<Self>, action: F)
    where
        F: FnOnce(&mut KdeVoiceState, &mut dyn KdeVoiceHost),
    {
        let mut voice_state = std::mem::take(&mut self.voice);
        let mut bar_sync = None;
        {
            struct Host<'a> {
                app: &'a mut App,
                bar_sync: &'a mut Option<(bool, bool)>,
            }
            impl KdeVoiceHost for Host<'_> {
                fn has_context(&self) -> bool {
                    self.app.context.is_some()
                }
                fn active(&self) -> bool {
                    self.app.active
                }
                fn policy_composing(&self) -> bool {
                    self.app.session.input_policy().composing
                }
                fn engine_enabled(&self) -> bool {
                    reload_bus::engine_enabled()
                }
                fn has_open_composition(&self) -> bool {
                    self.app.has_open_composition()
                }
                fn uses_kimpanel_only(&self) -> bool {
                    self.app.uses_kimpanel_only_for_voice()
                }
                fn commit_composition_alone(&mut self) {
                    let theme = self.app.theme_resolver.current_for_key_path();
                    if let Some(committed) = self.app.session.commit_composition() {
                        self.app.commit_state_to_context(&committed, &theme);
                    }
                    self.app.clear_kimpanel();
                    self.app.ime_state = None;
                }
                fn commit_toggle_composition(&mut self) {
                    self.commit_composition_alone();
                }
                fn commit_voice_text(&mut self, text: &str) -> bool {
                    let Some(ctx) = &self.app.context else {
                        return false;
                    };
                    // Never log recognized voice text; break habit chain on voice commit.
                    self.app.session.invalidate_prediction_context();
                    ctx.commit_string(self.app.serial, text.to_owned());
                    self.app.surrounding_text.apply_commit("", text);
                    true
                }
                fn sync_kimpanel_aux(&mut self, text: Option<String>) {
                    if self.app.uses_kimpanel_only_for_voice() {
                        if let Some(kimpanel) = &self.app.kimpanel {
                            kimpanel.show_deployment_hint(text.as_deref());
                        }
                    }
                }
                fn sync_voice_bar(&mut self, has_bar: bool, had_bar: bool) {
                    *self.bar_sync = Some((has_bar, had_bar));
                }
                fn record_swallowed(&mut self, key: crate::ai_actions::LinuxPhysicalKey) {
                    self.app.swallowed_ai_keys.record_swallowed(key);
                }
            }
            let mut host = Host {
                app: self,
                bar_sync: &mut bar_sync,
            };
            action(&mut voice_state, &mut host);
        }
        self.voice = voice_state;
        if self.uses_kimpanel_only_for_voice() {
            self.voice_buttons.clear();
            self.voice_pressed = None;
        }
        if let Some((has_bar, had_bar)) = bar_sync {
            self.sync_voice_bar_ui(has_bar, had_bar, qh);
        } else if self.panel_visible && self.ime_state.is_none() && self.voice.voice_bar.is_none() {
            self.redraw_panel(qh);
        }
    }

    fn apply_voice_tick(&mut self, tick: voice::VoiceTick, qh: &QueueHandle<Self>) {
        self.with_voice_host(qh, |voice_state, host| {
            voice_state.apply_tick(tick, voice::global(), host);
        });
    }

    fn tick_voice(&mut self, qh: &QueueHandle<Self>) {
        let field = self.field_id();
        if !voice::global().is_active_for(field)
            && self.voice.voice_bar.is_none()
            && self.voice.voice_aux_last.is_none()
        {
            self.voice.voice_poll_ms = -1;
            return;
        }
        let comp_open = self.has_open_composition();
        let tick = voice::global().tick(field, comp_open);
        self.apply_voice_tick(tick, qh);
    }

    fn maybe_claim_menu_voice_toggle(&mut self, qh: &QueueHandle<Self>, now: Instant) -> bool {
        let ready =
            self.active && self.context.is_some() && self.session.input_policy().composing;
        let Some(clicked_at_ms) =
            self.menu_voice_gate
                .try_claim(now, ready, reload_bus::claim_voice_toggle_request)
        else {
            return false;
        };
        crate::engine::sync_voice_available(&self.session, voice::global().is_available());
        let has_open_comp = self.has_open_composition();
        self.with_voice_host(qh, |voice_state, host| {
            let _ = voice_state.handle_toggle(
                voice_wiring::VoiceTrigger::Menu { clicked_at_ms },
                has_open_comp,
                voice::global(),
                host,
            );
        });
        true
    }

    /// Stop using the context as soon as KWin deactivates or replaces it.
    fn reset_context_state(&mut self, reason: voice::FieldEnd) {
        let _ = self.end_voice_field(reason);
        self.menu_voice_gate.on_focus_out();
        self.control_alt_tap.clear();
        self.swallowed_ai_keys.clear();
        self.deployment.reset();
        self.deployment_text = None;
        if let Some(kimpanel) = &self.kimpanel {
            kimpanel.show_deployment_hint(None);
        }
        self.active = false;
        self.mode_hint_until = None;
        self.key_repeat.cancel();
        self.forwarded_keys.clear();
        if let Some(keyboard) = self.keyboard.take() {
            retire_proxy(keyboard);
        }
        if let Some(context) = self.context.take() {
            retire_proxy(context);
        }
        self.serial = 0;
        self.last_key_serial = 0;
        self.last_key_time = 0;
        self.surrounding_text.invalidate();
        self.mods = 0;
        self.xkb_keymap = None;
        self.xkb_state = None;
        self.xkb_base_state = None;
        self.key_repeat = KeyRepeat::default();
        self.session.reset();
        self.pending_kimpanel_state = None;
        self.clear_kimpanel = true;
        self.hide_panel_popup();
    }

    fn fire_key_repeat(&mut self, qh: &QueueHandle<Self>) {
        let Some(key) = self.key_repeat.key() else {
            return;
        };
        self.handle_key_event(key, wl_keyboard::KeyState::Pressed, qh);
        crate::request_claim();
        self.key_repeat.advance(key);
    }

    fn is_prediction_loading(&self) -> bool {
        self.panel_visible
            && self
                .ime_state
                .as_ref()
                .is_some_and(|state| state.prediction_loading)
    }

    /// Milliseconds until the next timer fires, or -1 when nothing is pending.
    fn poll_timeout_ms(&self) -> i32 {
        let base = poll_timeout_ms([
            self.mode_hint_until,
            self.key_repeat.next_deadline(),
            self.idle_trim_until,
        ]);
        let mut timeout = panel_poll_timeout_ms(
            base,
            self.panel_visible && self.card_entrance.is_active(),
            self.panel_buffers.available_slot().is_some(),
            self.is_prediction_loading(),
            self.deployment_text.is_some(),
        );
        if self.voice.voice_poll_ms >= 0 {
            let effective_voice =
                if self.voice.voice_poll_ms <= 16 && self.panel_buffers.available_slot().is_none() {
                    80
                } else {
                    self.voice.voice_poll_ms
                };
            if timeout < 0 || effective_voice < timeout {
                timeout = effective_voice;
            }
        }
        let menu_settle = self.menu_voice_gate.poll_timeout_ms(
            Instant::now(),
            self.active && self.context.is_some() && self.session.input_policy().composing,
        );
        if menu_settle >= 0 && (timeout < 0 || menu_settle < timeout) {
            timeout = menu_settle;
        }
        timeout
    }

    fn refresh_deployment_hint(
        &mut self,
        theme: Option<&ResolvedImeTheme>,
        qh: &QueueHandle<Self>,
    ) {
        let hint = self.deployment.hint();
        if hint != self.deployment_text {
            self.deployment_text = hint;
            let resolved;
            let theme = if let Some(theme) = theme {
                theme
            } else {
                resolved = self.theme_resolver.current_for_key_path();
                &resolved
            };
            self.show_panel(
                self.ime_state.clone().unwrap_or_else(ImeState::empty),
                theme,
                qh,
            );
        }
    }

    fn sync_deployment_aux(&self) {
        if self.renderer.is_none() || self.panel_surface.is_none() {
            if let Some(kimpanel) = &self.kimpanel {
                let hint = keytao_core::DeploymentState::visible_hint(
                    self.deployment_text,
                    self.ime_state
                        .as_ref()
                        .is_some_and(|state| !state.candidates.is_empty()),
                );
                kimpanel.show_deployment_hint(hint);
            }
        }
    }

    fn prune_session_corrections(&self) -> bool {
        crate::surrounding::retain_verified_corrections(&self.session, &self.surrounding_text)
    }

    fn handle_prediction(&mut self, qh: &QueueHandle<Self>) {
        if !self.active || !reload_bus::engine_enabled() || !self.session.input_policy().composing {
            return;
        }
        let pruned = self.prune_session_corrections();
        let mut state = self.session.peek_state();
        strip_stale_corrections(&mut state, &self.surrounding_text);
        if state.prediction
            || state.cloud_start.is_some()
            || state.prediction_loading
            || self.panel_visible
            || pruned
        {
            let theme = self.theme_resolver.current_for_key_path();
            self.update_kimpanel(&state, &theme);
            self.show_panel(state, &theme, qh);
        }
    }

    /// Drop the UI built from the dictionaries a reload just replaced.
    fn handle_reload(&mut self) {
        tracing::info!("KDE Wayland IME: clearing composition after librime reload");
        self.key_repeat.cancel();
        self.control_alt_tap.clear();
        self.swallowed_ai_keys.clear();
        self.deployment.reset();
        self.surrounding_text.invalidate();
        self.session.clear_composition();
        self.clear_context_preedit();
        self.clear_kimpanel();
        self.mode_hint_until = None;
        if !reload_bus::engine_enabled() {
            voice::global().on_daemon_disabled();
            self.clear_voice_ui();
        }
        self.hide_panel_popup();
        self.deployment_text = None;
    }

    /// Apply a `content_type` event: password fields stop composing so that no
    /// secret reaches librime, the candidate window or Kimpanel.
    fn apply_content_type(&mut self, hint: u32, purpose: u32) {
        let policy = content_type_policy(hint, purpose);
        if !policy.composing {
            self.control_alt_tap.clear();
            self.swallowed_ai_keys.clear();
            self.deployment.reset();
            self.deployment_text = None;
            if self.end_voice_field(voice::FieldEnd::Other) {
                self.hide_panel_popup();
            }
            if let Some(kimpanel) = &self.kimpanel {
                kimpanel.show_deployment_hint(None);
            }
        }
        let previous = self.session.input_policy();
        self.session.set_input_policy(policy);
        if !policy.composing {
            self.surrounding_text.invalidate();
        }
        if previous.composing && !policy.composing {
            tracing::debug!("KDE: sensitive content type, passing keys through");
            self.key_repeat.cancel();
            self.clear_context_preedit();
            self.clear_kimpanel();
            self.hide_panel_popup();
        }
    }

    /// Single place where the KDE popup surface buffer is attached or detached
    /// and `panel_visible` is updated.
    fn commit_panel_buffer(&mut self, next: Option<PopupBuffer<'_>>, showing_voice: bool) {
        let Some(surface) = &self.panel_surface else {
            if next.is_none() {
                self.panel_visible = false;
                if self.panel_showing_voice {
                    self.panel_showing_voice = false;
                    if let Some(renderer) = self.renderer.as_mut() {
                        renderer.release_voice_background();
                    }
                }
            }
            return;
        };
        match next {
            Some(buf) => {
                self.idle_trim_until = None;
                let same_size =
                    self.panel_visible && self.last_panel_physical_size == Some(buf.physical);
                surface.attach(Some(buf.buffer), 0, 0);
                if surface.version() >= 4 {
                    if let Some((dx, dy, dw, dh)) = buf.damage_physical.filter(|_| same_size) {
                        surface.damage_buffer(dx, dy, dw, dh);
                    } else {
                        surface.damage_buffer(0, 0, buf.physical.0, buf.physical.1);
                    }
                } else {
                    surface.damage(0, 0, buf.logical.0, buf.logical.1);
                }
                surface.commit();
                self.last_panel_physical_size = Some(buf.physical);
                self.panel_visible = true;
                self.panel_showing_voice = showing_voice;
            }
            None => {
                surface.attach(None, 0, 0);
                surface.commit();
                self.last_panel_physical_size = None;
                if self.panel_visible {
                    self.panel_visible = false;
                    self.idle_trim_until = Some(Instant::now() + crate::panel::IDLE_CACHE_TRIM_DELAY);
                }
                if self.panel_showing_voice {
                    self.panel_showing_voice = false;
                    if let Some(renderer) = self.renderer.as_mut() {
                        renderer.release_voice_background();
                    }
                }
            }
        }
    }

    fn create_panel_popup(&mut self, qh: &QueueHandle<Self>) {
        let (Some(compositor), Some(panel_manager), Some(shm)) =
            (&self.compositor, &self.input_panel, &self.shm)
        else {
            return;
        };
        // 1x1 transparent dummy buffer to make surface valid for KWin
        let buffer = match self.panel_buffers.write(0, shm, qh, (1, 1), 1, &[0; 4]) {
            Ok(buffer) => buffer.clone(),
            Err(e) => {
                tracing::warn!("failed to create dummy SHM buffer: {e}");
                return;
            }
        };
        let surface = compositor.create_surface(qh, ());
        self.panel_scale.attach_surface(&surface, qh);
        let popup = panel_manager.get_input_panel_surface(&surface, qh, ());
        popup.set_overlay_panel();

        self.panel_surface = Some(surface);
        self.panel_popup = Some(popup);
        self.commit_panel_buffer(
            Some(PopupBuffer {
                buffer: &buffer,
                physical: (1, 1),
                logical: (1, 1),
                damage_physical: None,
            }),
            false,
        );
    }

    fn hide_panel_popup(&mut self) {
        self.word_menu = None;
        self.commit_panel_buffer(None, false);
        self.panel_redraw_pending = false;
        self.panel_hit_areas = PanelHitAreas::default();
        self.voice_buttons.clear();
        self.voice_pressed = None;
        self.panel_pointer.clear();
        self.card_entrance.clear();
        self.ime_state = None;
    }

    fn redraw_panel(&mut self, qh: &QueueHandle<Self>) {
        let theme = self.theme_resolver.current_for_key_path();
        self.redraw_panel_with_theme(&theme, qh);
    }

    fn redraw_panel_with_theme(&mut self, theme: &ResolvedImeTheme, qh: &QueueHandle<Self>) {
        let Some(surface) = self.panel_surface.clone() else {
            return;
        };
        if self.renderer.is_none() || self.shm.is_none() {
            return;
        }

        self.panel_scale.attach_surface(&surface, qh);
        let show_hint = deadline_active(self.mode_hint_until);
        let menu = self.word_menu.as_ref().map(|menu| menu.display());
        let state = menu.as_ref().or_else(|| {
            self.ime_state
                .as_ref()
                .filter(|state| panel_has_composition(state, &theme.ui))
        });
        let deployment_hint =
            keytao_core::DeploymentState::visible_hint(self.deployment_text, state.is_some());
        let text_hint = deployment_hint.or_else(|| {
            self.ime_state
                .as_ref()
                .filter(|_| show_hint)
                .and_then(|state| state.switch_hint.as_deref())
        });
        if state.is_none() && !show_hint && deployment_hint.is_none() {
            if let Some(frame) = self.voice.voice_bar.clone() {
                let Some(slot) = self.panel_buffers.available_slot() else {
                    self.panel_redraw_pending = true;
                    return;
                };
                self.panel_redraw_pending = false;
                let scale = self.panel_scale.scale(&surface);
                let rendered = self
                    .renderer
                    .as_mut()
                    .unwrap()
                    .render_wayland_voice_bar(&frame, scale, theme);
                if rendered.width == 0 || rendered.height == 0 || rendered.pixels.is_empty() {
                    self.hide_panel_popup();
                    return;
                }
                let buffer = match self.panel_buffers.write(
                    slot,
                    self.shm.as_ref().unwrap(),
                    qh,
                    (rendered.width, rendered.height),
                    rendered.raster_width,
                    &rendered.pixels,
                ) {
                    Ok(buffer) => buffer.clone(),
                    Err(e) => {
                        tracing::warn!("failed to write KDE voice bar SHM buffer: {e}");
                        return;
                    }
                };
                if let Some(compositor) = self.compositor.as_ref() {
                    let region = compositor.create_region(qh, ());
                    for (rect, _) in &rendered.buttons {
                        let rx = rect.x.floor().max(0.0) as i32;
                        let ry = rect.y.floor().max(0.0) as i32;
                        let rw = rect.width.ceil().max(0.0) as i32;
                        let rh = rect.height.ceil().max(0.0) as i32;
                        if rw > 0 && rh > 0 {
                            region.add(rx, ry, rw, rh);
                        }
                    }
                    surface.set_input_region(Some(&region));
                    region.destroy();
                }
                self.panel_scale.configure_surface(
                    &surface,
                    rendered.logical_width,
                    rendered.logical_height,
                );
                self.panel_hit_areas = PanelHitAreas::default();
                self.voice_buttons = rendered.buttons;
                self.commit_panel_buffer(
                    Some(PopupBuffer {
                        buffer: &buffer,
                        physical: (rendered.width as i32, rendered.height as i32),
                        logical: (rendered.logical_width as i32, rendered.logical_height as i32),
                        damage_physical: None,
                    }),
                    true,
                );
                return;
            }
            self.hide_panel_popup();
            return;
        }
        self.voice_buttons.clear();
        self.voice_pressed = None;
        let Some(slot) = self.panel_buffers.available_slot() else {
            self.panel_redraw_pending = true;
            self.card_entrance.expire_if_finished(Instant::now());
            return;
        };
        self.panel_redraw_pending = false;
        let scale = self.panel_scale.scale(&surface);
        let now = Instant::now();
        let include_preedit = !theme.ui.effective_embedded_composition();
        let entrance = if text_hint.is_none() {
            if let Some(state) = state {
                self.card_entrance
                    .update(state, true, include_preedit, now);
                self.card_entrance.sample(scale, now)
            } else {
                self.card_entrance.clear();
                None
            }
        } else {
            self.card_entrance.clear();
            None
        };
        let WaylandPanel {
            pixels,
            raster_width,
            width: w,
            height: h,
            logical_width,
            logical_height,
            hit_areas,
            box_rects,
            dirty_rect,
        } = self.renderer.as_mut().unwrap().render_wayland_with_entrance(
            state,
            self.ascii_mode,
            scale,
            self.panel_scale.screen_width(),
            text_hint,
            theme,
            self.panel_pointer,
            entrance,
        );
        if w == 0 || h == 0 || pixels.is_empty() {
            self.hide_panel_popup();
            return;
        }
        if self.panel_visible
            && !self.panel_showing_voice
            && self.last_panel_physical_size == Some((w as i32, h as i32))
            && dirty_rect == Some((0, 0, 0, 0))
        {
            self.panel_hit_areas = hit_areas;
            return;
        }
        let buffer = match self.panel_buffers.write(
            slot,
            self.shm.as_ref().unwrap(),
            qh,
            (w, h),
            raster_width,
            &pixels,
        ) {
            Ok(buffer) => buffer.clone(),
            Err(e) => {
                tracing::warn!("failed to write panel SHM buffer: {e}");
                return;
            }
        };
        // Only the drawn boxes take pointer events; the gap, empty space beside
        // the narrower box, and transient mode hints let clicks through.
        if let Some(compositor) = self.compositor.as_ref() {
            let region = compositor.create_region(qh, ());
            for rect in &box_rects {
                let rx = rect.x.floor().max(0.0) as i32;
                let ry = rect.y.floor().max(0.0) as i32;
                let rw = rect.width.ceil().max(0.0) as i32;
                let rh = rect.height.ceil().max(0.0) as i32;
                if rw > 0 && rh > 0 {
                    region.add(rx, ry, rw, rh);
                }
            }
            surface.set_input_region(Some(&region));
            region.destroy();
        }
        self.panel_scale
            .configure_surface(&surface, logical_width, logical_height);
        self.panel_hit_areas = hit_areas;
        let damage_physical = dirty_rect
            .filter(|&(_, _, dw, dh)| dw > 0 && dh > 0)
            .map(|(dx, dy, dw, dh)| (dx as i32, dy as i32, dw as i32, dh as i32));
        self.commit_panel_buffer(
            Some(PopupBuffer {
                buffer: &buffer,
                physical: (w as i32, h as i32),
                logical: (logical_width as i32, logical_height as i32),
                damage_physical,
            }),
            false,
        );
    }

    fn show_panel(&mut self, mut state: ImeState, theme: &ResolvedImeTheme, qh: &QueueHandle<Self>) {
        self.word_menu = None;
        // The content changes, so a press or hover on what was drawn before
        // must not carry over to what is drawn now.
        self.panel_pointer.clear();
        strip_stale_corrections(&mut state, &self.surrounding_text);
        let has_content = self.renderer.is_some() && panel_has_composition(&state, &theme.ui);
        if state.switch_hint.is_some() {
            self.mode_hint_until = Some(mode_hint_deadline(
                self.renderer
                    .as_ref()
                    .map(|_| Duration::from_secs_f32(theme.mode_hint.duration)),
            ));
        } else if has_content
            || !state.candidates.is_empty()
            || self.ime_state.as_ref().is_some_and(|state| state.switch_hint.is_some())
        {
            // A hint's timeout must never hide candidates typed after it.
            self.mode_hint_until = None;
        }
        let show_hint = deadline_active(self.mode_hint_until);
        self.ime_state = Some(state);
        if has_content
            || show_hint
            || self.deployment_text.is_some()
            || self.voice.voice_bar.is_some()
        {
            if self.panel_surface.is_none() {
                self.create_panel_popup(qh);
            }
            self.redraw_panel_with_theme(theme, qh);
        } else {
            self.hide_panel_popup();
        }
        self.sync_deployment_aux();
    }

    fn update_ascii_mode(
        &mut self,
        ascii_mode: bool,
        theme: &ResolvedImeTheme,
        qh: &QueueHandle<Self>,
    ) {
        if ascii_mode == self.ascii_mode {
            return;
        }
        self.ascii_mode = ascii_mode;
        // The Plasma indicator keeps the mode it was told about last, so it has
        // to be told again whenever Rime switches.
        self.pending_kimpanel_mode = Some(ascii_mode);
        self.mode_hint_until = Some(mode_hint_deadline(
            self.renderer
                .as_ref()
                .map(|_| Duration::from_secs_f32(theme.mode_hint.duration)),
        ));
        self.show_panel(ImeState::empty(), theme, qh);
        tracing::info!("IME mode changed: {}", if ascii_mode { "EN" } else { "CN" });
    }

    fn commit_state_to_context(&mut self, state: &ImeState, theme: &ResolvedImeTheme) {
        let allow_inline_replacement = state.delete_before > 0
            && self
                .surrounding_text
                .allows_inline_replacement(state.replace_original.as_deref());
        let Some(ctx) = &self.context else { return };
        if let Some(committed) = &state.committed {
            if !committed.is_empty() {
                if state.delete_before > 0 {
                    if !allow_inline_replacement {
                        tracing::debug!("KDE inline correction skipped: surrounding text mismatch");
                    } else if let Some(original) = state
                        .replace_original
                        .as_deref()
                        .filter(|s| !s.is_empty())
                    {
                        let (del_suffix, ins_suffix) =
                            crate::surrounding::minimal_inline_replacement(original, committed);
                        if !del_suffix.is_empty() {
                            let before_bytes = del_suffix.len();
                            ctx.delete_surrounding_text(-(before_bytes as i32), before_bytes as u32);
                        }
                        if !ins_suffix.is_empty() {
                            tracing::debug!(
                                "KDE commit_string (correction): del={}B ins={} chars",
                                del_suffix.len(),
                                ins_suffix.chars().count()
                            );
                            ctx.commit_string(self.serial, ins_suffix.to_owned());
                        }
                        self.surrounding_text.apply_commit(del_suffix, ins_suffix);
                    }
                } else {
                    tracing::debug!("KDE commit_string: {} chars", committed.chars().count());
                    tracing::trace!("KDE commit_string: {committed:?}");
                    ctx.commit_string(self.serial, committed.clone());
                    self.surrounding_text.apply_commit("", committed);
                }
            }
        }
        let has_floating_panel = self.kimpanel.is_some()
            || (self.renderer.is_some()
                && self.compositor.is_some()
                && self.shm.is_some()
                && self.input_panel.is_some());
        let (preedit, caret) = client_preedit(state, &theme.ui, has_floating_panel);
        if theme.ui.hide_candidate_panel && !state.is_package_switcher() {
            // text-input-v1 highlight style; the span is measured in UTF-8 bytes.
            ctx.preedit_styling(0, preedit.len() as u32, 4);
        }
        ctx.preedit_cursor(preedit_cursor_bytes(preedit, caret));
        // The third argument is what the client commits if the text input is
        // reset while composing (typically on unfocus). It stays empty, like
        // every other frontend: an unfinished code never reaches the document.
        ctx.preedit_string(self.serial, preedit.to_owned(), String::new());
    }

    fn clear_context_preedit(&self) {
        if let Some(ctx) = &self.context {
            ctx.preedit_cursor(0);
            ctx.preedit_string(self.serial, String::new(), String::new());
        }
    }

    fn update_kimpanel(&mut self, state: &ImeState, theme: &ResolvedImeTheme) {
        self.pending_kimpanel_state = Some((state.clone(), theme.clone()));
        self.clear_kimpanel = false;
    }

    fn clear_kimpanel(&mut self) {
        self.pending_kimpanel_state = None;
        self.clear_kimpanel = true;
    }

    /// Hand a key back to the client.  The protocol wants the arguments of the
    /// originating `wl_keyboard::key` event, so this uses the key serial and
    /// not the `commit_state` serial that tracks the text-input state.
    fn forward_key(&self, evdev_keycode: u32, state: u32) {
        tracing::trace!("KDE forwarding key: key={evdev_keycode}, state={state}");
        if let Some(ctx) = &self.context {
            ctx.key(
                self.last_key_serial,
                self.last_key_time,
                evdev_keycode,
                state,
            );
        }
    }

    fn forward_key_press(&mut self, evdev_keycode: u32, sym: u32) {
        self.forwarded_keys.insert(evdev_keycode);
        self.forward_key(evdev_keycode, wl_keyboard::KeyState::Pressed as u32);
        if !key_policy::is_modifier_keysym(sym) {
            self.surrounding_text.invalidate();
            self.session.key_left_to_application(sym, self.mods);
            if self.panel_visible
                && self.ime_state.as_ref().is_some_and(|s| s.prediction)
                && !self.session.peek_state().prediction
            {
                self.clear_kimpanel();
                self.hide_panel_popup();
            }
        }
    }

    fn forward_modifiers(
        &self,
        serial: u32,
        mods_depressed: u32,
        mods_latched: u32,
        mods_locked: u32,
        group: u32,
    ) {
        if let Some(ctx) = &self.context {
            ctx.modifiers(serial, mods_depressed, mods_latched, mods_locked, group);
        }
    }

    fn handle_key_event(
        &mut self,
        evdev_keycode: u32,
        key_state: wl_keyboard::KeyState,
        qh: &QueueHandle<Self>,
    ) {
        let started = Instant::now();
        tracing::trace!(
            "KDE handling key event: key={evdev_keycode}, state={key_state:?}, active={}",
            self.active
        );
        if key_state == wl_keyboard::KeyState::Released {
            self.handle_key_release(evdev_keycode, qh, started);
            return;
        }

        // A new press always supersedes whatever was repeating.
        self.key_repeat.cancel();
        if let Some(menu) = self.word_menu.take() {
            let handled = self.active
                && reload_bus::engine_enabled()
                && self.session.input_policy().composing
                && menu.press(key_sym(self.xkb_state.as_ref(), evdev_keycode));
            let latest = self.session.peek_state();
            let theme = self.theme_resolver.current_for_key_path();
            self.update_kimpanel(&latest, &theme);
            self.show_panel(latest, &theme, qh);
            if handled {
                return;
            }
        }

        if !self.active || !reload_bus::engine_enabled() {
            let sym = key_sym(self.xkb_state.as_ref(), evdev_keycode);
            self.forward_key_press(evdev_keycode, sym);
            return;
        }

        // Password and PIN fields: nothing reaches librime and nothing is drawn.
        if !self.session.input_policy().composing {
            self.swallowed_ai_keys.clear();
            let sym = key_sym(self.xkb_state.as_ref(), evdev_keycode);
            self.forward_key_press(evdev_keycode, sym);
            return;
        }

        let sym_raw = key_sym(self.xkb_state.as_ref(), evdev_keycode);
        if sym_raw == xkb::keysyms::KEY_NoSymbol {
            self.control_alt_tap.clear();
            tracing::warn!("KDE IME unmapped key: forwarding without XKB translation");
            self.forward_key_press(evdev_keycode, sym_raw);
            return;
        }

        let base_sym = key_sym(self.xkb_base_state.as_ref(), evdev_keycode);
        let shift_press = is_shift_key(base_sym);
        let effective_mods = if shift_press {
            shift_key_modifiers(self.mods)
        } else {
            self.mods
        };
        let dispatch_mods = if self
            .xkb_state
            .as_ref()
            .is_some_and(|s| s.mod_name_is_active("Mod5", xkb::STATE_MODS_EFFECTIVE))
        {
            effective_mods | (1 << 7)
        } else {
            effective_mods
        };
        let physical_key = crate::ai_actions::LinuxPhysicalKey::new(evdev_keycode, base_sym);
        if self.swallowed_ai_keys.on_press(physical_key, None) {
            return;
        }

        let theme = self.theme_resolver.current_for_key_path();
        self.deployment_text = self.deployment.key_pressed();
        if self.deployment_text.is_some() {
            self.show_panel(
                self.ime_state.clone().unwrap_or_else(ImeState::empty),
                &theme,
                qh,
            );
            if let Some(backend) = self
                .panel_surface
                .as_ref()
                .and_then(|surface| surface.backend().upgrade())
            {
                backend.flush().ok();
            }
        }
        self.prune_session_corrections();
        let before_state = self.session.state();
        let is_voice_shortcut =
            key_policy::is_configured_voice_shortcut(sym_raw, dispatch_mods, &before_state);
        match voice::global().on_key_press(
            self.field_id(),
            sym_raw,
            dispatch_mods,
            key_policy::is_modifier_keysym(sym_raw),
            is_voice_shortcut,
        ) {
            KeyIntercept::CancelAndSwallow => {
                self.swallowed_ai_keys.record_swallowed(physical_key);
                self.tick_voice(qh);
                return;
            }
            KeyIntercept::DismissedError => {
                self.clear_voice_ui();
                self.redraw_panel_with_theme(&theme, qh);
            }
            KeyIntercept::PassThrough => {}
        }
        self.refresh_deployment_hint(Some(&theme), qh);
        let tap_mods = ControlAltTap::xkb_modifiers(sym_raw, self.mods, self.xkb_state.as_ref());
        if self.control_alt_tap.press(sym_raw, tap_mods) {
            self.forward_key_press(evdev_keycode, sym_raw);
            return;
        }
        if key_policy::should_bypass_empty_composition(sym_raw, dispatch_mods, &before_state) {
            self.forward_key_press(evdev_keycode, sym_raw);
            return;
        }

        // Return belongs to librime: only the schema's editor knows whether it
        // confirms the highlighted candidate or commits the raw code.  Space
        // and the digits are ordinary keys for the same reason.
        if key_policy::is_enter_key(sym_raw)
            && !key_policy::is_configured_schema_shortcut(sym_raw, dispatch_mods, &before_state)
            && !key_policy::is_configured_ai_shortcut(sym_raw, dispatch_mods, &before_state)
            && key_policy::enter_action(&before_state) == key_policy::EnterAction::ForwardToRime
        {
            let Some(result) = self.session.process_enter() else {
                self.forward_key_press(evdev_keycode, sym_raw);
                return;
            };
            self.update_ascii_mode(result.state.is_english_mode(), &theme, qh);
            self.commit_state_to_context(&result.state, &theme);
            self.update_kimpanel(&result.state, &theme);
            self.show_panel(result.state, &theme, qh);
            runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
            if !result.accepted {
                self.forward_key_press(evdev_keycode, sym_raw);
            }
            return;
        }

        let keysym = key_policy::candidate_arrow_key(
            if shift_press { base_sym } else { sym_raw },
            dispatch_mods,
            &before_state,
            candidate_panel_layout(&theme),
        );
        let Some(result) = self.session.process_key_result(keysym, dispatch_mods) else {
            self.forward_key_press(evdev_keycode, sym_raw);
            return;
        };
        if let Some(action) = result.state.ai_action {
            self.swallowed_ai_keys.record_swallowed(physical_key);
            crate::ai_actions::launch_ai_action(action);
            return;
        }
        if result.state.voice_toggle {
            let has_toggle_comp = result
                .state
                .committed
                .as_deref()
                .is_some_and(|t| !t.is_empty())
                || !before_state.preedit.is_empty()
                || !before_state.candidates.is_empty();
            let toggle_state = result.state.clone();
            let mut voice_state = std::mem::take(&mut self.voice);
            let mut bar_sync = None;
            let handled = {
                struct ToggleHost<'a> {
                    app: &'a mut App,
                    toggle_state: ImeState,
                    theme: &'a ResolvedImeTheme,
                    bar_sync: &'a mut Option<(bool, bool)>,
                }
                impl KdeVoiceHost for ToggleHost<'_> {
                    fn has_context(&self) -> bool {
                        self.app.context.is_some()
                    }
                    fn active(&self) -> bool {
                        self.app.active
                    }
                    fn policy_composing(&self) -> bool {
                        self.app.session.input_policy().composing
                    }
                    fn engine_enabled(&self) -> bool {
                        reload_bus::engine_enabled()
                    }
                    fn has_open_composition(&self) -> bool {
                        self.app.has_open_composition()
                    }
                    fn uses_kimpanel_only(&self) -> bool {
                        self.app.uses_kimpanel_only_for_voice()
                    }
                    fn commit_composition_alone(&mut self) {
                        if let Some(committed) = self.app.session.commit_composition() {
                            self.app.commit_state_to_context(&committed, self.theme);
                        }
                        self.app.clear_kimpanel();
                        self.app.ime_state = None;
                    }
                    fn commit_toggle_composition(&mut self) {
                        self.app
                            .commit_state_to_context(&self.toggle_state, self.theme);
                        self.app.clear_kimpanel();
                        self.app.ime_state = None;
                    }
                    fn commit_voice_text(&mut self, text: &str) -> bool {
                        let Some(ctx) = &self.app.context else {
                            return false;
                        };
                        self.app.session.invalidate_prediction_context();
                        ctx.commit_string(self.app.serial, text.to_owned());
                        self.app.surrounding_text.apply_commit("", text);
                        true
                    }
                    fn sync_kimpanel_aux(&mut self, text: Option<String>) {
                        if self.app.uses_kimpanel_only_for_voice() {
                            if let Some(kimpanel) = &self.app.kimpanel {
                                kimpanel.show_deployment_hint(text.as_deref());
                            }
                        }
                    }
                    fn sync_voice_bar(&mut self, has_bar: bool, had_bar: bool) {
                        *self.bar_sync = Some((has_bar, had_bar));
                    }
                    fn record_swallowed(&mut self, key: crate::ai_actions::LinuxPhysicalKey) {
                        self.app.swallowed_ai_keys.record_swallowed(key);
                    }
                }
                let mut host = ToggleHost {
                    app: self,
                    toggle_state,
                    theme: &theme,
                    bar_sync: &mut bar_sync,
                };
                voice_state.handle_toggle(
                    voice_wiring::VoiceTrigger::Key(physical_key),
                    has_toggle_comp,
                    voice::global(),
                    &mut host,
                )
            };
            self.voice = voice_state;
            if self.uses_kimpanel_only_for_voice() {
                self.voice_buttons.clear();
                self.voice_pressed = None;
            }
            if let Some((has_bar, had_bar)) = bar_sync {
                self.sync_voice_bar_ui(has_bar, had_bar, qh);
            } else if self.panel_visible
                && self.ime_state.is_none()
                && self.voice.voice_bar.is_none()
            {
                self.redraw_panel(qh);
            }
            if handled {
                return;
            }
            self.forward_key_press(evdev_keycode, sym_raw);
            return;
        }
        let ime_state = result.state;

        self.update_ascii_mode(ime_state.is_english_mode(), &theme, qh);

        if result.accepted {
            self.commit_state_to_context(&ime_state, &theme);
            self.update_kimpanel(&ime_state, &theme);
            let forwards_shortcut = !ime_state.is_package_switcher()
                && self.session.should_forward_consumed_shortcut(sym_raw, effective_mods);
            self.show_panel(ime_state, &theme, qh);
            if forwards_shortcut {
                self.forward_key_press(evdev_keycode, sym_raw);
            } else {
                // The grab took this key away from KWin, so a held
                // Backspace/arrow/select key has to repeat from here.
                self.key_repeat.arm(
                    evdev_keycode,
                    key_repeats(self.xkb_keymap.as_ref(), evdev_keycode),
                );
            }
        } else {
            // librime rejected the key, but it can still have flushed a commit
            // on the way out (the ascii_composer confirms the composition when
            // it switches mode). Publish the actual composition as well; a
            // rejected key does not mean Rime stopped composing.
            self.commit_state_to_context(&ime_state, &theme);
            self.update_kimpanel(&ime_state, &theme);
            self.show_panel(ime_state, &theme, qh);
            self.forward_key_press(evdev_keycode, sym_raw);
        }
        runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
    }

    /// A primary click on the panel: the same session calls and client updates
    /// as a number-key selection or a page key.
    fn handle_panel_click(&mut self, click: PanelClick, qh: &QueueHandle<Self>) {
        if !self.active || !reload_bus::engine_enabled() || !self.session.input_policy().composing {
            return;
        }
        if let Some(menu) = self.word_menu.take() {
            if let PanelClick::Candidate(index) = click {
                menu.choose(index);
            }
            let latest = self.session.peek_state();
            let theme = self.theme_resolver.current_for_key_path();
            self.update_kimpanel(&latest, &theme);
            self.show_panel(latest, &theme, qh);
            return;
        }
        if self.prune_session_corrections() {
            let current = self.session.peek_state();
            let theme = self.theme_resolver.current_for_key_path();
            self.update_kimpanel(&current, &theme);
            self.show_panel(current, &theme, qh);
            return;
        }
        let state = match click {
            PanelClick::Candidate(index) => self.session.select_candidate_on_page(index),
            PanelClick::PreviousPage => self.session.change_page(true),
            PanelClick::NextPage => self.session.change_page(false),
        };
        let Some(state) = state else { return };
        let theme = self.theme_resolver.current_for_key_path();
        self.update_ascii_mode(state.is_english_mode(), &theme, qh);
        self.commit_state_to_context(&state, &theme);
        self.update_kimpanel(&state, &theme);
        self.show_panel(state, &theme, qh);
    }

    fn handle_key_release(&mut self, evdev_keycode: u32, qh: &QueueHandle<Self>, started: Instant) {
        self.key_repeat.cancel_for(evdev_keycode);
        let composing = reload_bus::engine_enabled() && self.session.input_policy().composing;
        let sym_raw = key_sym(self.xkb_base_state.as_ref(), evdev_keycode);
        if is_shift_key(sym_raw) && composing {
            if let Some(result) = self
                .session
                .process_key_result(sym_raw, shift_key_modifiers(self.mods | RIME_RELEASE_MASK))
            {
                let theme = self.theme_resolver.current_for_key_path();
                self.update_ascii_mode(result.state.is_english_mode(), &theme, qh);
                self.commit_state_to_context(&result.state, &theme);
                self.update_kimpanel(&result.state, &theme);
                self.show_panel(result.state, &theme, qh);
                runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
            }
        } else if self.active && composing {
            let sym = key_sym(self.xkb_state.as_ref(), evdev_keycode);
            let physical_key = crate::ai_actions::LinuxPhysicalKey::new(evdev_keycode, sym_raw);
            if self.swallowed_ai_keys.take_release(physical_key, None) {
                self.forwarded_keys.remove(&evdev_keycode);
                return;
            }
            let tap_mods = ControlAltTap::xkb_modifiers(sym, self.mods, self.xkb_state.as_ref());
            if let Some(result) = self.control_alt_tap.release(sym, tap_mods, &self.session) {
                let theme = self.theme_resolver.current_for_key_path();
                self.update_ascii_mode(result.state.is_english_mode(), &theme, qh);
                self.commit_state_to_context(&result.state, &theme);
                self.update_kimpanel(&result.state, &theme);
                self.show_panel(result.state, &theme, qh);
                runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
            } else if key_policy::should_forward_chord_release(sym, self.mods, &self.session.state()) {
                if let Some(result) = self
                    .session
                    .process_key_result(sym, self.mods | RIME_RELEASE_MASK)
                {
                    let theme = self.theme_resolver.current_for_key_path();
                    self.update_ascii_mode(result.state.is_english_mode(), &theme, qh);
                    self.commit_state_to_context(&result.state, &theme);
                    self.update_kimpanel(&result.state, &theme);
                    self.show_panel(result.state, &theme, qh);
                    runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
                    if result.accepted {
                        self.forwarded_keys.remove(&evdev_keycode);
                        return;
                    }
                }
                // Rime may reject the release after consuming the chord press.
                self.forwarded_keys.remove(&evdev_keycode);
                self.forward_key(evdev_keycode, wl_keyboard::KeyState::Released as u32);
                return;
            }
        }
        // Only keys whose press reached the client may deliver a release, or
        // the client sees a release with no matching press.
        if self.forwarded_keys.remove(&evdev_keycode) {
            self.forward_key(evdev_keycode, wl_keyboard::KeyState::Released as u32);
        }
    }
}

impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for App {
    fn event(
        state: &mut Self,
        registry: &wl_registry::WlRegistry,
        event: wl_registry::Event,
        _data: &GlobalListContents,
        _conn: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        if let wl_registry::Event::GlobalRemove { name } = &event {
            state.panel_scale.remove_global(*name);
            if state.panel_visible {
                state.panel_pointer.clear();
                state.redraw_panel(qh);
            }
            return;
        }
        if let wl_registry::Event::Global {
            name,
            interface,
            version,
        } = event
        {
            if state
                .panel_scale
                .bind_global(registry, name, &interface, version, qh)
            {
                if state.panel_visible {
                    state.panel_pointer.clear();
                    state.redraw_panel(qh);
                }
                return;
            }
            state
                .globals_seen
                .push(format!("{interface}@{version}#{name}"));
            match interface.as_str() {
                "wl_seat" => state.seat = Some(registry.bind(name, version.min(7), qh, ())),
                "wl_compositor" => {
                    state.compositor = Some(registry.bind(name, version.min(6), qh, ()));
                }
                "wl_shm" => state.shm = Some(registry.bind(name, version.min(2), qh, ())),
                "zwp_input_method_v1" => {
                    state.input_method = Some(registry.bind(name, 1, qh, ()));
                }
                "zwp_input_panel_v1" => {
                    state.input_panel = Some(registry.bind(name, 1, qh, ()));
                }
                _ => {}
            }
        }
    }
}

impl Dispatch<ZwpInputMethodV1, ()> for App {
    fn event(
        state: &mut Self,
        _proxy: &ZwpInputMethodV1,
        event: zwp_input_method_v1::Event,
        _: &(),
        _conn: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        match event {
            zwp_input_method_v1::Event::Activate { id } => {
                tracing::info!("KDE input-method-v1 context activated!");
                let reason = if state.active {
                    voice::FieldEnd::FocusOut
                } else {
                    voice::FieldEnd::Other
                };
                state.reset_context_state(reason);
                // Every activation starts from the protocol defaults: hint
                // none, purpose normal.
                state
                    .session
                    .set_input_policy(InputContextPolicy::default());
                crate::engine::sync_voice_available(
                    &state.session,
                    voice::global().is_available(),
                );
                let keyboard = id.grab_keyboard(qh, ());
                if keyboard.version() < WL_KEYBOARD_REPEAT_INFO_SINCE {
                    state
                        .key_repeat
                        .set_info(FALLBACK_REPEAT_RATE, FALLBACK_REPEAT_DELAY);
                }
                state.keyboard = Some(keyboard);
                state.context = Some(id);
                state.active = true;
                state.menu_voice_gate.on_focus_in(Instant::now());
                let _ = voice::global().on_focus_in(state.field_id());
            }
            zwp_input_method_v1::Event::Deactivate { context } => {
                tracing::info!("KDE input-method-v1 context deactivated!");
                // KWin has already deleted this context and its keyboard.
                // Do not debounce protocol cleanup: queued keys, reloads and
                // repeat timers must never send requests through these proxies.
                if state.context.as_ref().is_some_and(|live| *live == context) {
                    state.reset_context_state(voice::FieldEnd::FocusOut);
                    runtime_log::drain_key_stats();
                } else {
                    tracing::debug!("KDE: deactivate for an already replaced context");
                }
            }
            _ => {}
        }
    }

    wayland_client::event_created_child!(App, ZwpInputMethodV1, [
        0 => (ZwpInputMethodContextV1, ()),
    ]);
}

impl Dispatch<ZwpInputMethodContextV1, ()> for App {
    fn event(
        state: &mut Self,
        proxy: &ZwpInputMethodContextV1,
        event: zwp_input_method_context_v1::Event,
        _: &(),
        _conn: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        // Old context events must not reset the replacement's composition.
        if !state.context.as_ref().is_some_and(|live| live == proxy) {
            return;
        }
        match event {
            zwp_input_method_context_v1::Event::SurroundingText {
                text,
                cursor,
                anchor,
            } => {
                state.surrounding_text.set(text, cursor, anchor);
                let session_pruned = state.prune_session_corrections();
                if let Some(mut shown) = state.ime_state.clone() {
                    if strip_stale_corrections(&mut shown, &state.surrounding_text)
                        || session_pruned
                    {
                        let theme = state.theme_resolver.current_for_key_path();
                        state.update_kimpanel(&shown, &theme);
                        state.show_panel(shown, &theme, qh);
                    }
                }
            }
            zwp_input_method_context_v1::Event::CommitState { serial } => {
                state.serial = serial;
            }
            zwp_input_method_context_v1::Event::ContentType { hint, purpose } => {
                tracing::debug!("KDE content type: hint={hint:#x} purpose={purpose}");
                state.apply_content_type(hint, purpose);
            }
            zwp_input_method_context_v1::Event::Reset => {
                // Finding 5: KDE Reset ends the current field and must cancel
                // any active dictation immediately.
                let _ = state.end_voice_field(voice::FieldEnd::Other);
                state.deployment.reset();
                state.deployment_text = None;
                state.surrounding_text.invalidate();
                if let Some(kimpanel) = &state.kimpanel {
                    kimpanel.show_deployment_hint(None);
                }
                state.key_repeat.cancel();
                state.swallowed_ai_keys.clear();
                state.session.reset();
                state.clear_context_preedit();
                state.clear_kimpanel();
                state.hide_panel_popup();
            }
            _ => {}
        }
    }
}

impl Dispatch<WlKeyboard, ()> for App {
    fn event(
        state: &mut Self,
        proxy: &WlKeyboard,
        event: wl_keyboard::Event,
        _: &(),
        _conn: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        if !state.active || state.keyboard.as_ref() != Some(proxy) {
            return;
        }
        match event {
            wl_keyboard::Event::Keymap { format, fd, size } => {
                if format != WEnum::Value(wl_keyboard::KeymapFormat::XkbV1) {
                    tracing::warn!("KDE keyboard grab: unexpected keymap format {format:?}");
                    return;
                }
                let Ok(mmap) = memmap2::MmapOptions::new()
                    .len(size as usize)
                    .map_raw_read_only(&fd)
                else {
                    return;
                };
                let keymap_bytes =
                    unsafe { std::slice::from_raw_parts(mmap.as_ptr(), size as usize) };
                let keymap_text = keymap_bytes.strip_suffix(&[0]).unwrap_or(keymap_bytes);
                let keymap_string = String::from_utf8_lossy(keymap_text).into_owned();
                if let Some(km) = xkb::Keymap::new_from_string(
                    &state.xkb_context,
                    keymap_string,
                    xkb::KEYMAP_FORMAT_TEXT_V1,
                    xkb::KEYMAP_COMPILE_NO_FLAGS,
                ) {
                    state.xkb_state = Some(xkb::State::new(&km));
                    state.xkb_base_state = Some(xkb::State::new(&km));
                    state.xkb_keymap = Some(km);
                }
            }
            wl_keyboard::Event::Key {
                serial,
                time,
                key,
                state: ks,
            } => {
                tracing::trace!("KDE keyboard Event::Key: key={key}, state={ks:?}");
                state.last_key_time = time;
                state.last_key_serial = serial;
                if let WEnum::Value(key_state) = ks {
                    state.handle_key_event(key, key_state, qh);
                    crate::request_claim();
                }
            }
            wl_keyboard::Event::RepeatInfo { rate, delay } => {
                tracing::debug!("KDE keyboard grab: repeat rate={rate} delay={delay}");
                state.key_repeat.set_info(rate, delay);
            }
            wl_keyboard::Event::Modifiers {
                serial,
                mods_depressed,
                mods_latched,
                mods_locked,
                group,
            } => {
                tracing::debug!("KDE keyboard Event::Modifiers");
                if let Some(xkb_state) = &mut state.xkb_state {
                    xkb_state.update_mask(mods_depressed, mods_latched, mods_locked, 0, 0, group);
                    let mut m = 0u32;
                    if xkb_state.mod_name_is_active(xkb::MOD_NAME_SHIFT, xkb::STATE_MODS_EFFECTIVE)
                    {
                        m |= RIME_MOD_SHIFT;
                    }
                    if xkb_state.mod_name_is_active(xkb::MOD_NAME_CTRL, xkb::STATE_MODS_EFFECTIVE) {
                        m |= RIME_MOD_CONTROL;
                    }
                    if xkb_state.mod_name_is_active(xkb::MOD_NAME_ALT, xkb::STATE_MODS_EFFECTIVE) {
                        m |= RIME_MOD_ALT;
                    }
                    if xkb_state.mod_name_is_active(xkb::MOD_NAME_CAPS, xkb::STATE_MODS_EFFECTIVE) {
                        m |= RIME_MOD_LOCK;
                    }
                    if xkb_state.mod_name_is_active(xkb::MOD_NAME_LOGO, xkb::STATE_MODS_EFFECTIVE) {
                        m |= RIME_MOD_SUPER;
                    }
                    state.mods = m;
                }
                state.forward_modifiers(serial, mods_depressed, mods_latched, mods_locked, group);
            }
            _ => {}
        }
    }
}

impl Dispatch<WlSeat, ()> for App {
    fn event(
        state: &mut Self,
        seat: &WlSeat,
        event: wl_seat::Event,
        _: &(),
        _conn: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        if let wl_seat::Event::Capabilities {
            capabilities: WEnum::Value(caps),
        } = event
        {
            let has_pointer = caps.contains(wl_seat::Capability::Pointer);
            if has_pointer && state.pointer.is_none() {
                state.pointer = Some(seat.get_pointer(qh, ()));
            } else if !has_pointer {
                if let Some(pointer) = state.pointer.take() {
                    if pointer.version() >= 3 {
                        pointer.release();
                    }
                }
                state.pointer_pos = None;
                state.panel_pointer.clear();
            }
        }
    }
}

/// Pointer input on the candidate panel.  The overlay panel never takes
/// keyboard focus (KWin keeps it on the text-input client), so clicking it
/// leaves the client focused.
impl Dispatch<WlPointer, ()> for App {
    fn event(
        state: &mut Self,
        _pointer: &WlPointer,
        event: wl_pointer::Event,
        _: &(),
        _conn: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        match event {
            wl_pointer::Event::Enter {
                surface,
                surface_x,
                surface_y,
                ..
            } => {
                if state.panel_surface.as_ref() == Some(&surface) {
                    state.pointer_pos = Some((surface_x, surface_y));
                    let click = state.panel_hit_areas.click_at(surface_x, surface_y);
                    if state.panel_pointer.set_hover(click) {
                        state.redraw_panel(qh);
                    }
                } else {
                    state.pointer_pos = None;
                    if state.panel_pointer.leave() {
                        state.redraw_panel(qh);
                    }
                }
            }
            wl_pointer::Event::Leave { .. } => {
                state.pointer_pos = None;
                if state.panel_pointer.leave() {
                    state.redraw_panel(qh);
                }
            }
            wl_pointer::Event::Motion {
                surface_x,
                surface_y,
                ..
            } => {
                if state.pointer_pos.is_some() {
                    state.pointer_pos = Some((surface_x, surface_y));
                    let click = state.panel_hit_areas.click_at(surface_x, surface_y);
                    if state.panel_pointer.set_hover(click) {
                        state.redraw_panel(qh);
                    }
                }
            }
            wl_pointer::Event::Button {
                button: 0x111, // BTN_RIGHT
                state: WEnum::Value(wl_pointer::ButtonState::Released),
                ..
            } => {
                state.panel_pointer.clear();
                if state.word_menu.take().is_none() {
                    if let Some(PanelClick::Candidate(index)) = state
                        .pointer_pos
                        .and_then(|(x, y)| state.panel_hit_areas.click_at(x, y))
                    {
                        state.word_menu = state
                            .ime_state
                            .as_ref()
                            .and_then(|ime| ime.candidates.get(index))
                            .and_then(|word| {
                                crate::engine::WordMenu::capture(&state.session, index, &word.text)
                            });
                    }
                }
                state.redraw_panel(qh);
            }
            wl_pointer::Event::Button {
                button,
                state: button_state,
                ..
            } if button == BTN_LEFT => {
                let Some((x, y)) = state.pointer_pos else {
                    return;
                };
                if !state.voice_buttons.is_empty() {
                    let hit = state.voice_button_at(x, y);
                    match button_state {
                        WEnum::Value(wl_pointer::ButtonState::Pressed) => {
                            state.voice_pressed = hit;
                        }
                        WEnum::Value(wl_pointer::ButtonState::Released) => {
                            if let (Some(p), Some(r)) = (state.voice_pressed.take(), hit) {
                                if p == r {
                                    let dictation = state
                                        .voice
                                        .voice_bar
                                        .as_ref()
                                        .map_or(0, |b| b.dictation);
                                    voice::launch_button_action(r);
                                    voice::global().dismiss_error(state.field_id(), dictation);
                                    state.clear_voice_ui();
                                    state.redraw_panel(qh);
                                }
                            }
                        }
                        _ => {}
                    }
                    return;
                }
                let click = state.panel_hit_areas.click_at(x, y);
                match button_state {
                    WEnum::Value(wl_pointer::ButtonState::Pressed) => {
                        if state.panel_pointer.press(click) {
                            state.redraw_panel(qh);
                        }
                    }
                    WEnum::Value(wl_pointer::ButtonState::Released) => {
                        let (confirmed, changed) = state.panel_pointer.release(click);
                        if let Some(click) = confirmed {
                            state.handle_panel_click(click, qh);
                        } else if changed {
                            state.redraw_panel(qh);
                        }
                    }
                    _ => {}
                }
            }
            _ => {}
        }
    }
}
delegate_noop!(App: ignore WlCompositor);
delegate_noop!(App: ignore WlShm);
delegate_noop!(App: ignore WlShmPool);
delegate_noop!(App: ignore WpFractionalScaleManagerV1);
delegate_noop!(App: ignore WpViewporter);
delegate_noop!(App: ignore WpViewport);
delegate_noop!(App: ignore ZxdgOutputManagerV1);

impl Dispatch<WlBuffer, ()> for App {
    fn event(
        state: &mut Self,
        buffer: &WlBuffer,
        event: wl_buffer::Event,
        _: &(),
        _: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        if let wl_buffer::Event::Release = event {
            state.panel_buffers.release(buffer);
            if state.panel_redraw_pending {
                state.redraw_panel(qh);
            }
        }
    }
}

impl Dispatch<ZxdgOutputV1, u32> for App {
    fn event(
        state: &mut Self,
        _: &ZxdgOutputV1,
        event: zxdg_output_v1::Event,
        name: &u32,
        _: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        if let zxdg_output_v1::Event::LogicalSize { width, .. } = event {
            state.panel_scale.output_logical_width(*name, width);
            if state.panel_visible {
                state.panel_pointer.clear();
                state.redraw_panel(qh);
            }
        }
    }
}

impl Dispatch<WlSurface, ()> for App {
    fn event(
        state: &mut Self,
        surface: &WlSurface,
        event: wl_surface::Event,
        _: &(),
        _: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        if state.panel_surface.as_ref() != Some(surface) {
            return;
        }
        state.panel_scale.surface_event(&event);
        if state.panel_visible {
            state.panel_pointer.clear();
            state.redraw_panel(qh);
        }
    }
}

impl Dispatch<WlOutput, u32> for App {
    fn event(
        state: &mut Self,
        output: &WlOutput,
        event: wl_output::Event,
        _: &u32,
        _: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        state.panel_scale.output_event(output, &event);
        if state.panel_visible
            && matches!(
                event,
                wl_output::Event::Scale { .. } | wl_output::Event::Done
            )
        {
            state.panel_pointer.clear();
            state.redraw_panel(qh);
        }
    }
}

impl Dispatch<WpFractionalScaleV1, ()> for App {
    fn event(
        state: &mut Self,
        _: &WpFractionalScaleV1,
        event: wp_fractional_scale_v1::Event,
        _: &(),
        _: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        state.panel_scale.fractional_event(&event);
        if state.panel_visible {
            state.panel_pointer.clear();
            state.redraw_panel(qh);
        }
    }
}
delegate_noop!(App: ignore ZwpInputPanelV1);
delegate_noop!(App: ignore ZwpInputPanelSurfaceV1);
delegate_noop!(App: ignore WlRegion);

pub fn run(engine: CoreEngine, frontend: crate::frontend::Frontend) -> Result<(), String> {
    let session = crate::engine::create_session(&engine)
        .map_err(|e| format!("failed to create KDE Wayland Rime session: {e}"))?;
    let conn = Connection::connect_to_env().map_err(|e| format!("KDE Wayland connection: {e}"))?;
    let (globals, mut queue) =
        registry_queue_init::<App>(&conn).map_err(|e| format!("KDE Wayland registry: {e}"))?;
    let qh = queue.handle();

    let compositor: WlCompositor = globals
        .bind(&qh, 1..=6, ())
        .map_err(|e| format!("wl_compositor not advertised: {e}"))?;
    let shm: WlShm = globals
        .bind(&qh, 1..=2, ())
        .map_err(|e| format!("wl_shm not advertised: {e}"))?;
    let seat: WlSeat = globals
        .bind(&qh, 1..=7, ())
        .map_err(|e| format!("wl_seat not advertised: {e}"))?;
    let input_method: ZwpInputMethodV1 = globals
        .bind(&qh, 1..=1, ())
        .map_err(|e| format!("zwp_input_method_v1 not advertised: {e}"))?;
    let input_panel: ZwpInputPanelV1 = globals
        .bind(&qh, 1..=1, ())
        .map_err(|e| format!("zwp_input_panel_v1 not advertised: {e}"))?;

    let kimpanel_runtime =
        tokio::runtime::Runtime::new().map_err(|e| format!("Kimpanel runtime: {e}"))?;

    let _voice_guard = BackendVoiceGuard::new(|| {
        voice::global().end_backend(BackendKind::WaylandKde);
    });
    let mut app = App::new(session, None);
    app.panel_scale.bind_initial(&globals, &qh);
    app.compositor = Some(compositor);
    app.shm = Some(shm);
    app.seat = Some(seat);
    app.input_method = Some(input_method);
    app.input_panel = Some(input_panel);
    queue
        .roundtrip(&mut app)
        .map_err(|e| format!("initial KDE roundtrip: {e}"))?;
    for g in globals.contents().clone_list() {
        tracing::info!("KDE Wayland global: {} v{}", g.interface, g.version);
    }

    tracing::info!("KDE Wayland IME running (input-method-v1)");
    // Report readiness immediately after Wayland globals are bound so slow cold-boot
    // fontconfig scans or early-login D-Bus delays cannot trip startup timeout and
    // make KWin hit its 5-crash permanent shutdown limit.
    frontend.connected();

    app.renderer = load_font().and_then(PanelRenderer::new);
    app.kimpanel =
        block_on_optional_with_timeout(&kimpanel_runtime, KIMPANEL_INIT_TIMEOUT, KimpanelHandle::new());
    run_event_loop(&conn, &mut queue, &mut app, &kimpanel_runtime)
}

const KIMPANEL_INIT_TIMEOUT: Duration = Duration::from_secs(2);

fn block_on_optional_with_timeout<T, F>(
    runtime: &tokio::runtime::Runtime,
    timeout: Duration,
    future: F,
) -> Option<T>
where
    F: std::future::Future<Output = Option<T>>,
{
    runtime
        .block_on(async move { tokio::time::timeout(timeout, future).await })
        .ok()
        .flatten()
}

fn run_event_loop(
    conn: &Connection,
    queue: &mut EventQueue<App>,
    app: &mut App,
    kimpanel_runtime: &tokio::runtime::Runtime,
) -> Result<(), String> {
    let qh = queue.handle();
    let reload_signal = reload_bus::subscribe();
    let prediction_signal = reload_bus::subscribe_prediction();
    let (mut voice_watcher, initial_voice_click) = reload_bus::VoiceSignalWatcher::new();
    if initial_voice_click {
        app.menu_voice_gate.on_click_notified(Instant::now());
    }
    let mut activity = Some(crate::hot_update::activity());
    loop {
        activity.get_or_insert_with(crate::hot_update::activity);
        queue
            .dispatch_pending(app)
            .map_err(|e| format!("KDE Wayland dispatch: {e}"))?;
        app.maybe_claim_menu_voice_toggle(&qh, Instant::now());
        app.refresh_deployment_hint(None, &qh);
        if take_expired_deadline(&mut app.mode_hint_until) {
            let mut state = app.ime_state.take()
                .filter(|state| state.switch_hint.is_some())
                .unwrap_or_else(ImeState::empty);
            state.switch_hint = None;
            let theme = app.theme_resolver.current_for_key_path();
            app.show_panel(state, &theme, &qh);
        }

        if take_expired_deadline(&mut app.idle_trim_until) {
            if !app.panel_visible {
                let _ = app.panel_buffers.release_idle();
                if let Some(renderer) = app.renderer.as_mut() {
                    renderer.trim_idle_caches();
                }
            }
        }

        if app.key_repeat.due() {
            app.fire_key_repeat(&qh);
        }

        if (app.card_entrance.is_active() || app.is_prediction_loading())
            && app.panel_buffers.available_slot().is_some()
        {
            let theme = app.theme_resolver.current_for_key_path();
            app.redraw_panel_with_theme(&theme, &qh);
        }
        app.tick_voice(&qh);

        if let Some(kimpanel) = &app.kimpanel {
            if let Some(ascii_mode) = app.pending_kimpanel_mode.take() {
                kimpanel_runtime.block_on(kimpanel.update_mode(ascii_mode));
            }
            if app.clear_kimpanel {
                kimpanel_runtime.block_on(kimpanel.clear());
                app.clear_kimpanel = false;
            } else if let Some((state, theme)) = app.pending_kimpanel_state.take() {
                kimpanel_runtime.block_on(kimpanel.update_state(
                    &state,
                    (app.panel_visible || app.panel_redraw_pending) && app.panel_surface.is_some(),
                    &theme,
                ));
            }
        }
        // Prepare the read before polling, as required by wayland-client. A
        // pending event must be dispatched even if the socket is no longer
        // readable; blocking_dispatch after poll can otherwise miss it.
        let Some(read_guard) = queue.prepare_read() else {
            continue;
        };
        let write_blocked = match queue.flush() {
            Ok(()) => {
                drop(activity.take());
                false
            }
            Err(wayland_client::backend::WaylandError::Io(e))
                if e.kind() == std::io::ErrorKind::WouldBlock =>
            {
                true
            }
            Err(e) => return Err(format!("KDE Wayland flush: {e}")),
        };
        let timeout_ms = app.poll_timeout_ms();
        let mut pfds = vec![libc::pollfd {
            fd: conn.as_fd().as_raw_fd(),
            events: libc::POLLIN | if write_blocked { libc::POLLOUT } else { 0 },
            revents: 0,
        }];
        if let Some(signal) = &reload_signal {
            pfds.push(libc::pollfd {
                fd: signal.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            });
        }
        if let Some(signal) = &prediction_signal {
            pfds.push(libc::pollfd {
                fd: signal.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            });
        }
        let voice_pfd_idx = voice_watcher.push_pollfd(&mut pfds);
        let ready =
            unsafe { libc::poll(pfds.as_mut_ptr(), pfds.len() as libc::nfds_t, timeout_ms) };
        if ready < 0 {
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return Err(format!("KDE Wayland poll: {err}"));
        }
        if pfds[0].revents & libc::POLLIN != 0 {
            match read_guard.read() {
                Ok(_) => {}
                Err(wayland_client::backend::WaylandError::Io(e))
                    if e.kind() == std::io::ErrorKind::WouldBlock => {}
                Err(e) => return Err(format!("KDE Wayland connection closed: {e}")),
            }
        } else {
            drop(read_guard);
        }
        if pfds[0].revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0 {
            return Err(format!(
                "KDE Wayland socket disconnected: {:#x}",
                pfds[0].revents
            ));
        }
        // Record voice click before dispatching any simultaneous Activate so a
        // newly activated field still goes through the 50 ms settle check.
        if let Some(idx) = voice_pfd_idx {
            if voice_watcher.handle_revents(pfds[idx].revents) {
                activity.get_or_insert_with(crate::hot_update::activity);
                app.menu_voice_gate.on_click_notified(Instant::now());
            }
        }
        // Handle deactivate before a simultaneous reload can clear preedit
        // through a context KWin has just deleted.
        activity.get_or_insert_with(crate::hot_update::activity);
        queue
            .dispatch_pending(app)
            .map_err(|e| format!("KDE Wayland dispatch: {e}"))?;
        if let Some(signal) = &reload_signal {
            if signal.take() {
                app.handle_reload();
            }
        }
        if let Some(signal) = &prediction_signal {
            if signal.take() {
                app.handle_prediction(&qh);
            }
        }
    }
}

#[cfg(test)]
#[path = "wayland_backend_kde_protocol_tests.rs"]
mod protocol_tests;

#[cfg(test)]
mod tests {
    use super::{
        block_on_optional_with_timeout, content_type_policy, FALLBACK_REPEAT_DELAY,
        FALLBACK_REPEAT_RATE,
    };
    use crate::wayland_common::repeat_timings;
    use std::time::Duration;

    #[test]
    fn kimpanel_startup_timeout_runs_inside_tokio_runtime() {
        // Calling tokio::time::timeout as an eager argument to Runtime::block_on
        // evaluates on the caller thread before entering the runtime and panics
        // with "there is no reactor running".
        let runtime = tokio::runtime::Runtime::new().expect("tokio runtime");
        assert_eq!(
            block_on_optional_with_timeout(&runtime, Duration::from_millis(100), async {
                Some(42)
            }),
            Some(42)
        );
    }

    #[test]
    fn kimpanel_startup_timeout_returns_none_when_deadline_elapses() {
        let runtime = tokio::runtime::Runtime::new().expect("tokio runtime");
        assert_eq!(
            block_on_optional_with_timeout(
                &runtime,
                Duration::from_millis(20),
                std::future::pending::<Option<i32>>(),
            ),
            None
        );
    }

    #[test]
    fn the_v1_fallback_actually_enables_repeating() {
        // KWin's grabbed keyboard is version 1, so nothing ever sends
        // repeat_info; the fallback is the only thing that makes a held
        // BackSpace repeat while composing.
        assert_eq!(
            repeat_timings(FALLBACK_REPEAT_RATE, FALLBACK_REPEAT_DELAY),
            Some((Duration::from_millis(600), Duration::from_millis(40)))
        );
    }

    #[test]
    fn password_content_types_stop_composing() {
        assert!(!content_type_policy(0, 8).composing);
        assert!(!content_type_policy(0, 8).learning);
        // hidden_text / sensitive_data, and the protocol's `password` shorthand
        assert!(!content_type_policy(0x40, 0).composing);
        assert!(!content_type_policy(0x80, 0).composing);
        assert!(!content_type_policy(0xc0, 0).composing);
    }

    #[test]
    fn ordinary_content_types_keep_composing() {
        assert!(content_type_policy(0, 0).composing);
        // text-input-v1 default hints (completion/correction/capitalization)
        assert!(content_type_policy(0x7, 0).composing);
        // purpose 9 is `date` in v1, not the v3/IBus `pin`
        assert!(content_type_policy(0, 9).composing);
        // purpose 12 is `terminal` in v1
        assert!(content_type_policy(0, 12).composing);
    }
}
