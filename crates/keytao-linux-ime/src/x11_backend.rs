//! X11 backend: XIM server (@server=keytao) + XCB candidate overlay window.
//!
//! Set XMODIFIERS=@im=keytao in your session before launching apps.
//! The server registers under the name "keytao"; XIM clients that respect
//! XMODIFIERS will connect automatically.

use std::{num::NonZeroU16, os::fd::AsRawFd, sync::Arc, time::Instant};

use keytao_core::{key_policy, runtime_log, ImeState, RIME_RELEASE_MASK};
use x11rb::{
    connection::Connection as _,
    properties::WmHints,
    protocol::{
        xproto::{
            AtomEnum, ChangeWindowAttributesAux, ConfigureWindowAux, ConnectionExt as _,
            CreateWindowAux, EventMask, Gcontext, ImageFormat, PropMode, Window, WindowClass,
        },
        Event,
    },
    wrapper::ConnectionExt as _,
    xcb_ffi::XCBConnection,
};
use xim::{
    x11rb::X11rbServer, InputContext, InputStyle, Server, ServerError, ServerHandler,
    UserInputContext, XimConnections,
};

use crate::{
    engine::{inline_preedit, shift_key_modifiers, ControlAltTap, CoreEngine, ImeSession},
    ibus_shared::is_shift_key,
    panel::{
        apply_x11_panel_shape, apply_x11_voice_shape, load_font, place_x11_voice_bar,
        query_x11_shape_opcode, state_prefers_above_anchor, x11_available_panel_body_height,
        x11_monitor_rect_for_point, x11_panel_position_with_options, x11_panel_visual,
        CardEntrance, MonitorRect, PanelPointerState, PanelRenderer, RenderedPanel,
        IDLE_CACHE_TRIM_DELAY,
    },
    panel_hit::{PanelClick, PanelHitAreas, PanelRect},
    reload_bus,
    voice::{self, BackendKind, FieldId, KeyIntercept},
    voice_wiring::{
        self,
        BackendVoiceGuard, CachedMonitorRect, VoiceController, X11SetIcValuesAction, X11VoiceHost,
        X11VoiceState, X11WindowWatchState,
    },
};

/// X11 core protocol event numbers.
const X_KEY_PRESS: u8 = 2;
const X_KEY_RELEASE: u8 = 3;
/// `XNFilterEvents` mask bits: `KeyPressMask | KeyReleaseMask`.  Rime's
/// `ascii_composer` needs the release to see a solo `Shift`.
const XIM_FILTER_KEY_EVENTS: u32 = 1 | 2;
/// Gap between the caret and the top of the candidate window, in pixels.
const PANEL_CARET_GAP: i32 = 4;
/// X11 core pointer button 1 (primary).
const X_BUTTON_PRIMARY: u8 = 1;

fn commit_text(server: &mut MyServer, ic: &InputContext, text: &str) -> Result<(), ServerError> {
    tracing::debug!("XIM commit text: {} chars", text.chars().count());
    tracing::trace!("XIM commit text: {text:?}");
    server.commit(ic, text)
}

/// Pick a keysym out of a `GetKeyboardMapping` reply.
///
/// X11 pads the unused levels of a group with `NoSymbol`, and the core protocol
/// says such a group behaves as if the missing entry repeated the first one.
/// Modifier keys are the common case: `Shift_L` has no shifted level, so a
/// `Shift` release — which carries `ShiftMask` in `state` — would otherwise
/// resolve to `NoSymbol` and never reach librime's `ascii_composer`.
fn keysym_at_level(
    keysyms: &[u32],
    min_keycode: u8,
    keysyms_per_keycode: u8,
    keycode: u8,
    shift: bool,
) -> u32 {
    keysym_at_level_with_numlock(keysyms, min_keycode, keysyms_per_keycode, keycode, shift, false)
}

fn is_keypad_numeric_keysym(sym: u32) -> bool {
    sym == key_policy::XK_KP_DECIMAL || (0xffb0..=0xffb9).contains(&sym)
}

fn keysym_at_level_with_numlock(
    keysyms: &[u32],
    min_keycode: u8,
    keysyms_per_keycode: u8,
    keycode: u8,
    shift: bool,
    numlock: bool,
) -> u32 {
    let kc = keycode as usize;
    let min = min_keycode as usize;
    let per = keysyms_per_keycode as usize;
    if kc < min || per == 0 {
        return 0;
    }
    let base = (kc - min) * per;
    let unshifted = keysyms.get(base).copied().unwrap_or(0);
    if per < 2 {
        return unshifted;
    }
    let level1 = keysyms.get(base + 1).copied().unwrap_or(0);
    if numlock && is_keypad_numeric_keysym(level1) {
        return if shift { unshifted } else { level1 };
    }
    if !shift {
        return unshifted;
    }
    match level1 {
        0 => unshifted,
        shifted => shifted,
    }
}

/// Whether the client draws the preedit itself.
///
/// Only on-the-spot (`PREEDIT_CALLBACKS`) clients do.  Over-the-spot
/// (`PREEDIT_POSITION`) clients only report the caret through
/// `XNSpotLocation`; the input method still draws the preedit in its own
/// window, so `preedit_draw` must not be sent to them.
fn client_supports_preedit(ic: &InputContext) -> bool {
    ic.input_style().contains(InputStyle::PREEDIT_CALLBACKS)
}

fn draw_client_preedit(
    server: &mut MyServer,
    ic: &mut InputContext,
    text: &str,
) -> Result<(), ServerError> {
    if client_supports_preedit(ic) {
        server.preedit_draw(ic, text)?;
    }
    Ok(())
}

// ── IC per-context data ───────────────────────────────────────────────────────

// Spot location is stored directly on InputContext by xim (via preedit_spot()).
struct IcData {
    seq: u64,
    session: ImeSession,
    control_alt_tap: ControlAltTap,
    swallowed_ai_keys: crate::ai_actions::SwallowedAiKeys,
    /// Last state drawn for this context, so a spot update can move the panel
    /// without waiting for the next key.
    last_state: Option<ImeState>,
    /// Reload generation `last_state` was produced under.  A spot update must
    /// not repaint candidates that a librime reload has already invalidated.
    state_epoch: u64,
}

/// The input context whose candidates or voice bar are shown, so a click or
/// timer outside an XIM callback can still reach its session and client.
#[derive(Clone)]
struct PanelOwner {
    seq: u64,
    session: ImeSession,
    client_win: u32,
    focus_win: u32,
    spot: (i16, i16),
    input_method_id: NonZeroU16,
    input_context_id: NonZeroU16,
}

fn ic_focus_win(ic: &InputContext) -> u32 {
    ic.app_focus_win()
        .or_else(|| ic.app_win())
        .map(|window| window.get())
        .unwrap_or_else(|| ic.client_win())
}

fn ic_field_id(user_ic: &UserInputContext<IcData>) -> FieldId {
    FieldId::X11 {
        client_win: user_ic.ic.client_win(),
        focus_win: ic_focus_win(&user_ic.ic),
        im_id: user_ic.ic.input_method_id().get(),
        ic_id: user_ic.ic.input_context_id().get(),
        seq: user_ic.user_data.seq,
    }
}

impl PanelOwner {
    fn field_id(&self) -> FieldId {
        FieldId::X11 {
            client_win: self.client_win,
            focus_win: self.focus_win,
            im_id: self.input_method_id.get(),
            ic_id: self.input_context_id.get(),
            seq: self.seq,
        }
    }

    fn is(&self, ic: &InputContext) -> bool {
        self.client_win == ic.client_win()
            && self.input_method_id == ic.input_method_id()
            && self.input_context_id == ic.input_context_id()
    }

    /// An `InputContext` addressing the same client IC.  Only `commit` is sent
    /// through it; `preedit_draw` is never needed because PREEDIT_CALLBACKS is
    /// not offered (see `client_supports_preedit`).
    fn input_context(&self) -> InputContext {
        InputContext::new(
            self.client_win,
            self.input_method_id,
            self.input_context_id,
            String::new(),
        )
    }
}

// ── Main handler type ─────────────────────────────────────────────────────────

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum PredictionUpdateAction {
    Redraw,
    Hide,
    None,
}

fn should_hide_panel_on_bypass(before_state: &ImeState) -> bool {
    before_state.preedit.is_empty()
        && (before_state.candidates.is_empty() || before_state.is_unfocused_habit_prediction())
}

fn prediction_update_action(state: &ImeState, panel_visible: bool) -> PredictionUpdateAction {
    let mut sanitized = state.clone();
    crate::surrounding::strip_unverified_corrections(
        &mut sanitized,
        &crate::surrounding::SurroundingText::default(),
    );
    if sanitized.prediction || sanitized.cloud_start.is_some() || sanitized.prediction_loading {
        PredictionUpdateAction::Redraw
    } else if panel_visible {
        if sanitized.preedit.is_empty() && sanitized.candidates.is_empty() {
            PredictionUpdateAction::Hide
        } else {
            PredictionUpdateAction::Redraw
        }
    } else {
        PredictionUpdateAction::None
    }
}

/// Convert XIM baseline anchor `(x, y)` into top-left caret origin `(x, y - line_height)`
/// so placing a panel or correction above clears the entire text line.
fn xim_caret_rect(anchor: (i32, i32), line_height: i32) -> ((i32, i32), i32) {
    let h = line_height.max(1);
    ((anchor.0, anchor.1 - h), h)
}

type MyServer = X11rbServer<Arc<XCBConnection>>;

struct KeyTaoHandler {
    engine: CoreEngine,
    deployment: crate::engine::DeploymentHint,
    deployment_text: Option<&'static str>,
    deployment_input_state: Option<ImeState>,
    renderer: Option<PanelRenderer>,
    conn: Arc<XCBConnection>,
    root: Window,
    panel_win: Window,
    panel_pixmap: Option<(u32, u32, u32)>,
    last_panel_geom: Option<(i32, i32, u32, u32)>,
    last_panel_shape: Vec<PanelRect>,
    idle_trim_until: Option<Instant>,
    panel_depth: u8,
    panel_visual: u32,
    panel_colormap: u32,
    supports_alpha: bool,
    shape_opcode: Option<u8>,
    gc: Gcontext,
    panel_visible: bool,
    voice_win: Option<Window>,
    voice_gc: Option<Gcontext>,
    voice_visible: bool,
    focused_ic: Option<PanelOwner>,
    voice_owner: Option<PanelOwner>,
    voice_buttons: Vec<(PanelRect, keytao_theme::voice_bar::VoiceBarButtonAction)>,
    voice_pressed: Option<keytao_theme::voice_bar::VoiceBarButtonAction>,
    voice_dictation: u64,
    voice: X11VoiceState,
    menu_voice_gate: voice_wiring::MenuVoiceGate,
    voice_watches: X11WindowWatchState,
    next_ic_seq: u64,
    voice_last_body_size: (f32, f32),
    voice_last_inset: i32,
    voice_last_offset_y: f32,
    // Keycode → keysym table fetched from the X11 server at init time.
    // Layout: flat array, each keycode has `keysyms_per_keycode` slots.
    // keysym index 0 = unshifted, 1 = shifted.
    keycode_map: Vec<u32>,
    min_keycode: u8,
    keysyms_per_keycode: u8,
    screen_width: i32,
    screen_height: i32,
    ascii_mode: bool,
    mode_hint_until: Option<Instant>,
    /// Root coordinates the panel was last anchored at, used to place the mode
    /// hint when there is no composition to derive a spot from.
    last_anchor: (i32, i32),
    last_line_height: i32,
    /// Bumped on every librime reload, so per-context state drawn from the
    /// previous dictionaries can be recognised and dropped.
    reload_epoch: u64,
    /// Where the candidates on screen were drawn; empty unless candidates are.
    panel_hit_areas: PanelHitAreas,
    panel_words: Vec<String>,
    word_menu: Option<crate::engine::WordMenu>,
    panel_owner: Option<PanelOwner>,
    pointer: PanelPointerState,
    card_entrance: CardEntrance,
    last_drawn_state: Option<ImeState>,
    /// State a panel click produced, owed to that IC's `last_state` so a spot
    /// update does not bring back the candidates the click replaced.
    clicked_state: Option<ImeState>,
}

