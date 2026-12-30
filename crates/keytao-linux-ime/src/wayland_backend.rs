//! Wayland backend: zwp_input_method_v2 + zwp_input_popup_surface_v2.
//!
//! Protocol stack:
//!   zwp_input_method_manager_v2      — get the input method handle
//!   zwp_input_method_v2              — activate/deactivate + commit/preedit
//!   zwp_input_method_keyboard_grab_v2 — exclusive keyboard grab
//!   zwp_input_popup_surface_v2       — auto-positioned candidate panel at cursor
//!   wl_shm                           — shared-memory pixel buffers

use std::{
    collections::HashSet,
    fs::File,
    io::{Seek, SeekFrom, Write},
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
    Connection, Dispatch, Proxy, QueueHandle, WEnum,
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
use wayland_protocols_misc::zwp_input_method_v2::client::{
    zwp_input_method_keyboard_grab_v2::{self, ZwpInputMethodKeyboardGrabV2},
    zwp_input_method_manager_v2::ZwpInputMethodManagerV2,
    zwp_input_method_v2::{self, ZwpInputMethodV2},
    zwp_input_popup_surface_v2::{self, ZwpInputPopupSurfaceV2},
};
use wayland_protocols_misc::zwp_virtual_keyboard_v1::client::{
    zwp_virtual_keyboard_manager_v1::ZwpVirtualKeyboardManagerV1,
    zwp_virtual_keyboard_v1::ZwpVirtualKeyboardV1,
};
use xkbcommon::xkb;

use crate::{
    engine::{
        candidate_panel_layout, client_preedit, panel_has_composition, shift_key_modifiers,
        unhandled_key_text, ControlAltTap, CoreEngine, ImeSession,
    },
    ibus_shared::is_shift_key,
    panel::{load_font, CardEntrance, PanelPointerState, PanelRenderer, WaylandPanel},
    panel_hit::{PanelClick, PanelHitAreas, PanelRect},
    reload_bus,
    surrounding::SurroundingText,
    voice::{self, BackendKind, FieldId, KeyIntercept},
    voice_wiring::{self, BackendVoiceGuard, WlrootsVoiceHost, WlrootsVoiceState},
    wayland_common::{
        deadline_active, key_repeats, key_sym, mode_hint_deadline, panel_poll_timeout_ms,
        poll_timeout_ms, preedit_cursor_bytes, strip_stale_corrections, take_expired_deadline,
        tempfile, KeyRepeat, WaylandPanelBuffers, WaylandPanelScale,
    },
};

const WL_KEYMAP_FORMAT_XKB_V1: u32 = 1;
const WL_KEY_RELEASED: u32 = 0;
const WL_KEY_PRESSED: u32 = 1;
/// `BTN_LEFT` from linux/input-event-codes.h.
const BTN_LEFT: u32 = 0x110;

/// `zwp_text_input_v3::content_purpose::password`.
const TEXT_INPUT_PURPOSE_PASSWORD: u32 = 8;
/// `zwp_text_input_v3::content_purpose::pin`.
const TEXT_INPUT_PURPOSE_PIN: u32 = 9;
/// `zwp_text_input_v3::content_hint`: `hidden_text | sensitive_data`.
const TEXT_INPUT_HINT_SECRET: u32 = 0x40 | 0x80;

/// The session policy a `zwp_input_method_v2` content type maps to.
///
/// Only the conclusion is shared with the IBus path in `engine.rs`: the
/// `zwp_text_input_v3` hint bits and purpose values are a different numbering
/// than the IBus ones, so the constants must not be reused.
fn content_type_policy(hint: u32, purpose: u32) -> InputContextPolicy {
    let secret = matches!(
        purpose,
        TEXT_INPUT_PURPOSE_PASSWORD | TEXT_INPUT_PURPOSE_PIN
    ) || hint & TEXT_INPUT_HINT_SECRET != 0;
    if secret {
        InputContextPolicy::sensitive()
    } else {
        InputContextPolicy::default()
    }
}

fn unhandled_keysym_text(sym: u32, mods: u32) -> Option<char> {
    // xkbcommon 0.7 includes the C terminator in keysym_to_utf8's String.
    // Strip it at this boundary before validating a single printable character.
    let text = xkb::keysym_to_utf8(xkb::Keysym::from(sym));
    unhandled_key_text(text.trim_end_matches('\0'), mods)
}

struct App {
    session: ImeSession,
    control_alt_tap: ControlAltTap,
    swallowed_ai_keys: crate::ai_actions::SwallowedAiKeys,
    deployment: crate::engine::DeploymentHint,
    deployment_text: Option<&'static str>,
    renderer: Option<PanelRenderer>,
    panel_scale: WaylandPanelScale,
    theme_resolver: ThemeResolver,

    compositor: Option<WlCompositor>,
    shm: Option<WlShm>,
    seat: Option<WlSeat>,
    ime_manager: Option<ZwpInputMethodManagerV2>,
    virtual_keyboard_manager: Option<ZwpVirtualKeyboardManagerV1>,
    wayland_unavailable: bool,

    input_method: Option<ZwpInputMethodV2>,
    keyboard_grab: Option<ZwpInputMethodKeyboardGrabV2>,
    virtual_keyboard: Option<ZwpVirtualKeyboardV1>,
    virtual_keymap: Option<File>,
    forwarded_keys: HashSet<u32>,
    last_key_time: u32,
    surrounding_text: SurroundingText,
    key_repeat: KeyRepeat,

    xkb_context: xkb::Context,
    xkb_keymap: Option<xkb::Keymap>,
    xkb_state: Option<xkb::State>,
    /// Pristine state built from the same keymap but never updated with
    /// modifier events. Modifier-key detection must not consult the live
    /// state: with Shift held, `key_get_one_sym` resolves the Shift key itself
    /// at level 2 — e.g. left Shift comes back as `Caps_Lock` (0xffe5) — so a
    /// Shift release would never match `is_shift_key` and the zh/en toggle
    /// would silently die.
    xkb_base_state: Option<xkb::State>,
    mods: u32,

    // Popup panel — compositor auto-positions it at the cursor
    panel_surface: Option<WlSurface>,
    panel_popup: Option<ZwpInputPopupSurfaceV2>,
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
    ascii_mode: bool,
    mode_hint_until: Option<Instant>,
    voice: WlrootsVoiceState,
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
    fn new(session: ImeSession) -> Self {
        Self {
            session,
            control_alt_tap: ControlAltTap::default(),
            swallowed_ai_keys: crate::ai_actions::SwallowedAiKeys::default(),
            deployment: crate::engine::DeploymentHint::default(),
            deployment_text: None,
            renderer: None,
            panel_scale: WaylandPanelScale::default(),
            theme_resolver: ThemeResolver::from_default_locations(),
            compositor: None,
            shm: None,
            seat: None,
            ime_manager: None,
            virtual_keyboard_manager: None,
            input_method: None,
            keyboard_grab: None,
            virtual_keyboard: None,
            virtual_keymap: None,
            forwarded_keys: HashSet::new(),
            last_key_time: 0,
            surrounding_text: SurroundingText::default(),
            key_repeat: KeyRepeat::default(),
            xkb_context: xkb::Context::new(xkb::CONTEXT_NO_FLAGS),
            xkb_keymap: None,
            xkb_state: None,
            xkb_base_state: None,
            mods: 0,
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
            ascii_mode: false,
            mode_hint_until: None,
            wayland_unavailable: false,
            voice: WlrootsVoiceState::new(),
            menu_voice_gate: voice_wiring::MenuVoiceGate::default(),
            voice_buttons: Vec::new(),
            voice_pressed: None,
        }
    }

    fn field_id(&self) -> FieldId {
        self.voice.field_id()
    }

    fn clear_voice_ui(&mut self) {
        self.voice.clear_voice_ui();
        self.voice_buttons.clear();
        self.voice_pressed = None;
    }

    /// Single "this field has ended" entry point for wlroots Wayland.
    fn end_voice_field(&mut self, qh: Option<&QueueHandle<Self>>) {
        let ended = self.voice.end_field(voice::global(), voice::FieldEnd::Other);
        self.voice_buttons.clear();
        self.voice_pressed = None;
        if ended {
            if let Some(qh) = qh {
                self.redraw_panel(qh);
            }
        }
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

    fn has_open_composition(&self) -> bool {
        let state = self.session.peek_state();
        let theme = self.theme_resolver.current_for_key_path();
        panel_has_composition(&state, &theme.ui)
            || !state.preedit.is_empty()
            || !state.candidates.is_empty()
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
        F: FnOnce(&mut WlrootsVoiceState, &mut dyn WlrootsVoiceHost),
    {
        let mut voice_state = std::mem::take(&mut self.voice);
        let mut bar_sync = None;
        {
            struct Host<'a> {
                app: &'a mut App,
                bar_sync: &'a mut Option<(bool, bool)>,
            }
            impl WlrootsVoiceHost for Host<'_> {
                fn has_input_method(&self) -> bool {
                    self.app.input_method.is_some()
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
                fn commit_composition_alone(&mut self, serial: u32) -> bool {
                    let theme = self.app.theme_resolver.current_for_key_path();
                    let sent = if let Some(committed) = self.app.session.commit_composition() {
                        self.app
                            .apply_state_to_input_method_with_serial(&committed, &theme, serial)
                    } else {
                        false
                    };
                    self.app.ime_state = None;
                    sent
                }
                fn commit_toggle_composition(&mut self, serial: u32) -> bool {
                    self.commit_composition_alone(serial)
                }
                fn commit_voice_text(&mut self, text: &str, serial: u32) -> bool {
                    let Some(im) = &self.app.input_method else {
                        return false;
                    };
                    // Never log recognized voice text; break habit chain on voice commit.
                    self.app.session.invalidate_prediction_context();
                    im.commit_string(text.to_owned());
                    im.commit(serial);
                    self.app.surrounding_text.apply_commit("", text);
                    true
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
        if !voice::global().is_active_for(field) && self.voice.voice_bar.is_none() {
            self.voice.voice_poll_ms = -1;
            return;
        }
        let comp_open = self.has_open_composition();
        let tick = voice::global().tick(field, comp_open);
        self.apply_voice_tick(tick, qh);
    }

    fn maybe_claim_menu_voice_toggle(&mut self, qh: &QueueHandle<Self>) {
        let ready = self.voice.can_commit(self.input_method.is_some())
            && self.session.input_policy().composing;
        let Some(clicked_at_ms) = self.menu_voice_gate.try_claim(
            Instant::now(),
            ready,
            reload_bus::claim_voice_toggle_request,
        ) else {
            return;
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
    }

    fn setup_ime(&mut self, qh: &QueueHandle<Self>) {
        let (Some(manager), Some(seat)) = (&self.ime_manager, &self.seat) else {
            return;
        };
        let im = manager.get_input_method(seat, qh, ());
        self.input_method = Some(im);
        tracing::debug!("input method registered");
    }

    fn setup_virtual_keyboard(&mut self, qh: &QueueHandle<Self>) {
        let (Some(manager), Some(seat)) = (&self.virtual_keyboard_manager, &self.seat) else {
            tracing::warn!("Wayland virtual-keyboard unavailable; shortcuts may not pass through");
            return;
        };
        self.virtual_keyboard = Some(manager.create_virtual_keyboard(seat, qh, ()));
        tracing::debug!("virtual keyboard registered for unhandled key forwarding");
    }

    fn install_virtual_keymap(&mut self, keymap: &[u8]) {
        let Some(vk) = &self.virtual_keyboard else {
            return;
        };

        let mut file = match tempfile(libc::MFD_CLOEXEC) {
            Ok(file) => file,
            Err(e) => {
                tracing::warn!("failed to create virtual keyboard keymap fd: {e}");
                return;
            }
        };
        if file
            .set_len(keymap.len() as u64)
            .and_then(|_| file.write_all(keymap))
            .and_then(|_| file.seek(SeekFrom::Start(0)).map(|_| ()))
            .is_err()
        {
            tracing::warn!("failed to write virtual keyboard keymap");
            return;
        }

        vk.keymap(WL_KEYMAP_FORMAT_XKB_V1, file.as_fd(), keymap.len() as u32);
        self.virtual_keymap = Some(file);
        tracing::debug!("virtual keyboard keymap installed ({} bytes)", keymap.len());
    }

    /// Single place where the popup surface buffer is attached or detached,
    /// `panel_visible` changes, and wlroots popup map/hide transitions are
    /// recorded (for candidate panel, mode hint, deployment hint, and voice bar).
    fn commit_panel_buffer(&mut self, next: Option<PopupBuffer<'_>>, showing_voice: bool) {
        let now = Instant::now();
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
                let same_size = self.panel_visible && self.last_panel_physical_size == Some(buf.physical);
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
                if !self.panel_visible {
                    self.panel_visible = true;
                    self.voice.note_popup_mapped(now);
                }
                self.panel_showing_voice = showing_voice;
            }
            None => {
                surface.attach(None, 0, 0);
                surface.commit();
                self.last_panel_physical_size = None;
                if self.panel_visible {
                    self.panel_visible = false;
                    self.voice.note_popup_hidden(now);
                    self.idle_trim_until = Some(now + crate::panel::IDLE_CACHE_TRIM_DELAY);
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
        let (Some(compositor), Some(im), Some(shm)) =
            (&self.compositor, &self.input_method, &self.shm)
        else {
            return;
        };
        // 1x1 transparent dummy buffer to make surface valid for KWin
        // KWin drops surfaces without buffers, so it won't send TextInputRectangle.
        let buffer = match self.panel_buffers.write(0, shm, qh, (1, 1), 1, &[0; 4]) {
            Ok(buffer) => buffer.clone(),
            Err(e) => {
                tracing::warn!("failed to create dummy SHM buffer: {e}");
                return;
            }
        };
        let surface = compositor.create_surface(qh, ());
        self.panel_scale.attach_surface(&surface, qh);
        let popup = im.get_input_popup_surface(&surface, qh, ());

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
                        tracing::warn!("failed to write voice bar SHM buffer: {e}");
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

    fn prune_session_corrections(&self) -> bool {
        crate::surrounding::retain_verified_corrections(&self.session, &self.surrounding_text)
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
        self.mode_hint_until = Some(mode_hint_deadline(
            self.renderer
                .as_ref()
                .map(|_| Duration::from_secs_f32(theme.mode_hint.duration)),
        ));
        self.show_panel(ImeState::empty(), theme, qh);
        tracing::info!("IME mode changed: {}", if ascii_mode { "EN" } else { "CN" });
    }

    /// Publish one `ImeState` to the client: commit first, then the new
    /// preedit, then a single `commit(serial)` — the order
    /// `zwp_input_method_v2.commit` prescribes.  Every path that produces a
    /// state goes through here so none of them can forget the preedit.
    fn apply_state_to_input_method(&mut self, state: &ImeState, theme: &ResolvedImeTheme) {
        let serial = self.voice.serial;
        let _ = self.apply_state_to_input_method_with_serial(state, theme, serial);
    }

    fn apply_state_to_input_method_with_serial(
        &mut self,
        state: &ImeState,
        theme: &ResolvedImeTheme,
        serial: u32,
    ) -> bool {
        let allow_inline_replacement = state.delete_before > 0
            && self
                .surrounding_text
                .allows_inline_replacement(state.replace_original.as_deref());
        let Some(im) = &self.input_method else {
            return false;
        };
        if let Some(committed) = &state.committed {
            if !committed.is_empty() {
                if state.delete_before > 0 {
                    if !allow_inline_replacement {
                        tracing::debug!("Wayland inline correction skipped: surrounding text mismatch");
                    } else if let Some(original) = state
                        .replace_original
                        .as_deref()
                        .filter(|s| !s.is_empty())
                    {
                        let (del_suffix, ins_suffix) =
                            crate::surrounding::minimal_inline_replacement(original, committed);
                        if !del_suffix.is_empty() {
                            im.delete_surrounding_text(del_suffix.len() as u32, 0);
                        }
                        if !ins_suffix.is_empty() {
                            tracing::debug!(
                                "Wayland commit_string (correction): del={}B ins={} chars",
                                del_suffix.len(),
                                ins_suffix.chars().count()
                            );
                            im.commit_string(ins_suffix.to_owned());
                        }
                        self.surrounding_text.apply_commit(del_suffix, ins_suffix);
                    }
                } else {
                    tracing::debug!("Wayland commit_string: {} chars", committed.chars().count());
                    tracing::trace!("Wayland commit_string: {committed:?}");
                    im.commit_string(committed.clone());
                    self.surrounding_text.apply_commit("", committed);
                }
            }
        }
        let has_floating_panel =
            self.renderer.is_some() && self.compositor.is_some() && self.shm.is_some();
        let (preedit, caret) = client_preedit(state, &theme.ui, has_floating_panel);
        let cursor = preedit_cursor_bytes(preedit, caret);
        // v2 has no converted-span style; clients style preedit, so keep both caret ends together.
        im.set_preedit_string(preedit.to_owned(), cursor, cursor);
        im.commit(serial);
        true
    }

    fn clear_client_preedit(&mut self) {
        let Some(im) = &self.input_method else { return };
        im.set_preedit_string(String::new(), 0, 0);
        im.commit(self.voice.serial);
    }

    /// Apply a `content_type` that `done` made current.
    fn apply_content_type(&mut self, hint: u32, purpose: u32) {
        let policy = content_type_policy(hint, purpose);
        if !policy.composing {
            self.control_alt_tap.clear();
            self.swallowed_ai_keys.clear();
            self.deployment.reset();
            self.deployment_text = None;
            let ended = self.voice.end_field(voice::global(), voice::FieldEnd::Other);
            self.voice_buttons.clear();
            self.voice_pressed = None;
            if ended {
                self.hide_panel_popup();
            }
        }
        let previous = self.session.input_policy();
        self.session.set_input_policy(policy);
        if !policy.composing {
            self.surrounding_text.invalidate();
        }
        if previous.composing && !policy.composing {
            tracing::debug!("Wayland: sensitive content type, passing keys through");
            self.key_repeat.cancel();
            self.clear_client_preedit();
            self.hide_panel_popup();
        }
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
            self.voice.deactivate_deadline,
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
            self.voice.can_commit(self.input_method.is_some())
                && self.session.input_policy().composing,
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

    fn handle_prediction(&mut self, qh: &QueueHandle<Self>) {
        if !self.voice.active
            || !reload_bus::engine_enabled()
            || !self.session.input_policy().composing
        {
            return;
        }
        let pruned = self.prune_session_corrections();
        let state = self.session.peek_state();
        if state.prediction
            || state.cloud_start.is_some()
            || state.prediction_loading
            || self.panel_visible
            || pruned
        {
            let theme = self.theme_resolver.current_for_key_path();
            self.show_panel(state, &theme, qh);
        }
    }

    /// Drop the UI built from the dictionaries a reload just replaced.
    fn handle_reload(&mut self, qh: &QueueHandle<Self>) {
        tracing::info!("Wayland IME: clearing composition after librime reload");
        self.key_repeat.cancel();
        self.control_alt_tap.clear();
        self.swallowed_ai_keys.clear();
        self.deployment.reset();
        self.surrounding_text.invalidate();
        self.session.clear_composition();
        self.clear_client_preedit();
        self.mode_hint_until = None;
        if !reload_bus::engine_enabled() {
            voice::global().on_daemon_disabled();
            self.clear_voice_ui();
        }
        self.hide_panel_popup();
        self.deployment_text = None;

        // Without a virtual keyboard a grab cannot replay physical shortcuts.
        if !reload_bus::engine_enabled() && self.virtual_keyboard.is_none() {
            if let Some(grab) = self.keyboard_grab.take() {
                grab.release();
            }
        } else if self.keyboard_grab.is_none()
            && (self.voice.pending_active == Some(true)
                || (self.voice.active
                    && self.voice.pending_active != Some(false)
                    && self.voice.deactivate_deadline.is_none()))
        {
            if let Some(input_method) = &self.input_method {
                self.keyboard_grab = Some(input_method.grab_keyboard(qh, ()));
            }
        }
    }

    fn handle_key_event(
        &mut self,
        evdev_keycode: u32,
        key_state: wl_keyboard::KeyState,
        qh: &QueueHandle<Self>,
    ) {
        let started = Instant::now();
        if key_state == wl_keyboard::KeyState::Released {
            self.handle_key_release(evdev_keycode, qh, started);
            return;
        }

        // A new press always supersedes whatever was repeating.
        self.key_repeat.cancel();
        if let Some(menu) = self.word_menu.take() {
            let handled = self.voice.active
                && reload_bus::engine_enabled()
                && self.session.input_policy().composing
                && menu.press(key_sym(self.xkb_state.as_ref(), evdev_keycode));
            let latest = self.session.peek_state();
            let theme = self.theme_resolver.current_for_key_path();
            self.show_panel(latest, &theme, qh);
            if handled {
                return;
            }
        }

        // When inactive (e.g. during debounce window after deactivate), forward
        // all keys directly to the application instead of processing them.
        // A solo Shift press is the exception: Hyprland starts delivering keys
        // to the grab right after `activate`, long before the `done` that sets
        // `active`, so a Shift tapped right after focus lands here. It must
        // still arm librime's ascii_composer, or the release path below sees
        // an unpaired Shift and the zh/en toggle never fires.
        if !self.voice.active {
            let sym = key_sym(self.xkb_state.as_ref(), evdev_keycode);
            let base_sym = key_sym(self.xkb_base_state.as_ref(), evdev_keycode);
            if is_shift_key(base_sym)
                && reload_bus::engine_enabled()
                && self.session.input_policy().composing
            {
                let _ = self
                    .session
                    .process_key_result(base_sym, shift_key_modifiers(self.mods));
            }
            self.forward_unhandled_key(evdev_keycode, sym);
            return;
        }

        // Password and PIN fields: nothing reaches librime and nothing is drawn.
        if !reload_bus::engine_enabled() || !self.session.input_policy().composing {
            self.swallowed_ai_keys.clear();
            self.forward_unhandled_key(
                evdev_keycode,
                key_sym(self.xkb_state.as_ref(), evdev_keycode),
            );
            return;
        }

        let keycode = evdev_keycode + 8;
        tracing::trace!(
            "key press: keycode={keycode} xkb_state={}",
            if self.xkb_state.is_some() {
                "ok"
            } else {
                "NONE"
            }
        );
        let sym_raw = key_sym(self.xkb_state.as_ref(), evdev_keycode);
        tracing::trace!("key sym: {sym_raw:#x}");
        if sym_raw == xkb::keysyms::KEY_NoSymbol {
            self.control_alt_tap.clear();
            tracing::warn!("unmapped key: forwarding without XKB translation");
            self.forward_unhandled_key(evdev_keycode, sym_raw);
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
            if self.voice.pending_active == Some(false) || self.voice.deactivate_deadline.is_some()
            {
                self.control_alt_tap.clear();
            }
            self.forward_unhandled_key(evdev_keycode, sym_raw);
            return;
        }
        if key_policy::should_bypass_empty_composition(sym_raw, dispatch_mods, &before_state) {
            self.forward_unhandled_key(evdev_keycode, sym_raw);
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
                self.forward_unhandled_key(evdev_keycode, sym_raw);
                return;
            };
            self.update_ascii_mode(result.state.is_english_mode(), &theme, qh);
            self.apply_state_to_input_method(&result.state, &theme);
            self.show_panel(result.state, &theme, qh);
            runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
            if !result.accepted {
                self.forward_unhandled_key(evdev_keycode, sym_raw);
            }
            return;
        }

        let keysym = key_policy::candidate_arrow_key(
            if shift_press { base_sym } else { sym_raw },
            dispatch_mods,
            &before_state,
            candidate_panel_layout(&theme),
        );
        let result = match self.session.process_key_result(keysym, dispatch_mods) {
            Some(r) => r,
            None => {
                // librime says it cannot process this key at all.
                self.forward_unhandled_key(evdev_keycode, sym_raw);
                return;
            }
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
                impl WlrootsVoiceHost for ToggleHost<'_> {
                    fn has_input_method(&self) -> bool {
                        self.app.input_method.is_some()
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
                    fn commit_composition_alone(&mut self, serial: u32) -> bool {
                        let sent = if let Some(committed) = self.app.session.commit_composition() {
                            self.app.apply_state_to_input_method_with_serial(
                                &committed,
                                self.theme,
                                serial,
                            )
                        } else {
                            false
                        };
                        self.app.ime_state = None;
                        sent
                    }
                    fn commit_toggle_composition(&mut self, serial: u32) -> bool {
                        let sent = self.app.apply_state_to_input_method_with_serial(
                            &self.toggle_state,
                            self.theme,
                            serial,
                        );
                        self.app.ime_state = None;
                        sent
                    }
                    fn commit_voice_text(&mut self, text: &str, serial: u32) -> bool {
                        let Some(im) = &self.app.input_method else {
                            return false;
                        };
                        self.app.session.invalidate_prediction_context();
                        im.commit_string(text.to_owned());
                        im.commit(serial);
                        self.app.surrounding_text.apply_commit("", text);
                        true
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
            self.forward_unhandled_key(evdev_keycode, sym_raw);
            return;
        }

        let ime_state = result.state;

        let consumed = result.accepted;
        self.update_ascii_mode(ime_state.is_english_mode(), &theme, qh);

        tracing::trace!(
            "ime state: consumed={} ascii_mode={} commit={:?} preedit={:?} candidates={}",
            consumed,
            ime_state.ascii_mode,
            ime_state.committed,
            ime_state.preedit,
            ime_state.candidates.len(),
        );

        if !consumed {
            // librime rejected the key, but it can still have flushed a commit
            // on the way out (the ascii_composer confirms the composition when
            // it switches mode).  Publishing the state before forwarding is
            // what keeps those characters from being dropped.
            self.apply_state_to_input_method(&ime_state, &theme);
            self.show_panel(ime_state, &theme, qh);
            self.forward_unhandled_key(evdev_keycode, sym_raw);
            runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
            return;
        }

        self.apply_state_to_input_method(&ime_state, &theme);

        // Forward consumed Ctrl shortcuts that the app should still
        // receive (e.g. Ctrl+` for terminal quake toggle). Match the
        // precise list from the original linux.rs implementation.
        if !ime_state.is_package_switcher()
            && self.session.should_forward_consumed_shortcut(sym_raw, effective_mods)
        {
            self.forward_unhandled_key(evdev_keycode, sym_raw);
        } else {
            // The compositor stopped repeating this key when the grab took it,
            // so held Backspace/arrows/select keys have to repeat from here.
            self.key_repeat.arm(
                evdev_keycode,
                key_repeats(self.xkb_keymap.as_ref(), evdev_keycode),
            );
        }

        self.show_panel(ime_state, &theme, qh);
        runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
    }

    fn handle_key_release(&mut self, evdev_keycode: u32, qh: &QueueHandle<Self>, started: Instant) {
        self.key_repeat.cancel_for(evdev_keycode);
        let composing = reload_bus::engine_enabled() && self.session.input_policy().composing;
        // Modifier detection must use the pristine state: at release time the
        // Shift key is still depressed in the live state, which resolves it to
        // its level-2 keysym (Caps_Lock) and breaks `is_shift_key`.
        let sym_raw = key_sym(self.xkb_base_state.as_ref(), evdev_keycode);
        tracing::debug!(
            "key release: keycode={} sym={sym_raw:#x} is_shift={} composing={}",
            evdev_keycode + 8,
            is_shift_key(sym_raw),
            composing
        );
        if is_shift_key(sym_raw) && composing {
            match self
                .session
                .process_key_result(sym_raw, shift_key_modifiers(self.mods | RIME_RELEASE_MASK))
            {
                Some(result) => {
                    tracing::debug!(
                        "shift release processed: ascii_mode={}",
                        result.state.ascii_mode
                    );
                    let theme = self.theme_resolver.current_for_key_path();
                    self.update_ascii_mode(result.state.is_english_mode(), &theme, qh);
                    self.apply_state_to_input_method(&result.state, &theme);
                    self.show_panel(result.state, &theme, qh);
                    runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
                }
                None => tracing::debug!("shift release: process_key_result returned None"),
            }
        } else if self.voice.active && composing {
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
                self.apply_state_to_input_method(&result.state, &theme);
                self.show_panel(result.state, &theme, qh);
                runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
            } else if key_policy::should_forward_chord_release(sym, self.mods, &self.session.state()) {
                if let Some(result) = self
                    .session
                    .process_key_result(sym, self.mods | RIME_RELEASE_MASK)
                {
                    let theme = self.theme_resolver.current_for_key_path();
                    self.update_ascii_mode(result.state.is_english_mode(), &theme, qh);
                    self.apply_state_to_input_method(&result.state, &theme);
                    self.show_panel(result.state, &theme, qh);
                    runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
                    if result.accepted {
                        self.forwarded_keys.remove(&evdev_keycode);
                        return;
                    }
                }
                // Rime may reject the release after consuming the chord press.
                self.forwarded_keys.remove(&evdev_keycode);
                self.forward_physical_key(evdev_keycode, WL_KEY_RELEASED);
                return;
            }
        }
        if self.forwarded_keys.remove(&evdev_keycode) {
            self.forward_physical_key(evdev_keycode, WL_KEY_RELEASED);
        }
    }

    /// A primary click on the panel: the same session calls and client updates
    /// as a number-key selection or a page key.
    fn handle_panel_click(&mut self, click: PanelClick, qh: &QueueHandle<Self>) {
        if !self.voice.active
            || !reload_bus::engine_enabled()
            || !self.session.input_policy().composing
        {
            return;
        }
        if let Some(menu) = self.word_menu.take() {
            if let PanelClick::Candidate(index) = click {
                menu.choose(index);
            }
            let latest = self.session.peek_state();
            let theme = self.theme_resolver.current_for_key_path();
            self.show_panel(latest, &theme, qh);
            return;
        }
        if self.prune_session_corrections() {
            let current = self.session.peek_state();
            let theme = self.theme_resolver.current_for_key_path();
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
        self.apply_state_to_input_method(&state, &theme);
        self.show_panel(state, &theme, qh);
    }

    fn forward_unhandled_key(&mut self, evdev_keycode: u32, sym: u32) {
        if self.virtual_keyboard.is_some() && self.virtual_keymap.is_some() {
            self.forwarded_keys.insert(evdev_keycode);
            self.forward_physical_key(evdev_keycode, WL_KEY_PRESSED);
        } else if self.forward_text_key(sym) {
            // Text commits do not deliver a physical press for the client to
            // repeat. Keep repeating from the grab until its release arrives.
            self.key_repeat.arm(
                evdev_keycode,
                key_repeats(self.xkb_keymap.as_ref(), evdev_keycode),
            );
        }
        if !key_policy::is_modifier_keysym(sym) {
            self.surrounding_text.invalidate();
            self.session.key_left_to_application(sym, self.mods);
            if self.panel_visible
                && self.ime_state.as_ref().is_some_and(|s| s.prediction)
                && !self.session.peek_state().prediction
            {
                self.hide_panel_popup();
            }
        }
    }

    fn forward_physical_key(&self, evdev_keycode: u32, state: u32) {
        let Some(vk) = &self.virtual_keyboard else {
            return;
        };
        vk.key(self.last_key_time, evdev_keycode, state);
    }

    // Forward a key to the application when IME does not consume it.
    // zwp_input_method_v2 has no explicit forward_key request; we use
    // commit_string for printable chars and delete_surrounding_text for
    // delete/backspace. Arrow/cursor keys cannot be represented by these
    // text-only requests; complete native routing requires a virtual keyboard.
    fn forward_text_key(&mut self, sym: u32) -> bool {
        // Neither delete_surrounding_text nor literal whitespace can express
        // a shortcut (Ctrl+Backspace, Alt+Return, Win+Space, ...).
        if self.mods & (RIME_MOD_CONTROL | RIME_MOD_ALT | RIME_MOD_SUPER) != 0 {
            return false;
        }
        let Some(im) = &self.input_method else {
            return false;
        };
        let serial = self.voice.serial;
        let committed = match sym {
            // Space
            0x0020 => {
                im.commit_string(" ".into());
                im.commit(serial);
                true
            }
            // Return / KP_Enter
            0xff0d | 0xff8d => {
                im.commit_string("\n".into());
                im.commit(serial);
                true
            }
            // The protocol counts UTF-8 bytes. Use each fresh collapsed
            // surrounding snapshot only once, then let repeats wait for done.
            0xff08 | 0xffff => {
                if let Some((before, after)) = self.surrounding_text.take_delete(sym == 0xff08) {
                    im.delete_surrounding_text(before, after);
                    im.commit(serial);
                }
                // Keep the repeat timer alive while awaiting a fresh snapshot.
                return true;
            }
            // Tab
            0xff09 => {
                im.commit_string("\t".into());
                im.commit(serial);
                true
            }
            _ => {
                // Without a virtual keyboard there is no physical forwarding
                // path. Rime declines plain digits and ASCII-mode letters;
                // they still need to reach the client as committed text.
                if let Some(ch) = unhandled_keysym_text(sym, self.mods) {
                    im.commit_string(ch.to_string());
                    im.commit(serial);
                    true
                } else {
                    false
                }
            }
        };
        committed
    }
}

// ── Dispatch implementations ──────────────────────────────────────────────────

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
            match interface.as_str() {
                "wl_compositor" => {
                    state.compositor = Some(registry.bind(name, version.min(6), qh, ()));
                }
                "wl_shm" => {
                    state.shm = Some(registry.bind(name, version.min(1), qh, ()));
                }
                "wl_seat" => {
                    state.seat = Some(registry.bind(name, version.min(7), qh, ()));
                }
                "zwp_input_method_manager_v2" => {
                    state.ime_manager = Some(registry.bind(name, 1, qh, ()));
                }
                "zwp_virtual_keyboard_manager_v1" => {
                    state.virtual_keyboard_manager = Some(registry.bind(name, 1, qh, ()));
                }
                _ => {}
            }
        }
    }
}

impl Dispatch<ZwpInputMethodV2, ()> for App {
    fn event(
        state: &mut Self,
        proxy: &ZwpInputMethodV2,
        event: zwp_input_method_v2::Event,
        _: &(),
        _conn: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        match event {
            zwp_input_method_v2::Event::Activate => {
                state.voice.on_activate();
                state.control_alt_tap.clear();
                state.surrounding_text.invalidate();
                state.session.clear_inline_corrections();
                if state.keyboard_grab.is_none()
                    && (reload_bus::engine_enabled() || state.virtual_keyboard.is_some())
                {
                    state.keyboard_grab = Some(proxy.grab_keyboard(qh, ()));
                }
                tracing::debug!("IME activate pending until done");
            }
            zwp_input_method_v2::Event::Deactivate => {
                state.voice.on_deactivate();
                state.control_alt_tap.clear();
                state.surrounding_text.invalidate();
                state.session.clear_inline_corrections();
                tracing::debug!("IME deactivate pending until done");
            }
            zwp_input_method_v2::Event::SurroundingText {
                text,
                cursor,
                anchor,
            } => {
                state.voice.on_surrounding_text(text.clone(), cursor, anchor);
                state.surrounding_text.stage(text, cursor, anchor);
            }
            zwp_input_method_v2::Event::ContentType { hint, purpose } => {
                let hint = match hint {
                    WEnum::Value(hint) => hint.bits(),
                    WEnum::Unknown(raw) => raw,
                };
                let purpose = match purpose {
                    WEnum::Value(purpose) => purpose as u32,
                    WEnum::Unknown(raw) => raw,
                };
                tracing::debug!("IME content type: hint={hint:#x} purpose={purpose}");
                state.voice.on_content_type(hint, purpose);
            }
            zwp_input_method_v2::Event::Done => {
                // `done` makes every double-buffered event since the last one
                // current, in the order the protocol lists them.
                let now = Instant::now();
                let effect = state.voice.on_done(now, voice::global());
                if state.surrounding_text.done() {
                    let session_pruned = state.prune_session_corrections();
                    if state.panel_visible {
                        if let Some(mut shown) = state.ime_state.clone() {
                            if strip_stale_corrections(&mut shown, &state.surrounding_text)
                                || session_pruned
                            {
                                let theme = state.theme_resolver.current_for_key_path();
                                state.show_panel(shown, &theme, qh);
                            }
                        }
                    }
                }
                match effect.next_active {
                    Some(true) => {
                        crate::engine::sync_voice_available(
                            &state.session,
                            voice::global().is_available(),
                        );
                        let had_deployment_hint = state.deployment_text.is_some();
                        state.deployment.reset();
                        state.deployment_text = None;
                        if had_deployment_hint {
                            state.hide_panel_popup();
                        }
                        if !effect.continued_field {
                            state.swallowed_ai_keys.clear();
                            state.menu_voice_gate.on_focus_in(now);
                        }
                        tracing::debug!(
                            "IME activated (continued_field={})",
                            effect.continued_field
                        );
                    }
                    Some(false) => {
                        state.menu_voice_gate.on_focus_out();
                        let had_deployment_hint = state.deployment_text.is_some();
                        state.deployment.reset();
                        state.deployment_text = None;
                        if had_deployment_hint {
                            state.hide_panel_popup();
                        }
                        state.surrounding_text.invalidate();
                        if state.panel_visible
                            && state.ime_state.as_ref().is_some_and(|shown| {
                                shown.prediction
                                    && shown
                                        .candidates
                                        .iter()
                                        .any(crate::surrounding::is_inline_replacement_candidate)
                            })
                        {
                            let current = state.session.peek_state();
                            let theme = state.theme_resolver.current_for_key_path();
                            state.show_panel(current, &theme, qh);
                        }
                        tracing::debug!("IME deactivation deferred for debounce");
                    }
                    None => {}
                }
                if let Some((hint, purpose)) = effect.content_type {
                    state.apply_content_type(hint, purpose);
                }
                if effect.voice_ended {
                    state.voice_buttons.clear();
                    state.voice_pressed = None;
                    state.redraw_panel(qh);
                }
                if effect.next_active == Some(true) {
                    // activate also dropped the preedit the compositor was
                    // holding, so a composition that survived the debounce has
                    // to be published again or the client and Rime silently
                    // disagree about what is being typed.  A sensitive content
                    // type has already emptied the session by now.
                    let mut current = state.session.state();
                    strip_stale_corrections(&mut current, &state.surrounding_text);
                    if !current.preedit.is_empty() || !current.candidates.is_empty() {
                        let theme = state.theme_resolver.current_for_key_path();
                        state.apply_state_to_input_method(&current, &theme);
                        state.show_panel(current, &theme, qh);
                    }
                }
            }
            zwp_input_method_v2::Event::Unavailable => {
                state.menu_voice_gate.on_focus_out();
                state.end_voice_field(Some(qh));
                runtime_log::drain_key_stats();
                state.surrounding_text.invalidate();
                // KDE Plasma: this fires when another IME (Fcitx5, IBus, Maliit) already
                // holds the input-method slot, OR if "Virtual Keyboard" in System Settings
                // → Input Devices is not set to "None".  Signal the event loop to exit
                // gracefully so the IBus/XIM threads keep running for KDE apps.
                tracing::warn!(
                    "zwp_input_method_v2: Unavailable — Wayland backend shutting down. \
                     On KDE Plasma: disable the virtual keyboard under System Settings \
                     → Input Devices → Virtual Keyboard and make sure no other IME \
                     (fcitx5, ibus) is running. The IBus/XIM backends will continue \
                     serving apps via QT_IM_MODULE/XMODIFIERS."
                );
                state.wayland_unavailable = true;
            }
            _ => {}
        }
    }
}

impl Dispatch<ZwpInputMethodKeyboardGrabV2, ()> for App {
    fn event(
        state: &mut Self,
        proxy: &ZwpInputMethodKeyboardGrabV2,
        event: zwp_input_method_keyboard_grab_v2::Event,
        _: &(),
        _conn: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        if state.keyboard_grab.as_ref() != Some(proxy) {
            return;
        }
        match event {
            zwp_input_method_keyboard_grab_v2::Event::Keymap { format, fd, size } => {
                tracing::debug!("keyboard grab: keymap received format={format:?} size={size}");
                if format != WEnum::Value(wl_keyboard::KeymapFormat::XkbV1) {
                    tracing::warn!("keyboard grab: unexpected keymap format {format:?}, skipping");
                    return;
                }
                let mmap = memmap2::MmapOptions::new()
                    .len(size as usize)
                    .map_raw_read_only(&fd);
                if let Ok(mmap) = mmap {
                    let keymap_bytes =
                        unsafe { std::slice::from_raw_parts(mmap.as_ptr(), size as usize) };
                    let keymap_text = keymap_bytes.strip_suffix(&[0]).unwrap_or(keymap_bytes);
                    let s = String::from_utf8_lossy(keymap_text).into_owned();
                    if let Some(km) = xkb::Keymap::new_from_string(
                        &state.xkb_context,
                        s.clone(),
                        xkb::KEYMAP_FORMAT_TEXT_V1,
                        xkb::KEYMAP_COMPILE_NO_FLAGS,
                    ) {
                        state.xkb_state = Some(xkb::State::new(&km));
                        state.xkb_base_state = Some(xkb::State::new(&km));
                        state.xkb_keymap = Some(km);
                        state.install_virtual_keymap(keymap_bytes);
                    }
                }
            }
            zwp_input_method_keyboard_grab_v2::Event::Key {
                key,
                time,
                state: ks,
                ..
            } => {
                state.last_key_time = time;
                if let WEnum::Value(key_state) = ks {
                    state.handle_key_event(key, key_state, qh);
                    crate::request_claim();
                }
            }
            zwp_input_method_keyboard_grab_v2::Event::Modifiers {
                mods_depressed,
                mods_latched,
                mods_locked,
                group,
                ..
            } => {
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
                if let (Some(vk), Some(_)) = (&state.virtual_keyboard, &state.virtual_keymap) {
                    vk.modifiers(mods_depressed, mods_latched, mods_locked, group);
                }
            }
            zwp_input_method_keyboard_grab_v2::Event::RepeatInfo { rate, delay } => {
                tracing::debug!("keyboard grab: repeat rate={rate} delay={delay}");
                state.key_repeat.set_info(rate, delay);
            }
            _ => {}
        }
    }
}

impl Dispatch<ZwpInputPopupSurfaceV2, ()> for App {
    fn event(
        state: &mut Self,
        _proxy: &ZwpInputPopupSurfaceV2,
        event: zwp_input_popup_surface_v2::Event,
        _: &(),
        _conn: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        if let zwp_input_popup_surface_v2::Event::TextInputRectangle {
            x,
            y,
            width,
            height,
        } = event
        {
            tracing::trace!("cursor hint: {x},{y} {width}x{height}");
            // KWin (and other Wayland compositors) often require a re-commit of the surface
            // after sending TextInputRectangle, otherwise the popup might not be mapped or updated.
            let has_content = state
                .ime_state
                .as_ref()
                .map_or(false, |s| !s.candidates.is_empty());
            let show_mode_hint = deadline_active(state.mode_hint_until);
            let show_voice_bar = state.voice.voice_bar.is_some();
            if state.panel_surface.is_some() && (has_content || show_mode_hint || show_voice_bar) {
                tracing::debug!("rerender_panel_after_rectangle");
                state.pointer_pos = None;
                state.panel_pointer.clear();
                state.voice_pressed = None;
                state.redraw_panel(qh);
            }
        }
    }
}

delegate_noop!(App: ignore WlCompositor);
delegate_noop!(App: ignore WlRegion);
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

/// Pointer input on the candidate popup.  The popup never takes keyboard
/// focus (input-method popups cannot), so clicking it leaves the client's text
/// input focused.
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
delegate_noop!(App: ignore WlKeyboard);
delegate_noop!(App: ignore ZwpInputMethodManagerV2);
delegate_noop!(App: ignore ZwpVirtualKeyboardManagerV1);
delegate_noop!(App: ignore ZwpVirtualKeyboardV1);

// ── Entry point ────────────────────────────────────────────────────────────────

/// Returns Ok(()) when the Wayland input-method slot is unavailable (e.g. KDE
/// virtual keyboard is active) so the caller can keep IBus/XIM threads alive.
pub fn run(engine: CoreEngine, frontend: crate::frontend::Frontend) -> Result<(), String> {
    let session = crate::engine::create_session(&engine)
        .map_err(|e| format!("failed to create Wayland Rime session: {e}"))?;

    let conn = Connection::connect_to_env().map_err(|e| format!("Wayland connection: {e}"))?;
    let (globals, mut queue) =
        registry_queue_init::<App>(&conn).map_err(|e| format!("registry: {e}"))?;
    let qh = queue.handle();

    let compositor: WlCompositor = globals
        .bind(&qh, 1..=6, ())
        .map_err(|e| format!("wl_compositor not advertised: {e}"))?;
    let shm: WlShm = globals
        .bind(&qh, 1..=1, ())
        .map_err(|e| format!("wl_shm not advertised: {e}"))?;
    let seat: WlSeat = globals
        .bind(&qh, 1..=7, ())
        .map_err(|e| format!("wl_seat not advertised: {e}"))?;
    let ime_manager: ZwpInputMethodManagerV2 = globals.bind(&qh, 1..=1, ()).map_err(|_| {
        // KDE Plasma < 5.24 does not implement this protocol; Plasma 5.24+ does.
        "compositor does not advertise zwp_input_method_manager_v2 \
         (KDE Plasma < 5.24, GNOME Shell without the mutter fork, or a compositor \
         that does not implement the Wayland input-method-v2 protocol)"
            .to_string()
    })?;
    let virtual_keyboard_manager: Option<ZwpVirtualKeyboardManagerV1> = globals
        .bind(&qh, 1..=1, ())
        .map_err(|e| {
            tracing::warn!(
                "compositor does not advertise zwp_virtual_keyboard_manager_v1; \
                 shortcut forwarding will be limited: {e}"
            );
            e
        })
        .ok();

    let _voice_guard = BackendVoiceGuard::new(|| {
        voice::global().end_backend(BackendKind::WaylandWlroots);
    });
    let mut app = App::new(session);
    app.panel_scale.bind_initial(&globals, &qh);
    app.compositor = Some(compositor);
    app.shm = Some(shm);
    app.seat = Some(seat);
    app.ime_manager = Some(ime_manager);
    app.virtual_keyboard_manager = virtual_keyboard_manager;

    app.setup_ime(&qh);
    app.setup_virtual_keyboard(&qh);
    queue
        .roundtrip(&mut app)
        .map_err(|e| format!("initial Wayland roundtrip: {e}"))?;
    if app.wayland_unavailable {
        tracing::warn!("Wayland input-method slot unavailable; backend stopped");
        return Ok(());
    }
    frontend.connected();
    app.renderer = load_font().and_then(PanelRenderer::new);
    if app.renderer.is_none() {
        tracing::warn!("panel renderer unavailable: no font found");
    }

    let reload_signal = reload_bus::subscribe();
    let prediction_signal = reload_bus::subscribe_prediction();
    let (mut voice_watcher, initial_voice_click) = reload_bus::VoiceSignalWatcher::new();
    if initial_voice_click {
        app.menu_voice_gate.on_click_notified(Instant::now());
    }

    tracing::info!("Wayland IME running (popup-surface positioning)");
    let mut activity = Some(crate::hot_update::activity());
    loop {
        activity.get_or_insert_with(crate::hot_update::activity);
        if app.wayland_unavailable {
            tracing::info!("Wayland IME exiting gracefully (slot unavailable)");
            return Ok(());
        }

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

        if app
            .voice
            .expire_deactivate_if_due(Instant::now(), voice::global())
        {
            app.voice_buttons.clear();
            app.voice_pressed = None;
            app.key_repeat.cancel();
            app.swallowed_ai_keys.clear();
            // `grab_keyboard` hands out an object whose `release` request is a
            // destructor; dropping the proxy alone leaves it alive in the
            // compositor, and the next activate takes a fresh grab.
            let had_grab = match app.keyboard_grab.take() {
                Some(grab) => {
                    grab.release();
                    true
                }
                None => false,
            };
            app.session.reset();
            app.mode_hint_until = None;
            app.hide_panel_popup();
            runtime_log::drain_key_stats();
            tracing::debug!("IME deactivated after debounce (had_grab={had_grab})");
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
        app.maybe_claim_menu_voice_toggle(&qh);
        app.tick_voice(&qh);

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
            Err(e) => return Err(format!("Wayland flush: {e}")),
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
            if err.kind() != std::io::ErrorKind::Interrupted {
                return Err(format!("Wayland poll failed: {err}"));
            }
            continue;
        }
        if let Some(signal) = &reload_signal {
            if signal.take() {
                activity.get_or_insert_with(crate::hot_update::activity);
                app.handle_reload(&qh);
            }
        }
        if let Some(signal) = &prediction_signal {
            if signal.take() {
                activity.get_or_insert_with(crate::hot_update::activity);
                app.handle_prediction(&qh);
            }
        }
        if let Some(idx) = voice_pfd_idx {
            if voice_watcher.handle_revents(pfds[idx].revents) {
                activity.get_or_insert_with(crate::hot_update::activity);
                app.menu_voice_gate.on_click_notified(Instant::now());
            }
        }
        if pfds[0].revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0 {
            return Err(format!(
                "Wayland socket disconnected: {:#x}",
                pfds[0].revents
            ));
        }
        if pfds[0].revents & libc::POLLIN != 0 {
            activity.get_or_insert_with(crate::hot_update::activity);
            if let Err(e) = queue.blocking_dispatch(&mut app) {
                tracing::warn!("Wayland dispatch error: {e}");
                return Err(format!("Wayland connection closed: {e}"));
            }
        }
    }
}

#[cfg(test)]
#[path = "../../keytao-core/tests/support/smoke_fixture.rs"]
mod smoke_fixture;

#[cfg(test)]
mod tests {
    use super::{content_type_policy, smoke_fixture, unhandled_keysym_text};

    #[test]
    fn number_row_and_keypad_digits_have_text_without_virtual_keyboard() {
        for digit in 0..=9u32 {
            for sym in ['0' as u32 + digit, 0xffb0 + digit] {
                assert_eq!(
                    unhandled_keysym_text(sym, 0),
                    char::from_u32('0' as u32 + digit)
                );
            }
        }
    }

    #[test]
    fn xkb_text_fallback_removes_only_terminators_and_preserves_unicode() {
        use keytao_core::RIME_MOD_CONTROL;
        assert_eq!(unhandled_keysym_text(0x0100_952e, 0), Some('键'));
        assert_eq!(unhandled_keysym_text(0x0101_f642, 0), Some('🙂'));
        assert_eq!(unhandled_keysym_text(0xffbe, 0), None);
        assert_eq!(unhandled_keysym_text(0x31, RIME_MOD_CONTROL), None);
    }

    #[test]
    fn password_and_pin_content_types_stop_composing() {
        // purpose password / pin
        assert!(!content_type_policy(0, 8).composing);
        assert!(!content_type_policy(0, 9).composing);
        // hint hidden_text / sensitive_data on an otherwise normal field
        assert!(!content_type_policy(0x40, 0).composing);
        assert!(!content_type_policy(0x80, 0).composing);
        assert!(!content_type_policy(0, 8).learning);
    }

    #[test]
    fn ordinary_content_types_keep_composing() {
        assert!(content_type_policy(0, 0).composing);
        // completion + spellcheck on a free-form field
        assert!(content_type_policy(0x3, 0).composing);
        // terminal is purpose 13 in text-input-v3, not a secret
        assert!(content_type_policy(0, 13).composing);
        // date is purpose 10 there, i.e. the IBus PIN value must not leak in
        assert!(content_type_policy(0, 10).composing);
    }

    struct V2RegistryState;
    wayland_client::delegate_noop!(V2RegistryState: ignore wayland_client::protocol::wl_registry::WlRegistry);

    struct FakeCorrectionProvider {
        items: std::sync::Mutex<Vec<keytao_core::PredictionItem>>,
    }

    impl keytao_core::PredictionProvider for FakeCorrectionProvider {
        fn predict(
            &self,
            _request: &keytao_core::PredictionRequest,
        ) -> Result<Vec<keytao_core::PredictionItem>, String> {
            Ok(self.items.lock().unwrap().clone())
        }
    }

    struct V2Compositor {
        server: std::os::unix::net::UnixStream,
        conn: super::Connection,
        queue: wayland_client::EventQueue<super::App>,
        app: super::App,
        im: super::ZwpInputMethodV2,
        arrivals: std::sync::mpsc::Receiver<()>,
        dir: std::path::PathBuf,
    }

    impl Drop for V2Compositor {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    impl V2Compositor {
        fn new(items: Vec<keytao_core::PredictionItem>) -> Self {
            use std::sync::{Arc, Mutex};
            let dir = smoke_fixture::scratch_dir("wayland-v2-correction");
            smoke_fixture::write(&dir).expect("write smoke fixture");
            let dict = dir.join(format!("{}.dict.yaml", smoke_fixture::SCHEMA_ID));
            let text = std::fs::read_to_string(&dict).unwrap();
            std::fs::write(&dict, text.replace("甲\taa", "格试文本\taa")).unwrap();
            std::fs::write(
                dir.join(keytao_core::english_mode::SETTINGS_FILE),
                r#"{"cloudPrediction":{"enabled":true,"delayMs":0,"contextChars":8,"composing":false}}"#,
            )
            .unwrap();
            let engine = super::CoreEngine::with_dirs(&dir, dir.to_string_lossy().into_owned());
            engine.init().expect("init engine");
            engine.set_prediction_provider(Some(Arc::new(FakeCorrectionProvider {
                items: Mutex::new(items),
            })));
            let session = Arc::new(engine.create_session().expect("create session"));
            session.select_schema(smoke_fixture::SCHEMA_ID).unwrap();
            session.set_ascii_mode(false);
            let (tx, rx) = std::sync::mpsc::channel();
            session.set_state_callback(Some(Arc::new(move || {
                let _ = tx.send(());
            })));

            let (client, server) = std::os::unix::net::UnixStream::pair().unwrap();
            let conn = super::Connection::from_socket(client).unwrap();
            let reg_q = conn.new_event_queue::<V2RegistryState>();
            let registry = conn.display().get_registry(&reg_q.handle(), ());
            let queue = conn.new_event_queue::<super::App>();
            let qh = queue.handle();
            let im = registry.bind::<super::ZwpInputMethodV2, _, _>(1, 1, &qh, ());
            let mut app = super::App::new(session);
            app.renderer = None;
            app.input_method = Some(im.clone());
            // Install minimal XKB keymap with Tab (15), 1 (2), Return (28),
            // BackSpace (14), Left (105), a (30), z (44), v (47).
            let keymap = "\
xkb_keymap {
  xkb_keycodes {
    minimum = 8; maximum = 255;
    <AE01> = 10; <BKSP> = 22; <TAB> = 23; <AD04> = 27; <RTRN> = 36;
    <AC01> = 38; <AB01> = 52; <AB04> = 55; <LEFT> = 113;
  };
  xkb_types { type \"ONE_LEVEL\" { modifiers = None; level_name[Level1] = \"Any\"; }; };
  xkb_compatibility {};
  xkb_symbols {
    key <AE01> { [ 1 ] };
    key <BKSP> { [ BackSpace ] };
    key <TAB>  { [ Tab ] };
    key <AD04> { [ r ] };
    key <RTRN> { [ Return ] };
    key <AC01> { [ a ] };
    key <AB01> { [ z ] };
    key <AB04> { [ v ] };
    key <LEFT> { [ Left ] };
  };
};";
            let km = super::xkb::Keymap::new_from_string(
                &app.xkb_context,
                keymap.to_string(),
                super::xkb::KEYMAP_FORMAT_TEXT_V1,
                super::xkb::KEYMAP_COMPILE_NO_FLAGS,
            )
            .unwrap();
            app.xkb_state = Some(super::xkb::State::new(&km));
            app.xkb_base_state = Some(super::xkb::State::new(&km));
            app.xkb_keymap = Some(km);

            let mut comp = Self {
                server,
                conn,
                queue,
                app,
                im,
                arrivals: rx,
                dir,
            };
            comp.requests();
            comp
        }

        fn event(&mut self, object: u32, opcode: u16, args: &[u32]) {
            use std::io::Write;
            let size = 8 + 4 * args.len();
            let mut bytes = Vec::with_capacity(size);
            bytes.extend_from_slice(&object.to_ne_bytes());
            bytes.extend_from_slice(&(((size as u32) << 16) | u32::from(opcode)).to_ne_bytes());
            for arg in args {
                bytes.extend_from_slice(&arg.to_ne_bytes());
            }
            self.server.write_all(&bytes).unwrap();
        }

        fn dispatch(&mut self) {
            self.conn
                .prepare_read()
                .unwrap()
                .read()
                .unwrap();
            self.queue.dispatch_pending(&mut self.app).unwrap();
        }

        fn send_activate_done(&mut self) {
            use wayland_client::Proxy;
            let id = self.im.id().protocol_id();
            self.event(id, 0, &[]); // activate
            self.event(id, 5, &[]); // done
            self.dispatch();
        }

        fn send_surrounding_done(&mut self, text: &str, cursor: u32, anchor: u32) {
            use wayland_client::Proxy;
            let id = self.im.id().protocol_id();
            let mut args = vec![(text.len() + 1) as u32];
            let mut padded = text.as_bytes().to_vec();
            padded.push(0);
            while padded.len() % 4 != 0 {
                padded.push(0);
            }
            for chunk in padded.chunks_exact(4) {
                args.push(u32::from_ne_bytes(chunk.try_into().unwrap()));
            }
            args.push(cursor);
            args.push(anchor);
            self.event(id, 2, &args); // surrounding_text
            self.event(id, 5, &[]); // done
            self.dispatch();
        }

        fn send_done_only(&mut self) {
            use wayland_client::Proxy;
            let id = self.im.id().protocol_id();
            self.event(id, 5, &[]); // done
            self.dispatch();
        }

        fn requests(&mut self) -> Vec<(u32, u16)> {
            use std::io::Read;
            self.conn.flush().unwrap();
            self.server.set_nonblocking(true).unwrap();
            let mut bytes = Vec::new();
            match self.server.read_to_end(&mut bytes) {
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {}
                res => {
                    res.unwrap();
                }
            }
            self.server.set_nonblocking(false).unwrap();
            let mut out = Vec::new();
            let mut offset = 0;
            while offset < bytes.len() {
                let object = u32::from_ne_bytes(bytes[offset..offset + 4].try_into().unwrap());
                let header = u32::from_ne_bytes(bytes[offset + 4..offset + 8].try_into().unwrap());
                out.push((object, header as u16));
                offset += (header >> 16) as usize;
            }
            out
        }

        fn commit_and_receive_correction(&mut self) {
            let _ = self.app.session.process_key_result(b'a' as u32, 0);
            let _ = self.app.session.process_key_result(b'a' as u32, 0);
            let commit = self.app.session.select_candidate_on_page(0).unwrap();
            assert_eq!(commit.committed.as_deref(), Some("格试文本"));
            // Wait for provider reply (first callback may be loading, second is overlay).
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
            while !self.app.session.peek_state().prediction {
                let rem = deadline.saturating_duration_since(std::time::Instant::now());
                assert!(!rem.is_zero(), "timed out waiting for correction overlay");
                let _ = self.arrivals.recv_timeout(rem);
            }
            let qh = self.queue.handle();
            self.app.handle_prediction(&qh);
        }
    }

    #[test]
    fn hidden_correction_is_cleared_from_session_so_keys_and_click_cannot_accept_it() {
        use wayland_client::Proxy;
        let mut comp = V2Compositor::new(vec![keytao_core::PredictionItem {
            text: "格式".into(),
            kind: keytao_core::PredictionKind::Correction,
            replace: Some("格试".into()),
            delete_chars: Some(4),
            commit_text: Some("格式文本".into()),
        }]);
        comp.send_activate_done();
        comp.send_surrounding_done("格试文本", 12, 12);
        comp.commit_and_receive_correction();
        assert!(comp.app.session.peek_state().prediction);
        comp.requests();

        // Client surrounding text changes to unrelated text -> correction must be hidden AND cleared from session.
        comp.send_surrounding_done("重要内容", 12, 12);
        assert!(
            !comp.app.session.peek_state().prediction,
            "stale correction must be cleared from session immediately when hidden"
        );
        // Subsequent done without surrounding_text drops current to None.
        comp.send_done_only();
        comp.requests();

        let im_id = comp.im.id().protocol_id();
        let qh = comp.queue.handle();
        // Press Tab (evdev 15), 1 (evdev 2), Return (evdev 28), and click candidate 0.
        for evdev in [15u32, 2u32, 28u32] {
            comp.app
                .handle_key_event(evdev, super::wl_keyboard::KeyState::Pressed, &qh);
        }
        comp.app
            .handle_panel_click(super::PanelClick::Candidate(0), &qh);
        let reqs = comp.requests();
        // zwp_input_method_v2 opcode 2 is delete_surrounding_text.
        assert!(
            !reqs.iter().any(|&(id, op)| id == im_id && op == 2),
            "hidden correction must never emit delete_surrounding_text, got reqs={reqs:?}"
        );
    }

    #[test]
    fn deactivate_and_focus_switch_inside_debounce_clear_correction_immediately() {
        use wayland_client::Proxy;
        let mut comp = V2Compositor::new(vec![keytao_core::PredictionItem {
            text: "格式".into(),
            kind: keytao_core::PredictionKind::Correction,
            replace: Some("格试".into()),
            delete_chars: Some(4),
            commit_text: Some("格式文本".into()),
        }]);
        comp.send_activate_done();
        comp.send_surrounding_done("格试文本", 12, 12);
        comp.commit_and_receive_correction();
        assert!(comp.app.session.peek_state().prediction);

        // Deactivate starts the 180 ms debounce; correction must be cleared IMMEDIATELY
        // on Deactivate itself, even before Done arrives (catching D-L2).
        let id = comp.im.id().protocol_id();
        comp.event(id, 1, &[]); // deactivate only
        comp.dispatch();
        assert!(
            !comp.app.session.peek_state().prediction,
            "deactivate must clear inline correction from session immediately before Done or debounce"
        );
        comp.send_done_only();

        // Focus switches to Field B inside the debounce window without SurroundingText.
        comp.send_activate_done();
        comp.requests();
        let im_id = comp.im.id().protocol_id();
        let qh = comp.queue.handle();
        comp.app
            .handle_key_event(15, super::wl_keyboard::KeyState::Pressed, &qh); // Tab
        let reqs = comp.requests();
        assert!(
            !reqs.iter().any(|&(id, op)| id == im_id && op == 2),
            "focus switch inside debounce must not delete text on Field B, got reqs={reqs:?}"
        );
    }

    #[test]
    fn v2_order_b_and_bare_done_and_forwarded_keys_and_click() {
        use wayland_client::Proxy;
        let mut comp = V2Compositor::new(vec![keytao_core::PredictionItem {
            text: "格式".into(),
            kind: keytao_core::PredictionKind::Correction,
            replace: Some("格试".into()),
            delete_chars: Some(4),
            commit_text: Some("格式文本".into()),
        }]);
        let im_id = comp.im.id().protocol_id();
        let theme = super::ResolvedImeTheme::default();
        comp.send_activate_done();

        // Helper: commit "格试文本" through the real Wayland commit path and wait for prediction.
        let commit_and_wait = |comp: &mut V2Compositor| {
            let _ = comp.app.session.process_key_result(b'a' as u32, 0);
            let _ = comp.app.session.process_key_result(b'a' as u32, 0);
            let commit = comp.app.session.select_candidate_on_page(0).unwrap();
            assert_eq!(commit.committed.as_deref(), Some("格试文本"));
            comp.app.apply_state_to_input_method(&commit, &theme);
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
            while !comp.app.session.peek_state().prediction {
                let rem = deadline.saturating_duration_since(std::time::Instant::now());
                assert!(!rem.is_zero(), "timed out waiting for correction overlay");
                let _ = comp.arrivals.recv_timeout(rem);
            }
        };

        // 1. PROBE v2_order_b: initial SurroundingText("", 0, 0), commit "格试文本",
        // prediction arrives BEFORE client echoes SurroundingText. The card is shown
        // on the expected snapshot, and accepting succeeds once the matching real echo arrives.
        comp.send_surrounding_done("", 0, 0);
        commit_and_wait(&mut comp);
        {
            let qh = comp.queue.handle();
            comp.app.handle_prediction(&qh);
        }
        assert!(
            comp.app.session.peek_state().prediction,
            "v2_order_b: expected snapshot must keep correction card visible before client echo"
        );
        comp.send_surrounding_done("格试文本", 12, 12);
        comp.requests();
        {
            let qh = comp.queue.handle();
            comp.app
                .handle_key_event(15, super::wl_keyboard::KeyState::Pressed, &qh); // Tab accepts
        }
        let reqs = comp.requests();
        assert!(
            reqs.iter().any(|&(id, op)| id == im_id && op == 2),
            "v2_order_b: Tab must accept correction after matching real echo, got reqs={reqs:?}"
        );

        // 2. PROBE v2_order_a_bare_done: echo before prediction + bare Done must keep card.
        comp.send_surrounding_done("", 0, 0);
        commit_and_wait(&mut comp);
        comp.send_surrounding_done("格试文本", 12, 12);
        comp.send_done_only(); // bare Done without SurroundingText
        {
            let qh = comp.queue.handle();
            comp.app.handle_prediction(&qh);
        }
        assert!(
            comp.app.session.peek_state().prediction,
            "v2_order_a_bare_done: bare Done must not drop surrounding text or kill correction"
        );
        comp.send_done_only();
        assert!(
            comp.app.session.peek_state().prediction,
            "v2_order_a_bare_done: second bare Done must keep active correction"
        );

        // 3. Finding 9 (v2_staged_tab): staging SurroundingText before Done and pressing Tab
        // must forward Tab without deletion AND hide the visible panel.
        comp.app.panel_visible = true;
        comp.app.ime_state = Some(comp.app.session.peek_state());
        comp.app
            .surrounding_text
            .stage("重要内容".into(), 12, 12);
        comp.requests();
        {
            let qh = comp.queue.handle();
            comp.app
                .handle_key_event(15, super::wl_keyboard::KeyState::Pressed, &qh); // Tab
        }
        assert!(!comp.app.session.peek_state().prediction);
        assert!(
            !comp.app.panel_visible,
            "v2_staged_tab: forwarding Tab when last correction goes must hide panel"
        );
        let reqs = comp.requests();
        assert!(
            !reqs.iter().any(|&(id, op)| id == im_id && op == 2),
            "v2_staged_tab must not emit delete_surrounding_text"
        );

        // 4. Forwarded keys (BackSpace, Left, Ctrl+A, Ctrl+Z, Ctrl+V) and click:
        // no correction shown and nothing deleted.
        for (evdev, mods) in [
            (14u32, 0u32),                              // BackSpace
            (105u32, 0u32),                             // Left (when idle/before card)
            (30u32, super::RIME_MOD_CONTROL),           // Ctrl+A
            (44u32, super::RIME_MOD_CONTROL),           // Ctrl+Z
            (47u32, super::RIME_MOD_CONTROL),           // Ctrl+V
        ] {
            comp.app.mods = 0;
            comp.send_surrounding_done("", 0, 0);
            commit_and_wait(&mut comp);
            if evdev == 105 {
                // Drop overlay to simulate Left pressed before card appears; surrounding still valid.
                comp.app.session.clear_inline_corrections();
            } else {
                let qh = comp.queue.handle();
                comp.app.handle_prediction(&qh);
                assert!(comp.app.session.peek_state().prediction);
            }
            comp.app.mods = mods;
            {
                let qh = comp.queue.handle();
                comp.app
                    .handle_key_event(evdev, super::wl_keyboard::KeyState::Pressed, &qh);
            }
            comp.app.mods = 0;
            assert!(
                !comp.app.session.peek_state().prediction,
                "forwarded key evdev={evdev} mods={mods:#x} must end prediction"
            );
            assert!(
                !comp
                    .app
                    .surrounding_text
                    .allows_inline_replacement(Some("格试文本")),
                "forwarded key evdev={evdev} mods={mods:#x} must invalidate surrounding text"
            );
            comp.requests();
            {
                let qh = comp.queue.handle();
                comp.app
                    .handle_key_event(15, super::wl_keyboard::KeyState::Pressed, &qh); // Tab
            }
            let reqs = comp.requests();
            assert!(
                !reqs.iter().any(|&(id, op)| id == im_id && op == 2),
                "no deletion after forwarded key evdev={evdev} mods={mods:#x}"
            );
        }

        // Click (new surrounding text) clears correction and deletes nothing.
        comp.send_surrounding_done("", 0, 0);
        commit_and_wait(&mut comp);
        {
            let qh = comp.queue.handle();
            comp.app.handle_prediction(&qh);
        }
        assert!(comp.app.session.peek_state().prediction);
        comp.send_surrounding_done("别的内容", 12, 12);
        assert!(!comp.app.session.peek_state().prediction);
        comp.requests();
        {
            let qh = comp.queue.handle();
            comp.app
                .handle_key_event(15, super::wl_keyboard::KeyState::Pressed, &qh);
        }
        let reqs = comp.requests();
        assert!(!reqs.iter().any(|&(id, op)| id == im_id && op == 2));
    }

    #[test]
    fn v2_unconfirmed_or_mismatched_echo_never_replaces_until_matching_echo() {
        use wayland_client::Proxy;
        let mut comp = V2Compositor::new(vec![keytao_core::PredictionItem {
            text: "格式".into(),
            kind: keytao_core::PredictionKind::Correction,
            replace: Some("格试".into()),
            delete_chars: Some(4),
            commit_text: Some("格式文本".into()),
        }]);
        let im_id = comp.im.id().protocol_id();
        let theme = super::ResolvedImeTheme::default();
        comp.send_activate_done();

        let commit_and_show_prediction = |comp: &mut V2Compositor| {
            comp.send_surrounding_done("前缀", 6, 6);
            let _ = comp.app.session.process_key_result(b'a' as u32, 0);
            let _ = comp.app.session.process_key_result(b'a' as u32, 0);
            let commit = comp.app.session.select_candidate_on_page(0).unwrap();
            assert_eq!(commit.committed.as_deref(), Some("格试文本"));
            comp.app.apply_state_to_input_method(&commit, &theme);
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
            while !comp.app.session.peek_state().prediction {
                let rem = deadline.saturating_duration_since(std::time::Instant::now());
                assert!(!rem.is_zero(), "timed out waiting for correction overlay");
                let _ = comp.arrivals.recv_timeout(rem);
            }
            let qh = comp.queue.handle();
            comp.app.handle_prediction(&qh);
            assert!(
                comp.app.session.peek_state().prediction,
                "card must be shown on expected snapshot before real echo"
            );
        };

        // 1. No real echo yet -> accepting deletes nothing and inserts nothing.
        commit_and_show_prediction(&mut comp);
        comp.requests();
        {
            let qh = comp.queue.handle();
            comp.app
                .handle_key_event(15, super::wl_keyboard::KeyState::Pressed, &qh);
        }
        let reqs = comp.requests();
        assert!(
            !reqs.iter().any(|&(id, op)| id == im_id && (op == 0 || op == 2)),
            "unconfirmed expected snapshot must delete nothing and insert nothing, got reqs={reqs:?}"
        );

        // 2. Truncated or auto-completed echo -> card is pruned and accepting
        // (via click or direct apply) deletes nothing and inserts nothing.
        for (label, echoed, cursor) in [
            ("truncated", "前缀格试", 12u32),
            ("auto-completed", "前缀格试文本。", 21u32),
        ] {
            commit_and_show_prediction(&mut comp);
            comp.send_surrounding_done(echoed, cursor, cursor);
            assert!(
                !comp.app.session.peek_state().prediction,
                "{label} echo must prune stale correction"
            );
            comp.requests();
            {
                let qh = comp.queue.handle();
                comp.app
                    .handle_panel_click(super::PanelClick::Candidate(0), &qh);
            }
            let mut accept = keytao_core::ImeState::empty();
            accept.delete_before = 4;
            accept.replace_original = Some("格试文本".into());
            accept.committed = Some("格式文本".into());
            comp.app.apply_state_to_input_method(&accept, &theme);
            let reqs = comp.requests();
            assert!(
                !reqs.iter().any(|&(id, op)| id == im_id && (op == 0 || op == 2)),
                "{label} echo must delete nothing and insert nothing, got reqs={reqs:?}"
            );
        }

        // 3. Matching real echo -> accepted (deletes wrong suffix and inserts replacement).
        commit_and_show_prediction(&mut comp);
        comp.send_surrounding_done("前缀格试文本", 18, 18);
        comp.requests();
        {
            let qh = comp.queue.handle();
            comp.app
                .handle_key_event(15, super::wl_keyboard::KeyState::Pressed, &qh);
        }
        let reqs = comp.requests();
        assert!(
            reqs.iter().any(|&(id, op)| id == im_id && op == 2)
                && reqs.iter().any(|&(id, op)| id == im_id && op == 0),
            "matching real echo must delete and commit replacement, got reqs={reqs:?}"
        );
    }

    #[test]
    fn remapped_voice_bar_records_popup_transition_and_moves_on_text_input_rectangle() {
        use wayland_client::Proxy;
        struct LocalReg;
        wayland_client::delegate_noop!(LocalReg: ignore super::wl_registry::WlRegistry);
        let mut comp = V2Compositor::new(Vec::new());
        let reg_q = comp.conn.new_event_queue::<LocalReg>();
        let registry = comp.conn.display().get_registry(&reg_q.handle(), ());
        let qh = comp.queue.handle();
        comp.app.compositor = Some(registry.bind::<super::WlCompositor, _, _>(2, 4, &qh, ()));
        comp.app.shm = Some(registry.bind::<super::WlShm, _, _>(3, 1, &qh, ()));
        let Some(source) = super::load_font() else {
            return;
        };
        comp.app.renderer = super::PanelRenderer::new(source);
        assert!(comp.app.renderer.is_some());

        // Client activates WITHOUT surrounding text (like Foot/Alacritty/Electron).
        comp.send_activate_done();
        let epoch_before = comp.app.voice.field_epoch;

        // 1. Create and hide an old popup (e.g. from an earlier Chinese composition).
        comp.app.create_panel_popup(&qh);
        assert!(comp.app.panel_visible);
        comp.app.hide_panel_popup();
        assert!(!comp.app.panel_visible);
        assert!(comp.app.panel_surface.is_some());

        // 2. Simulate 5 s passing since the old popup hid so its transition expired.
        comp.app
            .voice
            .note_popup_hidden(std::time::Instant::now() - std::time::Duration::from_secs(5));
        assert!(
            comp.app
                .voice
                .last_popup_transition()
                .unwrap()
                .elapsed()
                >= std::time::Duration::from_secs(4)
        );

        // 3. Start dictation and map voice bar through real sync_voice_bar_ui ->
        //    redraw_panel_with_theme -> commit_panel_buffer.
        comp.app.voice.voice_bar = Some(crate::voice::VoiceBarFrame {
            dictation: 1,
            phase: keytao_theme::voice_bar::VoiceBarPhase::Listening,
            text: "测试".into(),
            level: 0.4,
            anim_time: std::time::Duration::from_millis(16),
            opacity: 1.0,
            offset_y: 0.0,
            reduce_motion: true,
        });
        comp.app.sync_voice_bar_ui(true, false, &qh);
        assert!(comp.app.panel_visible);
        assert!(
            comp.app
                .voice
                .last_popup_transition()
                .unwrap()
                .elapsed()
                < std::time::Duration::from_millis(200),
            "remapping an existing popup surface must refresh last_popup_transition"
        );

        // 4. Compositor sends deactivate+done then activate+done with NO surrounding text.
        //    Because commit_panel_buffer refreshed last_popup_transition, dictation MUST go on!
        let im_id = comp.im.id().protocol_id();
        comp.event(im_id, 1, &[]); // deactivate
        comp.event(im_id, 5, &[]); // done
        comp.dispatch();
        comp.send_activate_done();
        assert_eq!(
            comp.app.voice.field_epoch, epoch_before,
            "own voice bar remap must not cancel dictation on deactivate/activate without surrounding text"
        );
        assert!(comp.app.voice.voice_bar.is_some());

        // 5. TextInputRectangle while voice bar is visible re-commits the popup surface
        //    so the compositor repositions the bar.
        let surface_id = comp.app.panel_surface.as_ref().unwrap().id().protocol_id();
        let popup_id = comp.app.panel_popup.as_ref().unwrap().id().protocol_id();
        comp.app.panel_buffers.release_all();
        comp.requests();
        comp.event(popup_id, 0, &[120, 240, 2, 20]); // TextInputRectangle
        comp.dispatch();
        let reqs = comp.requests();
        // wl_surface.commit is opcode 6.
        assert!(
            reqs.iter().any(|&(id, op)| id == surface_id && op == 6),
            "TextInputRectangle must re-commit the popup surface when voice bar is shown, got {reqs:?}"
        );
    }

    #[test]
    fn voice_shortcut_gate_follows_helper_on_activation_and_preserves_open_composition() {
        use wayland_client::Proxy;
        crate::reload_bus::set_engine_enabled(true);
        let guard = crate::voice::install_test_global_voice(None, None);
        let mut comp = V2Compositor::new(Vec::new());

        comp.send_activate_done();
        assert!(!comp.app.session.voice_available());
        assert!(comp.app.session.state().voice_shortcut.is_none());

        // Open a composition with 'a' (evdev 30), then press Ctrl+Alt+R (evdev 19).
        let qh = comp.queue.handle();
        comp.app
            .handle_key_event(30, super::wl_keyboard::KeyState::Pressed, &qh);
        assert!(!comp.app.session.peek_state().preedit.is_empty());

        comp.app.mods = keytao_core::RIME_MOD_CONTROL | keytao_core::RIME_MOD_ALT;
        comp.app
            .handle_key_event(19, super::wl_keyboard::KeyState::Pressed, &qh);
        comp.app.mods = 0;

        assert!(!crate::voice::global().is_active_for(comp.app.field_id()));
        assert!(comp.app.voice.voice_bar.is_none());
        assert!(
            !comp.app.session.peek_state().preedit.is_empty(),
            "helper-missing Ctrl+Alt+R must not commit open composition for voice"
        );

        // Helper installed -> next activation turns voice gate on.
        guard.set_resolvers(
            Some(keytao_voice::HelperSpec {
                program: std::path::PathBuf::from("/usr/bin/true"),
                args: Vec::new(),
                mic: true,
            }),
            None,
        );
        let im_id = comp.im.id().protocol_id();
        comp.event(im_id, 1, &[]); // deactivate
        comp.event(im_id, 5, &[]); // done
        comp.dispatch();
        comp.send_activate_done();
        assert!(comp.app.session.voice_available());
        assert!(comp.app.session.state().voice_shortcut.is_some());

        // Helper removed -> next activation turns voice gate off again.
        guard.set_resolvers(None, None);
        comp.event(im_id, 1, &[]);
        comp.event(im_id, 5, &[]);
        comp.dispatch();
        comp.send_activate_done();
        assert!(!comp.app.session.voice_available());
        assert!(comp.app.session.state().voice_shortcut.is_none());
    }
}