impl KeyTaoHandler {
    fn new(engine: CoreEngine, conn: Arc<XCBConnection>, screen_num: usize) -> Self {
        let setup = conn.setup();
        let screen = &setup.roots[screen_num];
        let root = screen.root;
        let (depth, visual, colormap, supports_alpha) =
            x11_panel_visual(conn.as_ref(), screen, screen_num);
        let shape_opcode = query_x11_shape_opcode(conn.as_ref());
        let renderer =
            load_font().and_then(|source| PanelRenderer::new_x11(source, supports_alpha));
        let screen_width = screen.width_in_pixels as i32;
        let screen_height = screen.height_in_pixels as i32;

        let panel_win = conn.generate_id().expect("gen panel window id");
        conn.create_window(
            depth,
            panel_win,
            root,
            0,
            0,
            300,
            46,
            0,
            WindowClass::INPUT_OUTPUT,
            visual,
            &CreateWindowAux::new()
                .override_redirect(1)
                .background_pixel(0)
                .border_pixel(0)
                .colormap(colormap)
                .event_mask(
                    EventMask::EXPOSURE
                        | EventMask::BUTTON_PRESS
                        | EventMask::BUTTON_RELEASE
                        | EventMask::POINTER_MOTION
                        | EventMask::LEAVE_WINDOW,
                ),
        )
        .expect("create panel window");
        // Never accept keyboard focus: clicking a candidate must leave the
        // client focused.  Override-redirect already keeps WMs away; the hint
        // covers the rest.
        WmHints {
            input: Some(false),
            ..WmHints::new()
        }
        .set(conn.as_ref(), panel_win)
        .ok();

        let class = b"keytao-candidate\0keytao-candidate\0";
        conn.change_property8(
            PropMode::REPLACE,
            panel_win,
            AtomEnum::WM_CLASS,
            AtomEnum::STRING,
            class,
        )
        .ok();

        let gc = conn.generate_id().expect("gen gc");
        conn.create_gc(gc, panel_win, &Default::default()).ok();
        conn.flush().ok();

        // Fetch keycode→keysym mapping from the X11 server.
        // This lets us convert raw XIM keycodes to keysyms without needing XKB.
        let setup = conn.setup();
        let min_keycode = setup.min_keycode;
        let max_keycode = setup.max_keycode;
        let count = (max_keycode - min_keycode) as u8 + 1;

        let (keycode_map, keysyms_per_keycode) = conn
            .get_keyboard_mapping(min_keycode, count)
            .ok()
            .and_then(|cookie| cookie.reply().ok())
            .map(|reply| {
                let kpk = reply.keysyms_per_keycode;
                let syms: Vec<u32> = reply.keysyms.iter().map(|&s| s).collect();
                (syms, kpk)
            })
            .unwrap_or_else(|| {
                tracing::warn!("GetKeyboardMapping failed; keysym lookup disabled");
                (Vec::new(), 1)
            });

        let last_line_height = renderer
            .as_ref()
            .map_or(24, PanelRenderer::fallback_line_height);
        Self {
            engine,
            deployment: crate::engine::DeploymentHint::default(),
            deployment_text: None,
            deployment_input_state: None,
            renderer,
            conn,
            root,
            panel_win,
            panel_pixmap: None,
            last_panel_geom: None,
            last_panel_shape: Vec::new(),
            idle_trim_until: None,
            panel_depth: depth,
            panel_visual: visual,
            panel_colormap: colormap,
            supports_alpha,
            shape_opcode,
            gc,
            panel_visible: false,
            voice_win: None,
            voice_gc: None,
            voice_visible: false,
            focused_ic: None,
            voice_owner: None,
            voice_buttons: Vec::new(),
            voice_pressed: None,
            voice_dictation: 0,
            voice: X11VoiceState::default(),
            menu_voice_gate: voice_wiring::MenuVoiceGate::default(),
            voice_watches: X11WindowWatchState::default(),
            next_ic_seq: 1,
            voice_last_body_size: (0.0, 0.0),
            voice_last_inset: 0,
            voice_last_offset_y: 0.0,
            keycode_map,
            min_keycode,
            keysyms_per_keycode,
            screen_width,
            screen_height,
            ascii_mode: false,
            mode_hint_until: None,
            last_anchor: (0, 0),
            last_line_height,
            reload_epoch: 0,
            panel_hit_areas: PanelHitAreas::default(),
            panel_words: Vec::new(),
            word_menu: None,
            panel_owner: None,
            pointer: PanelPointerState::default(),
            card_entrance: CardEntrance::default(),
            last_drawn_state: None,
            clicked_state: None,
        }
    }

    fn handle_prediction(&mut self) {
        if !reload_bus::engine_enabled() {
            return;
        }
        let Some(owner) = &self.panel_owner else {
            return;
        };
        // XIM has no surrounding text and cannot delete committed text;
        // clear any inline corrections from the session while preserving
        // pure additive suggestions.
        owner.session.clear_inline_corrections();
        let mut state = owner.session.peek_state();
        crate::surrounding::strip_unverified_corrections(
            &mut state,
            &crate::surrounding::SurroundingText::default(),
        );
        match prediction_update_action(&state, self.panel_visible) {
            PredictionUpdateAction::Redraw => self.draw_composition(&state),
            PredictionUpdateAction::Hide => self.hide_panel(),
            PredictionUpdateAction::None => {}
        }
    }

    fn tick_prediction_animation(&mut self) {
        if !self.panel_visible {
            return;
        }
        if self.card_entrance.is_active() {
            if let Some(state) = self.last_drawn_state.clone() {
                self.draw_candidates(&state);
                return;
            }
        }
        let Some(owner) = &self.panel_owner else {
            return;
        };
        let state = owner.session.peek_state();
        if state.prediction_loading {
            // Preserve in-progress pointer hover/press across 50 ms loading ticks.
            self.draw_candidates(&state);
        }
    }

    fn is_prediction_loading(&self) -> bool {
        self.panel_visible
            && self
                .panel_owner
                .as_ref()
                .is_some_and(|owner| owner.session.peek_state().prediction_loading)
    }

    /// Drop the candidate window a librime reload just invalidated.
    ///
    /// The per-context sessions rebuild themselves lazily through the runtime
    /// generation, but the pixels on screen and the `last_state` each context
    /// keeps for spot updates come from the dictionaries that were replaced.
    fn handle_reload(&mut self) {
        tracing::info!("XIM: hiding candidates after librime reload");
        self.reload_epoch = self.reload_epoch.wrapping_add(1);
        self.panel_owner = None;
        self.deployment.reset();
        self.hide_panel();
        self.deployment_text = None;
        self.deployment_input_state = None;
        if !reload_bus::engine_enabled() {
            voice::global().on_daemon_disabled();
            self.hide_voice_bar();
            self.clear_voice_owner();
            self.voice.owner_field = None;
            self.voice.voice_poll_ms = -1;
        }
    }

    /// Where the candidate window belongs, in root coordinates.
    ///
    /// Over-the-spot clients keep `XNSpotLocation` on the caret, so the spot is
    /// exact.  Root-window clients never set it and the spot stays at the
    /// window origin, which is the best anchor XIM offers for them.
    fn anchor_point(&self, user_ic: &UserInputContext<IcData>) -> (i32, i32) {
        let spot = user_ic.ic.preedit_spot();
        self.try_anchor_point(ic_focus_win(&user_ic.ic), (spot.x, spot.y))
            .unwrap_or((spot.x as i32, spot.y as i32))
    }

    fn try_anchor_point(&self, focus_win: u32, spot: (i16, i16)) -> Option<(i32, i32)> {
        if focus_win == 0 {
            return None;
        }
        self.conn
            .translate_coordinates(focus_win, self.root, spot.0, spot.1)
            .ok()?
            .reply()
            .ok()
            .map(|reply| (reply.dst_x as i32, reply.dst_y as i32))
    }

    fn free_panel_pixmap(&mut self) {
        if let Some((pixmap, _, _)) = self.panel_pixmap.take() {
            let _ = self.conn.change_window_attributes(
                self.panel_win,
                &ChangeWindowAttributesAux::new().background_pixel(0),
            );
            let _ = self.conn.free_pixmap(pixmap);
        }
        self.last_panel_geom = None;
        self.last_panel_shape.clear();
    }

    fn maybe_trim_idle_caches(&mut self) {
        if self
            .idle_trim_until
            .is_some_and(|deadline| Instant::now() >= deadline)
        {
            self.idle_trim_until = None;
            if !self.panel_visible && !self.voice_visible {
                self.free_panel_pixmap();
                if let Some(renderer) = self.renderer.as_mut() {
                    renderer.trim_idle_caches();
                }
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn draw_panel(
        &mut self,
        pixels: &[u8],
        w: u32,
        h: u32,
        anchor: (i32, i32),
        centered: bool,
        inset: i32,
        native_offset_x: i32,
        prefer_above: bool,
        box_rects: &[PanelRect],
        monitor_hint: Option<MonitorRect>,
        dirty_rect: Option<(u32, u32, u32, u32)>,
    ) {
        if w == 0 || h == 0 || pixels.is_empty() {
            self.hide_panel();
            return;
        }
        self.idle_trim_until = None;
        let margin = self
            .renderer
            .as_ref()
            .map_or(0, PanelRenderer::screen_margin);
        if let Some(renderer) = self.renderer.as_ref() {
            self.last_line_height = renderer.fallback_line_height();
        }
        let monitor = monitor_hint.unwrap_or_else(|| {
            x11_monitor_rect_for_point(
                self.conn.as_ref(),
                self.root,
                anchor,
                (self.screen_width, self.screen_height),
            )
        });
        let anchor_x = if centered {
            anchor.0 - (w as i32 - inset * 2) / 2
        } else {
            anchor.0
        };
        let (caret_origin, caret_height) =
            xim_caret_rect((anchor_x, anchor.1), self.last_line_height);
        let (x, y) = x11_panel_position_with_options(
            caret_origin,
            caret_height,
            (w, h),
            inset,
            if centered { 0 } else { native_offset_x },
            prefer_above,
            monitor,
            margin,
            PANEL_CARET_GAP,
        );

        // Atomically upload into an off-screen Pixmap and bind it as
        // background_pixmap before configure_window / map_window so X11 never
        // exposes stale pixels at the new window size.
        let geom = (x, y, w, h);
        let size_changed = self.panel_pixmap.map(|(_, pw, ph)| (pw, ph)) != Some((w, h));
        let unchanged_pixels =
            self.panel_visible && !size_changed && dirty_rect == Some((0, 0, 0, 0));
        let geom_changed = self.last_panel_geom != Some(geom);
        let shape_changed = size_changed || self.last_panel_shape != box_rects;
        if unchanged_pixels && !geom_changed && !shape_changed {
            return;
        }

        let mut old_pixmap = None;
        let pixmap = if size_changed {
            let Ok(new_pm) = self.conn.generate_id() else {
                return;
            };
            if self
                .conn
                .create_pixmap(self.panel_depth, new_pm, self.panel_win, w as u16, h as u16)
                .is_err()
            {
                return;
            }
            old_pixmap = self.panel_pixmap.replace((new_pm, w, h)).map(|(id, _, _)| id);
            new_pm
        } else {
            self.panel_pixmap.unwrap().0
        };

        if !unchanged_pixels {
            if let Some((dx, dy, dw, dh)) =
                dirty_rect.filter(|_| !size_changed && self.panel_visible)
            {
                if dw > 0 && dh > 0 && dx + dw <= w && dy + dh <= h {
                    let stride = w as usize * 4;
                    let row_bytes = dw as usize * 4;
                    let mut sub = Vec::with_capacity(row_bytes * dh as usize);
                    for row in dy..(dy + dh) {
                        let start = row as usize * stride + dx as usize * 4;
                        sub.extend_from_slice(&pixels[start..start + row_bytes]);
                    }
                    self.conn
                        .put_image(
                            ImageFormat::Z_PIXMAP,
                            pixmap,
                            self.gc,
                            dw as u16,
                            dh as u16,
                            dx as i16,
                            dy as i16,
                            0,
                            self.panel_depth,
                            &sub,
                        )
                        .ok();
                }
            } else {
                self.conn
                    .put_image(
                        ImageFormat::Z_PIXMAP,
                        pixmap,
                        self.gc,
                        w as u16,
                        h as u16,
                        0,
                        0,
                        0,
                        self.panel_depth,
                        pixels,
                    )
                    .ok();
            }
        }

        if size_changed || !self.panel_visible {
            self.conn
                .change_window_attributes(
                    self.panel_win,
                    &ChangeWindowAttributesAux::new().background_pixmap(pixmap),
                )
                .ok();
        }
        if geom_changed {
            self.conn
                .configure_window(
                    self.panel_win,
                    &ConfigureWindowAux::new().x(x).y(y).width(w).height(h),
                )
                .ok();
            self.last_panel_geom = Some(geom);
        }
        if shape_changed {
            apply_x11_panel_shape(
                self.conn.as_ref(),
                self.shape_opcode,
                self.panel_win,
                self.supports_alpha,
                box_rects,
                (w, h),
            );
            self.last_panel_shape = box_rects.to_vec();
        }

        if !self.panel_visible {
            self.conn.map_window(self.panel_win).ok();
            self.panel_visible = true;
        } else if !unchanged_pixels {
            let (cx, cy, cw, ch) = match dirty_rect.filter(|_| !size_changed) {
                Some((dx, dy, dw, dh)) if dw > 0 && dh > 0 => {
                    (dx as i16, dy as i16, dw as u16, dh as u16)
                }
                _ => (0, 0, w as u16, h as u16),
            };
            self.conn
                .clear_area(false, self.panel_win, cx, cy, cw, ch)
                .ok();
        }

        if let Some(old) = old_pixmap {
            self.conn.free_pixmap(old).ok();
        }
        self.conn.flush().ok();
    }

    /// Resolve an X11 keycode to a keysym at the requested Shift level.
    ///
    /// X11 pads unused levels of a group with `NoSymbol`, and the core protocol
    /// says such a group behaves as if the missing entry repeated the first
    /// one.  Modifier keys are the common case: `Shift_L` has no shifted level,
    /// so a `Shift` release — which carries `ShiftMask` in `state` — would
    /// otherwise resolve to `NoSymbol` and never reach `ascii_composer`.
    fn keysym_for(&self, keycode: u8, shift: bool) -> u32 {
        if self.keycode_map.is_empty() {
            // Fallback: broken, but better than crashing.
            return keycode as u32;
        }
        keysym_at_level(
            &self.keycode_map,
            self.min_keycode,
            self.keysyms_per_keycode,
            keycode,
            shift,
        )
    }

    fn mode_hint_active(&self) -> bool {
        self.mode_hint_until
            .is_some_and(|deadline| Instant::now() < deadline)
    }

    fn show_panel(&mut self, user_ic: &UserInputContext<IcData>, state: &ImeState) {
        self.last_anchor = self.anchor_point(user_ic);
        if self.deployment_text.is_some() {
            self.deployment_input_state = Some(state.clone());
        }
        if !self.panel_owner.as_ref().is_some_and(|o| o.is(&user_ic.ic)) {
            self.panel_owner = Some(Self::owner_for_ic(user_ic));
        }
        if let Some(text) = keytao_core::DeploymentState::visible_hint(
            self.deployment_text,
            !state.candidates.is_empty(),
        ) {
            self.show_deployment_hint(text);
            return;
        }
        if let Some(hint) = state.switch_hint.as_deref() {
            self.show_mode_hint(state.is_english_mode(), Some(hint));
            return;
        }
        // Under both offered styles the preedit lives in this window, so a
        // composition without candidates still has to be visible.
        if state.preedit.is_empty() && state.candidates.is_empty() && !state.prediction_loading {
            if !self.mode_hint_active() {
                self.hide_panel();
            }
            return;
        }
        self.draw_composition(state);
    }

    /// Draw a composition at the last anchor.
    fn draw_composition(&mut self, state: &ImeState) {
        let mut sanitized = state.clone();
        crate::surrounding::strip_unverified_corrections(
            &mut sanitized,
            &crate::surrounding::SurroundingText::default(),
        );
        let state = &sanitized;
        if state.preedit.is_empty() && state.candidates.is_empty() && !state.prediction_loading {
            self.hide_panel();
            return;
        }
        self.word_menu = None;
        self.pointer.clear();
        self.panel_words = state
            .candidates
            .iter()
            .map(|item| item.text.clone())
            .collect();
        self.draw_candidates(state);
    }

    fn redraw_for_pointer(&mut self) {
        if !self.panel_visible {
            return;
        }
        let Some(state) = self.last_drawn_state.clone() else {
            return;
        };
        self.draw_candidates(&state);
    }

    fn draw_candidates(&mut self, state: &ImeState) {
        let Some(renderer) = &mut self.renderer else {
            return;
        };
        self.last_drawn_state = Some(state.clone());
        // XIM clients cannot embed preedit, so keep it visible without candidates.
        let mut preedit_only;
        let state = if renderer.hide_candidate_panel() && !state.is_package_switcher() {
            preedit_only = state.clone();
            let (text, cursor) = inline_preedit(state, true);
            preedit_only.preedit = text.to_owned();
            preedit_only.cursor = cursor;
            preedit_only.candidates.clear();
            preedit_only.page = 0;
            preedit_only.is_last_page = true;
            &preedit_only
        } else {
            state
        };
        let anchor = self.last_anchor;
        let monitor = x11_monitor_rect_for_point(
            self.conn.as_ref(),
            self.root,
            anchor,
            (self.screen_width, self.screen_height),
        );
        let line_height = renderer.fallback_line_height();
        self.last_line_height = line_height;
        let (caret_origin, caret_height) = xim_caret_rect(anchor, line_height);
        let available_body_height = x11_available_panel_body_height(
            caret_origin.1,
            caret_origin.1 + caret_height,
            monitor,
            PANEL_CARET_GAP,
            renderer.panel_shadow_inset(),
            renderer.screen_margin(),
        );
        let now = Instant::now();
        let entrance = if self.supports_alpha {
            self.card_entrance.update(state, true, true, now);
            self.card_entrance.sample(renderer.scale(), now)
        } else {
            self.card_entrance.clear();
            None
        };
        let RenderedPanel {
            pixels,
            width: w,
            height: h,
            hit_areas,
            box_rects,
            shadow_inset: inset,
            native_offset_x,
            dirty_rect,
        } = renderer.render_panel_with_pointer(
            state,
            monitor.width as f32,
            Some(available_body_height),
            self.pointer,
            entrance,
        );
        self.panel_hit_areas = hit_areas;
        // The panel now holds a composition, so the hint deadline must not be
        // allowed to unmap it later on.
        self.mode_hint_until = None;
        self.draw_panel(
            &pixels,
            w,
            h,
            anchor,
            false,
            inset,
            native_offset_x,
            state_prefers_above_anchor(state),
            &box_rects,
            Some(monitor),
            dirty_rect,
        );
    }

    fn handle_panel_motion(&mut self, x: i16, y: i16) {
        let click = self.panel_hit_areas.click_at(x as f64, y as f64);
        if self.pointer.set_hover(click) {
            self.redraw_for_pointer();
        }
    }

    fn handle_panel_leave(&mut self) {
        if self.pointer.leave() {
            self.redraw_for_pointer();
        }
    }

    /// Primary-button press/release on the panel window, in window pixels.
    /// Selection happens on release over the candidate that was pressed.
    fn handle_panel_button(&mut self, server: &mut MyServer, pressed: bool, x: i16, y: i16) {
        let click = self.panel_hit_areas.click_at(x as f64, y as f64);
        if pressed {
            if self.pointer.press(click) {
                self.redraw_for_pointer();
            }
            return;
        }
        let (confirmed, changed) = self.pointer.release(click);
        let Some(click) = confirmed else {
            if changed {
                self.redraw_for_pointer();
            }
            return;
        };
        let Some(owner) = &self.panel_owner else {
            return;
        };
        if let Some(menu) = self.word_menu.take() {
            if let PanelClick::Candidate(index) = click {
                menu.choose(index);
            }
            self.draw_composition(&owner.session.peek_state());
            return;
        }
        if owner.session.clear_inline_corrections() {
            let current = owner.session.peek_state();
            if current.preedit.is_empty() && current.candidates.is_empty() {
                self.hide_panel();
            } else {
                self.draw_composition(&current);
            }
            return;
        }
        let state = match click {
            PanelClick::Candidate(index) => owner.session.select_candidate_on_page(index),
            PanelClick::PreviousPage => owner.session.change_page(true),
            PanelClick::NextPage => owner.session.change_page(false),
        };
        let Some(state) = state else { return };
        let ic = owner.input_context();
        self.update_ascii_mode(state.is_english_mode());
        if state.delete_before > 0 {
            tracing::debug!("XIM inline correction skipped: protocol has no surrounding text");
        } else if let Some(text) = &state.committed {
            if let Err(e) = commit_text(server, &ic, text) {
                tracing::warn!("XIM commit after panel click failed: {e}");
            }
        }
        if state.preedit.is_empty() && state.candidates.is_empty() {
            self.hide_panel();
        } else {
            self.draw_composition(&state);
        }
        self.clicked_state = Some(state);
    }

    fn show_word_menu(&mut self, x: i16, y: i16) {
        self.pointer.clear();
        let Some(owner) = &self.panel_owner else {
            return;
        };
        if self.word_menu.take().is_some() {
            self.draw_composition(&owner.session.peek_state());
            return;
        }
        let Some(PanelClick::Candidate(index)) = self.panel_hit_areas.click_at(x.into(), y.into())
        else {
            return;
        };
        let Some(menu) = self
            .panel_words
            .get(index)
            .and_then(|word| crate::engine::WordMenu::capture(&owner.session, index, word))
        else {
            return;
        };
        self.draw_candidates(&menu.display());
        self.word_menu = Some(menu);
    }

    fn show_mode_hint(&mut self, ascii_mode: bool, switch_hint: Option<&str>) {
        self.word_menu = None;
        let Some(renderer) = &mut self.renderer else {
            return;
        };
        let (pixels, w, h) = match switch_hint {
            Some(label) => renderer.render_text_hint(label),
            None => renderer.render_mode_hint(ascii_mode),
        };
        let inset = renderer.hint_shadow_inset();
        let duration = renderer.mode_hint_duration();
        self.panel_hit_areas = PanelHitAreas::default();
        self.pointer.clear();
        self.card_entrance.clear();
        self.last_drawn_state = None;
        let anchor = self.last_anchor;
        self.draw_panel(
            &pixels,
            w,
            h,
            anchor,
            true,
            inset,
            0,
            false,
            &[],
            None,
            None,
        );
        self.mode_hint_until = Some(Instant::now() + duration);
    }

    fn show_deployment_hint(&mut self, text: &str) {
        self.word_menu = None;
        let Some(renderer) = &mut self.renderer else {
            return;
        };
        let (pixels, w, h) = renderer.render_text_hint(text);
        let inset = renderer.hint_shadow_inset();
        self.mode_hint_until = None;
        self.panel_hit_areas = PanelHitAreas::default();
        self.pointer.clear();
        self.card_entrance.clear();
        self.last_drawn_state = None;
        let anchor = self.last_anchor;
        self.draw_panel(
            &pixels,
            w,
            h,
            anchor,
            false,
            inset,
            0,
            false,
            &[],
            None,
            None,
        );
        self.conn.flush().ok();
    }

    fn refresh_deployment_hint(&mut self) {
        let hint = self.deployment.hint();
        if hint != self.deployment_text {
            self.deployment_text = hint;
            if let Some(text) = hint {
                let state = self.deployment_input_state.clone();
                if keytao_core::DeploymentState::visible_hint(
                    Some(text),
                    state
                        .as_ref()
                        .is_some_and(|state| !state.candidates.is_empty()),
                )
                .is_some()
                {
                    self.show_deployment_hint(text);
                } else if let Some(state) = state {
                    self.draw_composition(&state);
                }
            } else {
                self.hide_panel();
                if let Some(state) = self.deployment_input_state.take() {
                    if !state.preedit.is_empty() || !state.candidates.is_empty() {
                        self.draw_composition(&state);
                    }
                }
            }
        }
    }

    fn update_ascii_mode(&mut self, ascii_mode: bool) {
        if ascii_mode == self.ascii_mode {
            return;
        }
        self.ascii_mode = ascii_mode;
        tracing::debug!("XIM mode changed: {}", if ascii_mode { "EN" } else { "CN" });
        self.show_mode_hint(ascii_mode, None);
    }

    fn apply_ime_state(
        &mut self,
        server: &mut MyServer,
        user_ic: &mut UserInputContext<IcData>,
        ime_state: ImeState,
    ) -> Result<(), ServerError> {
        self.update_ascii_mode(ime_state.is_english_mode());
        if ime_state.delete_before > 0 {
            tracing::debug!("XIM inline correction skipped: protocol has no surrounding text");
        } else if let Some(text) = ime_state
            .committed
            .as_deref()
            .filter(|text| !text.is_empty())
        {
            draw_client_preedit(server, &mut user_ic.ic, "")?;
            commit_text(server, &user_ic.ic, text)?;
        }
        // Releases can clear or replace the preedit too (Shift commit_code).
        let hidden = self
            .renderer
            .as_ref()
            .is_some_and(PanelRenderer::hide_candidate_panel);
        let (preedit, _) = inline_preedit(&ime_state, hidden);
        draw_client_preedit(server, &mut user_ic.ic, preedit)?;
        self.pointer.clear();
        self.show_panel(user_ic, &ime_state);
        self.clicked_state = None;
        user_ic.user_data.last_state = Some(ime_state);
        user_ic.user_data.state_epoch = self.reload_epoch;
        Ok(())
    }

    /// Milliseconds until the next timer expires, or -1 when none is active.
    fn poll_timeout_ms(&self) -> i32 {
        let mut timeout = match self.mode_hint_until {
            Some(deadline) => {
                let now = Instant::now();
                if deadline <= now {
                    0
                } else {
                    (deadline - now).as_millis().min(i32::MAX as u128) as i32
                }
            }
            None => -1,
        };
        if let Some(deadline) = self.idle_trim_until {
            let now = Instant::now();
            let ms = if deadline <= now {
                0
            } else {
                (deadline - now).as_millis().min(i32::MAX as u128) as i32
            };
            if timeout < 0 || ms < timeout {
                timeout = ms;
            }
        }
        if self.panel_visible && self.card_entrance.is_active() && (timeout < 0 || timeout > 16) {
            timeout = 16;
        }
        if self.is_prediction_loading() && (timeout < 0 || timeout > 50) {
            timeout = 50;
        }
        if self.deployment_text.is_some() && (timeout < 0 || timeout > 250) {
            timeout = 250;
        }
        if self.voice.voice_poll_ms >= 0 && (timeout < 0 || self.voice.voice_poll_ms < timeout) {
            timeout = self.voice.voice_poll_ms;
        }
        let menu_settle = self
            .menu_voice_gate
            .poll_timeout_ms(Instant::now(), self.focused_ic.is_some());
        if menu_settle >= 0 && (timeout < 0 || menu_settle < timeout) {
            timeout = menu_settle;
        }
        timeout
    }

    fn ensure_voice_window(&mut self) -> Option<(Window, Gcontext)> {
        if let (Some(win), Some(gc)) = (self.voice_win, self.voice_gc) {
            return Some((win, gc));
        }
        let win = self.conn.generate_id().ok()?;
        self.conn
            .create_window(
                self.panel_depth,
                win,
                self.root,
                0,
                0,
                160,
                38,
                0,
                WindowClass::INPUT_OUTPUT,
                self.panel_visual,
                &CreateWindowAux::new()
                    .override_redirect(1)
                    .background_pixel(0)
                    .border_pixel(0)
                    .colormap(self.panel_colormap)
                    .event_mask(EventMask::BUTTON_PRESS | EventMask::BUTTON_RELEASE),
            )
            .ok()?;
        WmHints {
            input: Some(false),
            ..WmHints::new()
        }
        .set(self.conn.as_ref(), win)
        .ok();
        let class = b"keytao-voice\0keytao-voice\0";
        self.conn
            .change_property8(
                PropMode::REPLACE,
                win,
                AtomEnum::WM_CLASS,
                AtomEnum::STRING,
                class,
            )
            .ok();
        let gc = self.conn.generate_id().ok()?;
        self.conn.create_gc(gc, win, &Default::default()).ok()?;
        self.voice_win = Some(win);
        self.voice_gc = Some(gc);
        Some((win, gc))
    }

    fn voice_bar_origin(&mut self) -> (i32, i32) {
        let scale = self.renderer.as_ref().map_or(1.0, PanelRenderer::scale);
        let screen_margin = self
            .renderer
            .as_ref()
            .map_or(12, PanelRenderer::screen_margin);
        let conn = Arc::clone(&self.conn);
        let root = self.root;
        let anchor = self.last_anchor;
        let fallback = (self.screen_width, self.screen_height);
        let cached = self
            .voice
            .monitor_cache
            .get_or_query(anchor, self.voice_visible, || {
                let m = x11_monitor_rect_for_point(conn.as_ref(), root, anchor, fallback);
                CachedMonitorRect {
                    x: m.x,
                    y: m.y,
                    width: m.width,
                    height: m.height,
                }
            });
        let monitor = MonitorRect {
            x: cached.x,
            y: cached.y,
            width: cached.width,
            height: cached.height,
        };
        let (caret_origin, caret_height) = xim_caret_rect(self.last_anchor, self.last_line_height);
        place_x11_voice_bar(
            caret_origin,
            caret_height,
            self.voice_last_body_size,
            self.voice_last_inset,
            self.voice_last_offset_y,
            scale,
            monitor,
            screen_margin,
        )
    }

    fn show_voice_bar(&mut self, frame: &voice::VoiceBarFrame) {
        let Some(rendered) = self.renderer.as_mut().map(|r| r.render_voice_bar(frame)) else {
            return;
        };
        if rendered.width == 0 || rendered.height == 0 || rendered.pixels.is_empty() {
            self.hide_voice_bar();
            return;
        }
        let Some((win, gc)) = self.ensure_voice_window() else {
            return;
        };
        self.voice_dictation = frame.dictation;
        self.voice_last_body_size = (rendered.body_rect.width, rendered.body_rect.height);
        self.voice_last_inset = rendered.shadow_inset;
        self.voice_last_offset_y = frame.offset_y;
        self.voice_buttons = rendered.buttons;
        let button_rects: Vec<PanelRect> = self.voice_buttons.iter().map(|(r, _)| *r).collect();
        let (x, y) = self.voice_bar_origin();
        self.conn
            .configure_window(
                win,
                &ConfigureWindowAux::new()
                    .x(x)
                    .y(y)
                    .width(rendered.width)
                    .height(rendered.height),
            )
            .ok();
        apply_x11_voice_shape(
            self.conn.as_ref(),
            self.shape_opcode,
            win,
            self.supports_alpha,
            &button_rects,
            rendered.body_rect,
        );
        if !self.voice_visible {
            self.conn.map_window(win).ok();
            self.voice_visible = true;
        }
        self.conn
            .put_image(
                ImageFormat::Z_PIXMAP,
                win,
                gc,
                rendered.width as u16,
                rendered.height as u16,
                0,
                0,
                0,
                self.panel_depth,
                &rendered.pixels,
            )
            .ok();
        self.conn.flush().ok();
    }

    fn reposition_voice_bar(&mut self) {
        if !self.voice_visible {
            return;
        }
        let Some(win) = self.voice_win else {
            return;
        };
        let (x, y) = self.voice_bar_origin();
        self.conn
            .configure_window(win, &ConfigureWindowAux::new().x(x).y(y))
            .ok();
        self.conn.flush().ok();
    }

    fn hide_voice_bar(&mut self) {
        self.voice_buttons.clear();
        self.voice_pressed = None;
        self.voice_dictation = 0;
        self.voice.monitor_cache.invalidate();
        if self.voice_visible {
            if let Some(win) = self.voice_win {
                self.conn.unmap_window(win).ok();
                self.conn.flush().ok();
            }
            self.voice_visible = false;
        }
        if !self.panel_visible {
            if let Some(renderer) = self.renderer.as_mut() {
                renderer.release_voice_background();
            }
        }
    }

    fn watch_voice_windows(&mut self, client_win: u32, focus_win: u32) {
        let mut targets = Vec::with_capacity(2);
        for win in [client_win, focus_win] {
            if win != 0
                && win != self.root
                && win != self.panel_win
                && self.voice_win != Some(win)
            {
                targets.push(win);
            }
        }
        let conn = Arc::clone(&self.conn);
        let mask = u32::from(EventMask::STRUCTURE_NOTIFY);
        self.voice_watches.watch_windows(
            &targets,
            mask,
            |win| {
                conn.get_window_attributes(win)
                    .ok()
                    .and_then(|c| c.reply().ok())
                    .map(|r| u32::from(r.your_event_mask))
            },
            |win, new_mask| {
                let _ = conn.change_window_attributes(
                    win,
                    &ChangeWindowAttributesAux::new().event_mask(EventMask::from(new_mask)),
                );
            },
        );
        self.conn.flush().ok();
    }

    fn restore_voice_windows(&mut self, skip_destroyed: Option<u32>) {
        let conn = Arc::clone(&self.conn);
        let mut restored = false;
        self.voice_watches.restore_all(skip_destroyed, |win, prev_mask| {
            restored = true;
            let _ = conn.change_window_attributes(
                win,
                &ChangeWindowAttributesAux::new().event_mask(EventMask::from(prev_mask)),
            );
        });
        if restored {
            self.conn.flush().ok();
        }
    }

    fn clear_voice_owner_with_destroyed(&mut self, skip_destroyed: Option<u32>) {
        self.voice_owner = None;
        self.restore_voice_windows(skip_destroyed);
    }

    fn clear_voice_owner(&mut self) {
        self.clear_voice_owner_with_destroyed(None);
    }

    /// Single "this field has ended" entry point for X11/XIM.
    fn end_voice_field(&mut self, field: FieldId, reason: voice::FieldEnd) {
        let ended = self.voice.end_field(field, reason, voice::global());
        if ended || self.voice_owner.as_ref().is_some_and(|o| o.field_id() == field) {
            self.hide_voice_bar();
            self.clear_voice_owner();
        }
    }

    fn end_voice_for_ic(&mut self, ic: &InputContext, seq: u64, reason: voice::FieldEnd) {
        if self.focused_ic.as_ref().is_some_and(|o| o.is(ic)) {
            self.focused_ic = None;
            self.menu_voice_gate.on_focus_out();
        }
        if let Some(owner_field) = self
            .voice_owner
            .as_ref()
            .filter(|o| o.is(ic))
            .map(PanelOwner::field_id)
        {
            self.end_voice_field(owner_field, reason);
        } else {
            let field = FieldId::X11 {
                client_win: ic.client_win(),
                focus_win: ic_focus_win(ic),
                im_id: ic.input_method_id().get(),
                ic_id: ic.input_context_id().get(),
                seq,
            };
            self.end_voice_field(field, reason);
        }
    }

    fn owner_for_ic(user_ic: &UserInputContext<IcData>) -> PanelOwner {
        let spot = user_ic.ic.preedit_spot();
        PanelOwner {
            seq: user_ic.user_data.seq,
            session: user_ic.user_data.session.clone(),
            client_win: user_ic.ic.client_win(),
            focus_win: ic_focus_win(&user_ic.ic),
            spot: (spot.x, spot.y),
            input_method_id: user_ic.ic.input_method_id(),
            input_context_id: user_ic.ic.input_context_id(),
        }
    }

    fn maybe_claim_menu_voice_toggle(&mut self, server: &mut MyServer) {
        let Some((focus_win, spot)) = self.focused_ic.as_ref().map(|o| (o.focus_win, o.spot)) else {
            return;
        };
        if self.menu_voice_gate.decision(Instant::now(), true)
            != voice_wiring::MenuClaimDecision::ClaimNow
        {
            return;
        }
        // Clients that lose focus send XIM_UNSET_FOCUS; only dead ones do not.
        // One translate_coordinates check verifies existence and computes the anchor.
        let Some(anchor) = self.try_anchor_point(focus_win, spot) else {
            self.focused_ic = None;
            self.menu_voice_gate.on_focus_out();
            return;
        };
        let clicked = reload_bus::claim_voice_toggle_request();
        self.menu_voice_gate.finish_claim_attempt();
        let (Some(clicked_at_ms), Some(owner)) = (clicked, self.focused_ic.clone()) else {
            return;
        };
        crate::engine::sync_voice_available(&owner.session, voice::global().is_available());
        let Some(tick) = self.voice.handle_toggle(
            owner.field_id(),
            voice_wiring::VoiceTrigger::Menu { clicked_at_ms },
            None,
            reload_bus::engine_enabled(),
            voice::global(),
        ) else {
            return;
        };
        self.last_anchor = anchor;
        let ic = owner.input_context();
        if let Some(text) = owner
            .session
            .commit_composition()
            .as_ref()
            .and_then(|s| s.committed.as_deref())
            .filter(|t| !t.is_empty())
        {
            let _ = server.commit(&ic, text);
        }
        self.hide_panel();
        let (client_win, focus_win) = (owner.client_win, owner.focus_win);
        self.voice_owner = Some(owner);
        self.watch_voice_windows(client_win, focus_win);
        self.apply_voice_tick(server, tick);
    }

    fn end_voice_for_destroyed_window(&mut self, window: u32) {
        let owner_destroyed = self
            .panel_owner
            .as_ref()
            .is_some_and(|o| o.client_win == window || o.focus_win == window);
        if self
            .focused_ic
            .as_ref()
            .is_some_and(|o| o.client_win == window || o.focus_win == window)
        {
            self.focused_ic = None;
            self.menu_voice_gate.on_focus_out();
        }
        if owner_destroyed {
            self.panel_owner = None;
            self.hide_panel();
        }
        let conn = Arc::clone(&self.conn);
        let ended = end_voice_for_destroyed_window_core(
            &mut self.voice,
            &mut self.voice_watches,
            window,
            voice::global(),
            |win, prev_mask| {
                let _ = conn.change_window_attributes(
                    win,
                    &ChangeWindowAttributesAux::new().event_mask(EventMask::from(prev_mask)),
                );
            },
        );
        let owner_matched = self
            .voice_owner
            .as_ref()
            .is_some_and(|o| o.client_win == window || o.focus_win == window);
        if ended || owner_matched {
            if let Some(owner) = self.voice_owner.take() {
                let _ = voice::global().end_field(owner.field_id(), voice::FieldEnd::Other);
            }
            self.restore_voice_windows(Some(window));
            self.hide_voice_bar();
            self.conn.flush().ok();
        }
    }

    fn apply_voice_tick(&mut self, server: &mut MyServer, tick: voice::VoiceTick) {
        let mut voice_state = std::mem::take(&mut self.voice);
        {
            struct Host<'a> {
                handler: &'a mut KeyTaoHandler,
                server: &'a mut MyServer,
            }
            impl X11VoiceHost for Host<'_> {
                fn engine_enabled(&self) -> bool {
                    reload_bus::engine_enabled()
                }
                fn has_open_composition(&self) -> bool {
                    self.handler.voice_owner.as_ref().is_some_and(|owner| {
                        let state = owner.session.peek_state();
                        !state.preedit.is_empty() || !state.candidates.is_empty()
                    })
                }
                fn commit_composition_alone(&mut self) {
                    if let Some((ic, session)) = self
                        .handler
                        .voice_owner
                        .as_ref()
                        .map(|o| (o.input_context(), o.session.clone()))
                    {
                        if let Some(comp_text) = session
                            .commit_composition()
                            .as_ref()
                            .and_then(|s| s.committed.as_deref())
                            .filter(|t| !t.is_empty())
                        {
                            let _ = self.server.commit(&ic, comp_text);
                        }
                        self.handler.hide_panel();
                    }
                }
                fn commit_voice_text(&mut self, text: &str) -> bool {
                    let Some((ic, session)) = self
                        .handler
                        .voice_owner
                        .as_ref()
                        .map(|o| (o.input_context(), o.session.clone()))
                    else {
                        return false;
                    };
                    // Never log recognized voice text; break habit chain on voice commit.
                    session.invalidate_prediction_context();
                    self.server.commit(&ic, text).is_ok()
                }
                fn show_voice_bar(&mut self, frame: &voice::VoiceBarFrame) {
                    self.handler.show_voice_bar(frame);
                }
                fn hide_voice_bar(&mut self) {
                    self.handler.hide_voice_bar();
                }
            }
            let mut host = Host {
                handler: self,
                server,
            };
            voice_state.apply_tick(tick, voice::global(), &mut host);
        }
        let finished = voice_state.owner_field.is_none();
        self.voice = voice_state;
        if finished {
            self.clear_voice_owner();
        }
    }

    fn tick_voice(&mut self, server: &mut MyServer) {
        let Some(owner) = &self.voice_owner else {
            self.voice.voice_poll_ms = -1;
            return;
        };
        let field = owner.field_id();
        let state = owner.session.peek_state();
        let comp_open = !state.preedit.is_empty() || !state.candidates.is_empty();
        let tick = voice::global().tick(field, comp_open);
        self.apply_voice_tick(server, tick);
    }

    fn voice_button_at(
        &self,
        x: i16,
        y: i16,
    ) -> Option<keytao_theme::voice_bar::VoiceBarButtonAction> {
        let fx = x as f32;
        let fy = y as f32;
        self.voice_buttons.iter().find_map(|(r, action)| {
            (fx >= r.x && fx <= r.x + r.width && fy >= r.y && fy <= r.y + r.height)
                .then_some(*action)
        })
    }

    fn handle_voice_button(&mut self, pressed: bool, x: i16, y: i16) {
        let hit = self.voice_button_at(x, y);
        if pressed {
            self.voice_pressed = hit;
            return;
        }
        if let (Some(p), Some(r)) = (self.voice_pressed.take(), hit) {
            if p == r {
                let dictation = self.voice_dictation;
                voice::launch_button_action(r);
                if let Some(owner) = &self.voice_owner {
                    voice::global().dismiss_error(owner.field_id(), dictation);
                }
                self.hide_voice_bar();
                self.clear_voice_owner();
                self.voice.owner_field = None;
                self.voice.voice_poll_ms = -1;
            }
        }
    }

    fn expire_mode_hint(&mut self) {
        if self
            .mode_hint_until
            .is_some_and(|deadline| Instant::now() >= deadline)
        {
            self.mode_hint_until = None;
            let state = self.panel_owner.as_ref().map(|owner| owner.session.peek_state());
            if let Some(state) = state.filter(|state| {
                !state.candidates.is_empty() || !state.preedit.is_empty()
            }) {
                self.draw_composition(&state);
            } else {
                self.hide_panel();
            }
        }
    }

    fn hide_panel(&mut self) {
        self.word_menu = None;
        self.mode_hint_until = None;
        self.panel_hit_areas = PanelHitAreas::default();
        self.pointer.clear();
        self.card_entrance.clear();
        self.last_drawn_state = None;
        // A hidden panel has no composition a spot update may bring back.
        self.clicked_state = None;
        if self.panel_visible {
            self.conn.unmap_window(self.panel_win).ok();
            self.free_panel_pixmap();
            self.conn.flush().ok();
            self.panel_visible = false;
            self.idle_trim_until = Some(Instant::now() + IDLE_CACHE_TRIM_DELAY);
        }
    }
}

// ── ServerHandler impl ────────────────────────────────────────────────────────

impl ServerHandler<MyServer> for KeyTaoHandler {
    type InputContextData = IcData;
    type InputStyleArray = [InputStyle; 3];

    fn new_ic_data(
        &mut self,
        _server: &mut MyServer,
        style: InputStyle,
    ) -> Result<IcData, ServerError> {
        tracing::info!("XIM NewICData style={style:?}");
        let session = crate::engine::create_session(&self.engine).map_err(ServerError::Internal)?;
        let seq = self.next_ic_seq;
        self.next_ic_seq = self.next_ic_seq.wrapping_add(1);
        Ok(IcData {
            seq,
            session,
            control_alt_tap: ControlAltTap::default(),
            swallowed_ai_keys: crate::ai_actions::SwallowedAiKeys::default(),
            last_state: None,
            state_epoch: self.reload_epoch,
        })
    }

    fn input_styles(&self) -> Self::InputStyleArray {
        [
            // Over-the-spot: the client reports the caret through
            // XNSpotLocation and keytao draws the preedit in its own window,
            // which is what lets the candidate window follow the cursor.
            InputStyle::PREEDIT_POSITION | InputStyle::STATUS_NOTHING,
            // Root-window fallback for clients that do not track the spot.
            // On-the-spot (PREEDIT_CALLBACKS) is deliberately not offered:
            // Electron/Chromium X11 clients can get stuck when XIM drives an
            // in-client preedit region.
            InputStyle::PREEDIT_NOTHING | InputStyle::STATUS_NOTHING,
            InputStyle::PREEDIT_NONE | InputStyle::STATUS_NONE,
        ]
    }

    fn filter_events(&self) -> u32 {
        XIM_FILTER_KEY_EVENTS
    }

    fn handle_connect(&mut self, _server: &mut MyServer) -> Result<(), ServerError> {
        tracing::info!("XIM client connected");
        Ok(())
    }

    fn handle_create_ic(
        &mut self,
        server: &mut MyServer,
        user_ic: &mut UserInputContext<IcData>,
    ) -> Result<(), ServerError> {
        tracing::info!(
            "XIM CreateIC client_win={} style={:?}",
            user_ic.ic.client_win(),
            user_ic.ic.input_style()
        );
        server.set_event_mask(&user_ic.ic, XIM_FILTER_KEY_EVENTS, 0)
    }

    fn handle_destroy_ic(
        &mut self,
        _server: &mut MyServer,
        user_ic: UserInputContext<IcData>,
    ) -> Result<(), ServerError> {
        tracing::info!("XIM DestroyIC client_win={}", user_ic.ic.client_win());
        self.deployment.reset();
        self.deployment_text = None;
        self.deployment_input_state = None;
        runtime_log::drain_key_stats();
        user_ic.user_data.session.clear_composition();
        if self.panel_owner.as_ref().is_some_and(|o| o.is(&user_ic.ic)) {
            self.panel_owner = None;
            self.clicked_state = None;
        }
        self.end_voice_for_ic(&user_ic.ic, user_ic.user_data.seq, voice::FieldEnd::Other);
        self.hide_panel();
        Ok(())
    }

    fn handle_reset_ic(
        &mut self,
        _server: &mut MyServer,
        user_ic: &mut UserInputContext<IcData>,
    ) -> Result<String, ServerError> {
        tracing::info!("XIM ResetIC client_win={}", user_ic.ic.client_win());
        user_ic.user_data.control_alt_tap.clear();
        user_ic.user_data.swallowed_ai_keys.clear();
        self.deployment.reset();
        self.deployment_text = None;
        self.deployment_input_state = None;
        user_ic.user_data.session.clear_composition();
        user_ic.user_data.last_state = None;
        self.end_voice_for_ic(&user_ic.ic, user_ic.user_data.seq, voice::FieldEnd::Other);
        self.hide_panel();
        Ok(String::new())
    }

    fn handle_set_ic_values(
        &mut self,
        _server: &mut MyServer,
        user_ic: &mut UserInputContext<IcData>,
    ) -> Result<(), ServerError> {
        // xim stores SpotLocation internally; read via user_ic.ic.preedit_spot().
        // Over-the-spot clients move the caret while composing, so follow it
        // instead of waiting for the next key. If a shared IC changes its focus
        // window (XNFocusWindow/XNClientWindow), end the active dictation.
        match self.voice.on_set_ic_values(
            user_ic.ic.client_win(),
            ic_focus_win(&user_ic.ic),
            user_ic.ic.input_method_id().get(),
            user_ic.ic.input_context_id().get(),
            voice::global(),
        ) {
            X11SetIcValuesAction::EndedField => {
                self.hide_voice_bar();
                self.clear_voice_owner();
            }
            X11SetIcValuesAction::Reposition => {
                self.last_anchor = self.anchor_point(user_ic);
                self.reposition_voice_bar();
            }
            X11SetIcValuesAction::None => {}
        }
        if self.focused_ic.as_ref().is_some_and(|o| o.is(&user_ic.ic)) {
            self.focused_ic = Some(Self::owner_for_ic(user_ic));
        }
        if self.voice.owner_field == Some(ic_field_id(user_ic)) {
            user_ic.user_data.last_state = None;
        }
        if user_ic.user_data.state_epoch != self.reload_epoch {
            // A reload replaced the dictionaries this state came from; moving
            // the caret must not bring those candidates back.
            user_ic.user_data.last_state = None;
            return Ok(());
        }
        if self.panel_owner.as_ref().is_some_and(|o| o.is(&user_ic.ic)) {
            if let Some(state) = self.clicked_state.take() {
                user_ic.user_data.last_state = Some(state);
            }
        }
        if let Some(state) = user_ic.user_data.last_state.take() {
            self.show_panel(user_ic, &state);
            user_ic.user_data.last_state = Some(state);
        }
        Ok(())
    }

    fn handle_set_focus(
        &mut self,
        _server: &mut MyServer,
        user_ic: &mut UserInputContext<IcData>,
    ) -> Result<(), ServerError> {
        tracing::info!("XIM SetFocus client_win={}", user_ic.ic.client_win());
        user_ic.user_data.control_alt_tap.clear();
        user_ic.user_data.swallowed_ai_keys.clear();
        user_ic.user_data.session.clear_inline_corrections();
        user_ic.user_data.session.sync_input_habits();
        crate::engine::sync_voice_available(
            &user_ic.user_data.session,
            voice::global().is_available(),
        );
        self.deployment.reset();
        self.deployment_text = None;
        self.deployment_input_state = None;
        self.panel_owner = None;
        self.focused_ic = Some(Self::owner_for_ic(user_ic));
        self.menu_voice_gate.on_focus_in(Instant::now());
        if self.voice.on_focus_in(ic_field_id(user_ic), voice::global()) {
            self.hide_voice_bar();
            self.clear_voice_owner();
        }
        self.hide_panel();
        Ok(())
    }

    fn handle_unset_focus(
        &mut self,
        _server: &mut MyServer,
        user_ic: &mut UserInputContext<IcData>,
    ) -> Result<(), ServerError> {
        tracing::info!("XIM UnsetFocus client_win={}", user_ic.ic.client_win());
        user_ic.user_data.control_alt_tap.clear();
        user_ic.user_data.swallowed_ai_keys.clear();
        runtime_log::drain_key_stats();
        self.deployment.reset();
        self.deployment_text = None;
        self.deployment_input_state = None;
        // The composition never reached the client, so dropping it is the
        // "discard" half of the shared focus-loss contract.
        user_ic.user_data.session.clear_composition();
        user_ic.user_data.last_state = None;
        self.end_voice_for_ic(&user_ic.ic, user_ic.user_data.seq, voice::FieldEnd::FocusOut);
        self.hide_panel();
        Ok(())
    }

    fn handle_forward_event(
        &mut self,
        server: &mut MyServer,
        user_ic: &mut UserInputContext<IcData>,
        xev: &x11rb::protocol::xproto::KeyPressEvent,
    ) -> Result<bool, ServerError> {
        if user_ic.user_data.state_epoch != self.reload_epoch {
            user_ic.user_data.state_epoch = self.reload_epoch;
            user_ic.user_data.last_state = None;
            user_ic.user_data.control_alt_tap.clear();
        user_ic.user_data.swallowed_ai_keys.clear();
        }
        if !reload_bus::engine_enabled() {
            user_ic.user_data.swallowed_ai_keys.clear();
            return Ok(false);
        }

        let started = Instant::now();
        // Convert the X11 hardware keycode to a keysym using the keyboard mapping
        // fetched at init time.  xev.detail is the raw X11 keycode and the Shift
        // bit (bit 0) of xev.state picks the keysym level.
        let shift = u32::from(xev.state) & 0x0001 != 0;
        let numlock = u32::from(xev.state) & 0x0010 != 0;
        let base_sym = self.keysym_for(xev.detail, false);
        let keysym = if is_shift_key(base_sym) {
            base_sym
        } else if self.keycode_map.is_empty() {
            xev.detail as u32
        } else {
            keysym_at_level_with_numlock(
                &self.keycode_map,
                self.min_keycode,
                self.keysyms_per_keycode,
                xev.detail,
                shift,
                numlock,
            )
        };

        if keysym == 0 {
            user_ic.user_data.control_alt_tap.clear();
        user_ic.user_data.swallowed_ai_keys.clear();
            return Ok(false);
        }

        let raw_mods = u32::from(xev.state);
        // X11 Mod4 is bit 6; Rime's Super modifier is bit 26.
        let mods = if raw_mods & (1 << 6) != 0 {
            raw_mods | keytao_core::RIME_MOD_SUPER
        } else {
            raw_mods
        };

        let physical_key =
            crate::ai_actions::LinuxPhysicalKey::new(u32::from(xev.detail), base_sym);

        // ascii_composer needs modifier releases; chord_composer needs printable ones.
        match xev.response_type & 0x7f {
            X_KEY_PRESS => {
                if let Some(menu) = self.word_menu.take() {
                    self.draw_composition(&user_ic.user_data.session.peek_state());
                    if self
                        .panel_owner
                        .as_ref()
                        .is_some_and(|owner| owner.is(&user_ic.ic))
                        && menu.press(keysym)
                    {
                        return Ok(true);
                    }
                }
                if user_ic
                    .user_data
                    .swallowed_ai_keys
                    .on_press(physical_key, Some(xev.time))
                {
                    return Ok(true);
                }
                if user_ic.user_data.control_alt_tap.press(keysym, mods) {
                    return Ok(false);
                }
            }
            X_KEY_RELEASE => {
                if user_ic
                    .user_data
                    .swallowed_ai_keys
                    .take_release(physical_key, Some(xev.time))
                {
                    return Ok(true);
                }
                if let Some(result) = user_ic.user_data.control_alt_tap.release(
                    keysym,
                    mods,
                    &user_ic.user_data.session,
                ) {
                    self.apply_ime_state(server, user_ic, result.state)?;
                    runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
                    crate::request_claim();
                } else if is_shift_key(keysym) {
                    if let Some(result) = user_ic
                        .user_data
                        .session
                        .process_key_result(keysym, shift_key_modifiers(mods | RIME_RELEASE_MASK))
                    {
                        let applied = self.apply_ime_state(server, user_ic, result.state);
                        runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
                        crate::request_claim();
                        applied?;
                    }
                } else if key_policy::should_forward_chord_release(
                    keysym,
                    mods,
                    &user_ic.user_data.session.state(),
                ) {
                    // X11 Mod4 is bit 6; Rime's Super modifier is bit 26.
                    let mods = if mods & (1 << 6) != 0 {
                        mods | keytao_core::RIME_MOD_SUPER
                    } else {
                        mods
                    };
                    if let Some(result) = user_ic
                        .user_data
                        .session
                        .process_key_result(keysym, mods | RIME_RELEASE_MASK)
                    {
                        let consumed = result.accepted;
                        self.apply_ime_state(server, user_ic, result.state)?;
                        runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
                        crate::request_claim();
                        return Ok(consumed);
                    }
                }
                return Ok(false);
            }
            other => {
                tracing::trace!("XIM ForwardEvent: ignoring event type {other}");
                return Ok(false);
            }
        };

        tracing::trace!(
            "XIM ForwardEvent client_win={} keycode={} keysym={keysym:#x} mods={mods:#x}",
            user_ic.ic.client_win(),
            xev.detail
        );

        // Shift held down while typing is a normal modifier; Shift on its own
        // must not carry its own bit into the press event.
        let effective_mods = if is_shift_key(keysym) {
            shift_key_modifiers(mods)
        } else {
            mods
        };

        self.last_anchor = self.anchor_point(user_ic);
        if self
            .focused_ic
            .as_ref()
            .is_none_or(|o| !o.is(&user_ic.ic) || o.focus_win != ic_focus_win(&user_ic.ic))
        {
            self.focused_ic = Some(Self::owner_for_ic(user_ic));
            self.menu_voice_gate.on_focus_in(Instant::now());
        } else if let Some(owner) = self.focused_ic.as_mut() {
            let spot = user_ic.ic.preedit_spot();
            owner.spot = (spot.x, spot.y);
        }
        self.deployment_text = self.deployment.key_pressed();
        if self.deployment_text.is_some() {
            self.deployment_input_state = user_ic.user_data.last_state.clone();
        }
        if let Some(text) = keytao_core::DeploymentState::visible_hint(
            self.deployment_text,
            self.deployment_input_state
                .as_ref()
                .is_some_and(|state| !state.candidates.is_empty()),
        ) {
            self.show_deployment_hint(text);
        }
        user_ic.user_data.session.clear_inline_corrections();
        let before_state = user_ic.user_data.session.state();
        let field = ic_field_id(user_ic);
        let is_voice_shortcut =
            key_policy::is_configured_voice_shortcut(keysym, effective_mods, &before_state);
        match voice::global().on_key_press(
            field,
            keysym,
            effective_mods,
            key_policy::is_modifier_keysym(keysym),
            is_voice_shortcut,
        ) {
            KeyIntercept::CancelAndSwallow => {
                user_ic
                    .user_data
                    .swallowed_ai_keys
                    .record_swallowed(physical_key);
                self.tick_voice(server);
                return Ok(true);
            }
            KeyIntercept::DismissedError => {
                self.hide_voice_bar();
                self.clear_voice_owner();
                self.voice.owner_field = None;
                self.voice.voice_poll_ms = -1;
            }
            KeyIntercept::PassThrough => {}
        }
        self.refresh_deployment_hint();
        if key_policy::should_bypass_empty_composition(keysym, effective_mods, &before_state) {
            // R3: System-reserved chords also bypass Rime while composing; they
            // must not hide UI for a real composition, but an unfocused habit
            // list must be hidden and core notified via `key_left_to_application`.
            if !key_policy::is_modifier_keysym(keysym) {
                user_ic
                    .user_data
                    .session
                    .key_left_to_application(keysym, effective_mods);
            }
            if should_hide_panel_on_bypass(&before_state) {
                user_ic.user_data.last_state = None;
                if let Some(text) = self.deployment_text {
                    self.show_deployment_hint(text);
                } else {
                    self.hide_panel();
                }
                draw_client_preedit(server, &mut user_ic.ic, "")?;
            }
            return Ok(false);
        }

        // Return belongs to librime: only the schema's editor knows whether it
        // confirms the highlighted candidate or commits the raw code.  Space
        // and the digits are ordinary keys for the same reason.
        let result = if key_policy::is_enter_key(keysym)
            && !key_policy::is_configured_schema_shortcut(keysym, effective_mods, &before_state)
            && !key_policy::is_configured_ai_shortcut(keysym, effective_mods, &before_state)
            && key_policy::enter_action(&before_state) == key_policy::EnterAction::ForwardToRime
        {
            user_ic.user_data.session.process_enter()
        } else {
            let panel = self.renderer.as_ref().map_or(
                key_policy::CandidatePanelLayout::Hidden,
                PanelRenderer::candidate_panel_layout,
            );
            let keysym =
                key_policy::candidate_arrow_key(keysym, effective_mods, &before_state, panel);
            user_ic
                .user_data
                .session
                .process_key_result(keysym, effective_mods)
        };
        let Some(result) = result else {
            return Ok(false);
        };
        if let Some(action) = result.state.ai_action {
            user_ic
                .user_data
                .swallowed_ai_keys
                .record_swallowed(physical_key);
            crate::ai_actions::launch_ai_action(action);
            return Ok(true);
        }
        if result.state.voice_toggle {
            let Some(tick) = self.voice.handle_toggle(
                field,
                voice_wiring::VoiceTrigger::Key(physical_key),
                Some(&user_ic.user_data.swallowed_ai_keys),
                reload_bus::engine_enabled(),
                voice::global(),
            ) else {
                return Ok(false);
            };
            if let Some(text) = result
                .state
                .committed
                .as_deref()
                .filter(|t| !t.is_empty())
            {
                draw_client_preedit(server, &mut user_ic.ic, "")?;
                commit_text(server, &user_ic.ic, text)?;
            }
            draw_client_preedit(server, &mut user_ic.ic, "")?;
            self.hide_panel();
            user_ic.user_data.last_state = None;
            self.last_anchor = self.anchor_point(user_ic);
            let client_win = user_ic.ic.client_win();
            let focus_win = ic_focus_win(&user_ic.ic);
            self.voice_owner = Some(Self::owner_for_ic(user_ic));
            // Findings 3 & 7: watch DestroyNotify on BOTH focus_win and
            // client_win only while dictation runs, restoring prior masks afterwards.
            self.watch_voice_windows(client_win, focus_win);
            self.apply_voice_tick(server, tick);
            return Ok(true);
        }

        let consumed = result.accepted;
        let applied = self.apply_ime_state(server, user_ic, result.state);
        runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
        crate::request_claim();
        applied?;
        Ok(consumed)
    }
}

impl Drop for KeyTaoHandler {
    fn drop(&mut self) {
        self.restore_voice_windows(None);
    }
}

trait X11DestroySink {
    fn end_voice_for_destroyed_window(&mut self, window: u32);
}

impl X11DestroySink for KeyTaoHandler {
    fn end_voice_for_destroyed_window(&mut self, window: u32) {
        KeyTaoHandler::end_voice_for_destroyed_window(self, window);
    }
}

fn end_voice_for_destroyed_window_core(
    voice_state: &mut X11VoiceState,
    watches: &mut X11WindowWatchState,
    window: u32,
    controller: &dyn VoiceController,
    set_mask: impl FnMut(u32, u32),
) -> bool {
    if voice_state.on_window_destroyed(window, controller) {
        watches.restore_all(Some(window), set_mask);
        true
    } else {
        false
    }
}

/// Real X11 `Event::DestroyNotify` dispatch entry point called by `run()` and
/// exercised directly by tests without requiring a live X server (B4).
fn dispatch_x11_destroy_event(event: &Event, sink: &mut impl X11DestroySink) {
    if let Event::DestroyNotify(ev) = event {
        sink.end_voice_for_destroyed_window(ev.window);
    }
}

// ── Entry point ───────────────────────────────────────────────────────────────

pub fn run(engine: CoreEngine, frontend: crate::frontend::Frontend) {
    // XWayland starts lazily in niri: DISPLAY may be set in the environment but
    // the actual server socket may not exist yet.  Retry until it is available.
    let (conn, screen_num) = loop {
        match XCBConnection::connect(None) {
            Ok(pair) => break pair,
            Err(e) => {
                tracing::debug!(
                    "X11 connect failed ({e}), retrying in 1 s (XWayland not ready yet?)"
                );
                std::thread::sleep(std::time::Duration::from_secs(1));
            }
        }
    };
    let conn = Arc::new(conn);

    let server = match X11rbServer::init(Arc::clone(&conn), screen_num, "keytao", xim::ALL_LOCALES)
    {
        Ok(s) => s,
        Err(e) => {
            tracing::warn!("XIM server init failed: {e} (another XIM server named 'keytao' may already be running)");
            return;
        }
    };

    let mut server = server;
    let mut connections = XimConnections::new();
    let mut handler = KeyTaoHandler::new(engine, Arc::clone(&conn), screen_num);
    let _voice_guard = BackendVoiceGuard::new(|| {
        voice::global().end_backend(BackendKind::X11);
    });

    let reload_signal = reload_bus::subscribe();
    let prediction_signal = reload_bus::subscribe_prediction();
    let (mut voice_watcher, initial_voice_click) = reload_bus::VoiceSignalWatcher::new();
    if initial_voice_click {
        handler.menu_voice_gate.on_click_notified(Instant::now());
    }

    tracing::info!("X11 XIM server running as @server=keytao");
    tracing::info!("Set XMODIFIERS=@im=keytao in your session to use this IME");
    frontend.connected();

    loop {
        // Drain everything XCB already buffered before going back to sleep,
        // otherwise poll() would block on a socket that has nothing new.
        loop {
            match conn.poll_for_event() {
                Ok(Some(event)) => {
                    let _activity = crate::hot_update::activity();
                    if let Err(e) = server.filter_event(&event, &mut connections, &mut handler) {
                        tracing::error!("XIM error: {e}");
                    }
                    match &event {
                        Event::MotionNotify(ev) if ev.event == handler.panel_win => {
                            handler.handle_panel_motion(ev.event_x, ev.event_y);
                        }
                        Event::LeaveNotify(ev) if ev.event == handler.panel_win => {
                            handler.handle_panel_leave();
                        }
                        Event::ButtonPress(ev)
                            if handler.voice_win == Some(ev.event)
                                && ev.detail == X_BUTTON_PRIMARY =>
                        {
                            handler.handle_voice_button(true, ev.event_x, ev.event_y);
                        }
                        Event::ButtonRelease(ev)
                            if handler.voice_win == Some(ev.event)
                                && ev.detail == X_BUTTON_PRIMARY =>
                        {
                            handler.handle_voice_button(false, ev.event_x, ev.event_y);
                        }
                        Event::ButtonPress(ev)
                            if ev.event == handler.panel_win && ev.detail == X_BUTTON_PRIMARY =>
                        {
                            handler.handle_panel_button(&mut server, true, ev.event_x, ev.event_y);
                        }
                        Event::ButtonRelease(ev)
                            if ev.event == handler.panel_win && ev.detail == X_BUTTON_PRIMARY =>
                        {
                            handler.handle_panel_button(&mut server, false, ev.event_x, ev.event_y);
                        }
                        Event::DestroyNotify(_) => {
                            dispatch_x11_destroy_event(&event, &mut handler);
                        }
                        Event::ButtonRelease(ev)
                            if ev.event == handler.panel_win && ev.detail == 3 =>
                        {
                            handler.show_word_menu(ev.event_x, ev.event_y);
                        }
                        // Expose: the next key event re-renders; nothing to do.
                        _ => {}
                    }
                }
                Ok(None) => break,
                Err(e) => {
                    tracing::error!("X11 connection error: {e}");
                    return;
                }
            }
        }

        handler.refresh_deployment_hint();
        handler.expire_mode_hint();
        handler.maybe_trim_idle_caches();
        handler.tick_prediction_animation();
        handler.maybe_claim_menu_voice_toggle(&mut server);
        handler.tick_voice(&mut server);
        if let Err(e) = conn.flush() {
            tracing::warn!("X11 flush error: {e}");
        }

        let mut pfds = vec![libc::pollfd {
            fd: conn.as_raw_fd(),
            events: libc::POLLIN,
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
        let timeout_ms = handler.poll_timeout_ms();
        let ready =
            unsafe { libc::poll(pfds.as_mut_ptr(), pfds.len() as libc::nfds_t, timeout_ms) };
        if ready < 0 {
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            tracing::error!("X11 poll failed: {err}");
            break;
        }
        if let Some(signal) = &reload_signal {
            if signal.take() {
                handler.handle_reload();
            }
        }
        if let Some(signal) = &prediction_signal {
            if signal.take() {
                handler.handle_prediction();
            }
        }
        if let Some(idx) = voice_pfd_idx {
            if voice_watcher.handle_revents(pfds[idx].revents) {
                handler.menu_voice_gate.on_click_notified(Instant::now());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{keysym_at_level, XIM_FILTER_KEY_EVENTS};

    /// `min_keycode = 8`, two keysyms per keycode:
    ///   8 → `a` / `A`, 9 → `Shift_L` / NoSymbol, 10 → `1` / `exclam`.
    const MAP: &[u32] = &[0x061, 0x041, 0xffe1, 0x0000, 0x031, 0x021];

    #[test]
    fn a_missing_shift_level_falls_back_to_the_base_keysym() {
        // Shift_L's release carries ShiftMask, and its group has no shifted
        // level; resolving to NoSymbol there would hide solo Shift from Rime.
        assert_eq!(keysym_at_level(MAP, 8, 2, 9, true), 0xffe1);
        assert_eq!(keysym_at_level(MAP, 8, 2, 9, false), 0xffe1);
    }

    #[test]
    fn present_shift_levels_are_used() {
        assert_eq!(keysym_at_level(MAP, 8, 2, 8, false), 0x061);
        assert_eq!(keysym_at_level(MAP, 8, 2, 8, true), 0x041);
        assert_eq!(keysym_at_level(MAP, 8, 2, 10, true), 0x021);
    }

    #[test]
    fn out_of_range_keycodes_resolve_to_nosymbol() {
        assert_eq!(keysym_at_level(MAP, 8, 2, 7, false), 0);
        assert_eq!(keysym_at_level(MAP, 8, 2, 200, false), 0);
        assert_eq!(keysym_at_level(MAP, 8, 0, 8, false), 0);
    }

    #[test]
    fn key_release_is_subscribed_for_solo_shift() {
        // Bit 0 is KeyPress, bit 1 is KeyRelease; librime's ascii_composer only
        // sees a solo Shift if the release is filtered to the input method.
        assert_eq!(XIM_FILTER_KEY_EVENTS & 1, 1);
        assert_eq!(XIM_FILTER_KEY_EVENTS & 2, 2);
    }

    #[test]
    fn numlock_selects_keypad_decimal_and_digits_on_x11() {
        use super::keysym_at_level_with_numlock;
        // keycode 91 -> [XK_KP_Delete (0xff9f), XK_KP_Decimal (0xffae)]
        const KP_MAP: &[u32] = &[0xff9f, 0xffae];
        assert_eq!(keysym_at_level_with_numlock(KP_MAP, 91, 2, 91, false, false), 0xff9f);
        assert_eq!(keysym_at_level_with_numlock(KP_MAP, 91, 2, 91, false, true), 0xffae);
        assert_eq!(keysym_at_level_with_numlock(KP_MAP, 91, 2, 91, true, true), 0xff9f);
    }

    #[test]
    fn prediction_clear_while_composing_redraws_native_panel() {
        use super::{prediction_update_action, PredictionUpdateAction};
        let mut native = keytao_core::ImeState::empty();
        native.preedit = "nihk".into();
        native.candidates = vec![keytao_core::Candidate {
            text: "你好".into(),
            ..keytao_core::Candidate::default()
        }];
        assert_eq!(
            prediction_update_action(&native, true),
            PredictionUpdateAction::Redraw
        );
        assert_eq!(
            prediction_update_action(&native, false),
            PredictionUpdateAction::None
        );
        assert_eq!(
            prediction_update_action(&keytao_core::ImeState::empty(), true),
            PredictionUpdateAction::Hide
        );
    }

    #[test]
    fn xim_baseline_caret_clears_line_height_when_placed_above() {
        use super::xim_caret_rect;
        use crate::panel::{x11_panel_position_with_options, MonitorRect};
        let monitor = MonitorRect {
            x: 0,
            y: 0,
            width: 1920,
            height: 1080,
        };
        // Baseline at y = 300 with 24 px line height covers [276..300].
        let (origin, height) = xim_caret_rect((400, 300), 24);
        assert_eq!((origin, height), ((400, 276), 24));
        let (_, wy) = x11_panel_position_with_options(
            origin,
            height,
            (240, 108),
            24,
            0,
            true,
            monitor,
            8,
            4,
        );
        let visible_bottom = wy + 108 - 24;
        assert_eq!(visible_bottom, 276 - 4);
    }

    #[test]
    fn xim_prediction_never_shows_inline_correction_but_keeps_suggestions() {
        use super::{prediction_update_action, PredictionUpdateAction};
        let mut correction = keytao_core::ImeState::empty();
        correction.prediction = true;
        correction.candidates = vec![keytao_core::Candidate {
            text: "格式".into(),
            replace: Some("格试".into()),
            delete_chars: Some(4),
            replace_tail: Some("格试文本".into()),
            commit_text: Some("格式文本".into()),
            ..keytao_core::Candidate::default()
        }];
        assert_eq!(
            prediction_update_action(&correction, false),
            PredictionUpdateAction::None,
            "XIM has no surrounding text and must not show inline corrections"
        );

        let mut suggestion = keytao_core::ImeState::empty();
        suggestion.prediction = true;
        suggestion.candidates = vec![keytao_core::Candidate {
            text: "继续".into(),
            ..keytao_core::Candidate::default()
        }];
        assert_eq!(
            prediction_update_action(&suggestion, false),
            PredictionUpdateAction::Redraw,
            "pure additive suggestions remain shown on XIM"
        );
    }

    #[test]
    fn destroy_notify_entry_point_cancels_focus_and_client_windows_and_restores_masks() {
        use super::{
            dispatch_x11_destroy_event, end_voice_for_destroyed_window_core, X11DestroySink,
        };
        use crate::{
            voice::{DaemonVoice, FieldId, ToggleOutcome},
            voice_wiring::{X11VoiceState, X11WindowWatchState},
        };
        use std::collections::HashMap;
        use x11rb::protocol::{
            xproto::{DestroyNotifyEvent, EventMask},
            Event,
        };

        struct FakeDestroyHandler<'a> {
            voice_state: X11VoiceState,
            watches: X11WindowWatchState,
            controller: &'a DaemonVoice,
            masks: std::cell::RefCell<HashMap<u32, u32>>,
            bars_hidden: usize,
        }

        impl X11DestroySink for FakeDestroyHandler<'_> {
            fn end_voice_for_destroyed_window(&mut self, window: u32) {
                let masks = &self.masks;
                if end_voice_for_destroyed_window_core(
                    &mut self.voice_state,
                    &mut self.watches,
                    window,
                    self.controller,
                    |win, prev| {
                        masks.borrow_mut().insert(win, prev);
                    },
                ) {
                    self.bars_hidden += 1;
                }
            }
        }

        let dir = std::env::temp_dir().join(format!(
            "keytao-x11-b4-test-{}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let helper = crate::voice::test_fake_helper(&dir, None);
        let controller = DaemonVoice::with_resolvers(
            move || Some(helper.clone()),
            || Some(std::path::PathBuf::from("/fake/model.gguf")),
            || true,
        );

        let structure_notify = u32::from(EventMask::STRUCTURE_NOTIFY);
        let property_change = u32::from(EventMask::PROPERTY_CHANGE);
        let field = FieldId::X11 {
            client_win: 0x100,
            focus_win: 0x200,
            im_id: 1,
            ic_id: 1,
            seq: 1,
        };

        // 1. Destroying focus_win (0x200) via real Event::DestroyNotify cancels
        //    dictation and restores client_win (0x100)'s earlier event mask.
        assert!(matches!(
            controller.on_voice_toggle(field, true, true),
            ToggleOutcome::Handled(_)
        ));
        assert!(controller.is_active_for(field));

        let mut handler = FakeDestroyHandler {
            voice_state: X11VoiceState {
                owner_field: Some(field),
                ..Default::default()
            },
            watches: X11WindowWatchState::default(),
            controller: &controller,
            masks: std::cell::RefCell::new(HashMap::from([
                (0x100, property_change),
                (0x200, 0),
            ])),
            bars_hidden: 0,
        };
        handler.watches.watch_windows(
            &[0x100, 0x200],
            structure_notify,
            |w| handler.masks.borrow().get(&w).copied(),
            |w, m| {
                handler.masks.borrow_mut().insert(w, m);
            },
        );
        assert_eq!(
            handler.masks.borrow()[&0x100],
            property_change | structure_notify
        );
        assert_eq!(handler.masks.borrow()[&0x200], structure_notify);

        // Unrelated window destroy does nothing.
        dispatch_x11_destroy_event(
            &Event::DestroyNotify(DestroyNotifyEvent {
                response_type: 17,
                sequence: 1,
                event: 0x999,
                window: 0x999,
            }),
            &mut handler,
        );
        assert!(controller.is_active_for(field));
        assert_eq!(handler.bars_hidden, 0);

        // focus_win destroy cancels immediately and restores client_win's mask.
        dispatch_x11_destroy_event(
            &Event::DestroyNotify(DestroyNotifyEvent {
                response_type: 17,
                sequence: 2,
                event: 0x200,
                window: 0x200,
            }),
            &mut handler,
        );
        assert!(!controller.is_active_for(field));
        assert_eq!(handler.bars_hidden, 1);
        assert_eq!(handler.masks.borrow()[&0x100], property_change);

        // 2. Destroying client_win (0x100) also cancels and restores focus_win's mask.
        assert!(matches!(
            controller.on_voice_toggle(field, true, true),
            ToggleOutcome::Handled(_)
        ));
        handler.voice_state.owner_field = Some(field);
        handler.masks.borrow_mut().insert(0x200, property_change);
        handler.watches.watch_windows(
            &[0x100, 0x200],
            structure_notify,
            |w| handler.masks.borrow().get(&w).copied(),
            |w, m| {
                handler.masks.borrow_mut().insert(w, m);
            },
        );
        dispatch_x11_destroy_event(
            &Event::DestroyNotify(DestroyNotifyEvent {
                response_type: 17,
                sequence: 3,
                event: 0x100,
                window: 0x100,
            }),
            &mut handler,
        );
        assert!(!controller.is_active_for(field));
        assert_eq!(handler.bars_hidden, 2);
        assert_eq!(handler.masks.borrow()[&0x200], property_change);

        controller.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn r3_bypass_hides_panel_for_unfocused_habit_but_not_composition() {
        let mut unfocused_habit = keytao_core::ImeState::empty();
        unfocused_habit.prediction = true;
        unfocused_habit.prediction_source = Some(keytao_core::PredictionSource::Habit);
        unfocused_habit.cloud_focused = false;
        unfocused_habit.candidates.push(keytao_core::Candidate {
            text: "下午".into(),
            comment: None,
            ..keytao_core::Candidate::default()
        });
        assert!(super::should_hide_panel_on_bypass(&unfocused_habit));

        let mut focused_habit = unfocused_habit.clone();
        focused_habit.cloud_focused = true;
        assert!(!super::should_hide_panel_on_bypass(&focused_habit));

        let mut composing = keytao_core::ImeState::empty();
        composing.preedit = "mt".into();
        assert!(!super::should_hide_panel_on_bypass(&composing));
    }
}
