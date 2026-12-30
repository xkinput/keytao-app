//! Pure panel placement, upload-cache signature, interactive hit-region, and
//! card-entrance helpers. Free of Win32 types so they can be unit-tested on
//! macOS as well as Windows.

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ScreenRect {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ScreenPoint {
    pub x: i32,
    pub y: i32,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct UploadGeometry {
    pub width: u32,
    pub height: u32,
    pub shadow_inset: u32,
    pub native_x: i32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PanelUploadSignature {
    pub model: u64,
    pub position: (i32, i32),
    pub scale: u32,
    pub theme: u64,
    pub focus: (bool, Option<usize>, bool, bool),
}

pub fn can_skip_panel_upload(
    visible: bool,
    animating: bool,
    previous: Option<PanelUploadSignature>,
    next: PanelUploadSignature,
) -> bool {
    visible && !animating && previous == Some(next)
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PopupPlacement {
    pub position: ScreenPoint,
    pub placed_above: bool,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SurfaceState {
    pub position: ScreenPoint,
    pub width: u32,
    pub height: u32,
    pub placed_above: bool,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SurfaceFrame {
    pub window_pos: ScreenPoint,
    pub surface_width: u32,
    pub surface_height: u32,
    pub content_offset: (u32, u32),
    pub placed_above: bool,
    pub moved: bool,
    pub resized: bool,
}

impl SurfaceFrame {
    pub fn state(&self) -> SurfaceState {
        SurfaceState {
            position: self.window_pos,
            width: self.surface_width,
            height: self.surface_height,
            placed_above: self.placed_above,
        }
    }
}

pub const SURFACE_WIDTH_STEP_LOGICAL: f32 = 256.0;
pub const SURFACE_MIN_WIDTH_LOGICAL: f32 = 768.0;
pub const SURFACE_HEIGHT_STEP_LOGICAL: f32 = 64.0;
pub const SURFACE_MIN_HEIGHT_LOGICAL: f32 = 192.0;
pub const COMPOSING_LOADING_HOLD_MS: u64 = 150;

pub const CARET_RETRY_TIMER_ID: usize = 2;
pub const DEPLOYMENT_HINT_TIMER_ID: usize = 4;
pub const DEFERRED_KEY_TIMER_ID: usize = 5;
pub const PREDICTION_POLL_TIMER_ID: usize = 6;
pub const VOICE_MENU_START_TIMER_ID: usize = 8;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LiveWindowTimers {
    pub prediction_poll: bool,
    pub caret_retry_delay_ms: Option<u32>,
    pub caret_retry_active: bool,
    pub deployment_hint: bool,
    pub deferred_keys: bool,
    pub voice_menu_start: bool,
}

/// Ordered list of `(timer_id, interval_ms, is_live)` shared by initial arming
/// and re-arming when `CandidateWindow::ensure_window()` replaces the HWND.
pub fn managed_window_timers(live: LiveWindowTimers) -> [(usize, Option<u32>, bool); 5] {
    [
        (PREDICTION_POLL_TIMER_ID, Some(50), live.prediction_poll),
        (
            CARET_RETRY_TIMER_ID,
            live.caret_retry_delay_ms,
            live.caret_retry_active,
        ),
        (DEPLOYMENT_HINT_TIMER_ID, Some(250), live.deployment_hint),
        (DEFERRED_KEY_TIMER_ID, Some(25), live.deferred_keys),
        (VOICE_MENU_START_TIMER_ID, Some(25), live.voice_menu_start),
    ]
}

fn round_up_step(value: u32, step: u32) -> u32 {
    if step <= 1 || value == 0 {
        return value;
    }
    value.saturating_add(step - 1) / step * step
}

/// Place the layered popup window inside `work` and report whether the bar was
/// placed above the caret (`placed_above`).
#[allow(clippy::too_many_arguments)]
pub fn popup_placement(
    work: ScreenRect,
    anchor_x: i32,
    anchor_top: i32,
    anchor_bottom: i32,
    width: u32,
    height: u32,
    gap: i32,
    shadow_inset: u32,
    native_x: i32,
    prefer_above: bool,
) -> PopupPlacement {
    let inset = shadow_inset as i32;
    let max_x = (work.right - width as i32).max(work.left);
    let x = (anchor_x - inset - native_x).clamp(work.left, max_x);
    let below = anchor_bottom + gap - inset;
    let above = anchor_top - height as i32 - gap + inset;
    let (raw_y, placed_above) = if prefer_above {
        if above >= work.top {
            (above, true)
        } else {
            (below, false)
        }
    } else if below + height as i32 <= work.bottom {
        (below, false)
    } else {
        (above, true)
    };
    let y = raw_y.clamp(work.top, (work.bottom - height as i32).max(work.top));
    PopupPlacement {
        position: ScreenPoint { x, y },
        placed_above,
    }
}

/// Place the layered popup window inside `work`:
/// - keeps the native panel's left edge (or the card's left edge when no native
///   panel is shown) at `anchor_x`, shifted left by `native_x` when the card is
///   wider than the native panel,
/// - places below `anchor_bottom + gap` by default and flips above
///   `anchor_top - gap` when it would overflow `work.bottom`; when
///   `prefer_above` is set (inline correction), places above `anchor_top - gap`
///   whenever there is room inside `work.top`,
/// - clamps to `work` on all four edges (matching macOS `CandidatePanel`).
#[allow(dead_code, clippy::too_many_arguments)]
pub fn popup_position(
    work: ScreenRect,
    anchor_x: i32,
    anchor_top: i32,
    anchor_bottom: i32,
    width: u32,
    height: u32,
    gap: i32,
    shadow_inset: u32,
    native_x: i32,
    prefer_above: bool,
) -> ScreenPoint {
    popup_placement(
        work,
        anchor_x,
        anchor_top,
        anchor_bottom,
        width,
        height,
        gap,
        shadow_inset,
        native_x,
        prefer_above,
    )
    .position
}

/// Plan a grow-only stepped layered surface frame around the desired content
/// rectangle `(content_pos, content_w, content_h)`.
///
/// While visible (`prev.is_some()`), the surface never shrinks and keeps its
/// window origin whenever the new content still fits inside the existing window
/// rectangle. For bars placed above the caret, the lower edge is anchored so
/// height changes grow upward inside the transparent buffer without moving or
/// resizing the HWND.
#[allow(clippy::too_many_arguments)]
pub fn plan_surface_frame(
    prev: Option<SurfaceState>,
    work: ScreenRect,
    content_pos: ScreenPoint,
    content_w: u32,
    content_h: u32,
    scale: f32,
    placed_above: bool,
    stepped: bool,
) -> SurfaceFrame {
    if !stepped {
        let moved = prev.is_none_or(|p| p.position != content_pos);
        let resized = prev.is_none_or(|p| p.width != content_w || p.height != content_h);
        return SurfaceFrame {
            window_pos: content_pos,
            surface_width: content_w,
            surface_height: content_h,
            content_offset: (0, 0),
            placed_above,
            moved,
            resized,
        };
    }

    let s = if scale.is_finite() && scale > 0.0 {
        scale
    } else {
        1.0
    };
    let work_w = (work.right - work.left).max(1) as u32;
    let work_h = (work.bottom - work.top).max(1) as u32;
    let w_step = (SURFACE_WIDTH_STEP_LOGICAL * s).round().max(64.0) as u32;
    let min_w = (SURFACE_MIN_WIDTH_LOGICAL * s).round().max(64.0) as u32;
    let h_step = (SURFACE_HEIGHT_STEP_LOGICAL * s).round().max(32.0) as u32;
    let min_h = (SURFACE_MIN_HEIGHT_LOGICAL * s).round().max(32.0) as u32;

    let target_w = round_up_step(content_w.max(min_w), w_step)
        .min(work_w)
        .max(content_w);
    let target_h = round_up_step(content_h.max(min_h), h_step)
        .min(work_h)
        .max(content_h);

    let surf_w = prev
        .map_or(target_w, |p| p.width.max(target_w))
        .min(work_w)
        .max(content_w);
    let surf_h = prev
        .map_or(target_h, |p| p.height.max(target_h))
        .min(work_h)
        .max(content_h);

    let raw_min_x = work.left.max(content_pos.x + content_w as i32 - surf_w as i32);
    let raw_max_x = content_pos.x.min((work.right - surf_w as i32).max(work.left));
    let (min_x, max_x) = if raw_min_x <= raw_max_x {
        (raw_min_x, raw_max_x)
    } else {
        (raw_max_x, raw_min_x)
    };
    let win_x = match prev {
        Some(p) if p.position.x >= min_x && p.position.x <= max_x => p.position.x,
        _ => content_pos.x.clamp(min_x, max_x),
    };

    let raw_min_y = work.top.max(content_pos.y + content_h as i32 - surf_h as i32);
    let raw_max_y = content_pos.y.min((work.bottom - surf_h as i32).max(work.top));
    let (min_y, max_y) = if raw_min_y <= raw_max_y {
        (raw_min_y, raw_max_y)
    } else {
        (raw_max_y, raw_min_y)
    };
    let win_y = match prev {
        Some(p)
            if p.placed_above == placed_above
                && p.position.y >= min_y
                && p.position.y <= max_y =>
        {
            p.position.y
        }
        _ if placed_above => min_y,
        _ => max_y,
    };

    let window_pos = ScreenPoint { x: win_x, y: win_y };
    let content_ox = (content_pos.x - win_x)
        .clamp(0, surf_w.saturating_sub(content_w) as i32) as u32;
    let content_oy = (content_pos.y - win_y)
        .clamp(0, surf_h.saturating_sub(content_h) as i32) as u32;
    let moved = prev.is_none_or(|p| p.position != window_pos);
    let resized = prev.is_none_or(|p| p.width != surf_w || p.height != surf_h);

    SurfaceFrame {
        window_pos,
        surface_width: surf_w,
        surface_height: surf_h,
        content_offset: (content_ox, content_oy),
        placed_above,
        moved,
        resized,
    }
}

/// Shift candidate hit areas into window client coordinates when the rendered
/// panel is blitted at `(ox, oy)` inside a larger transparent surface.
pub fn offset_hit_areas(hit_areas: &mut keytao_theme::panel_hit::PanelHitAreas, ox: f32, oy: f32) {
    if ox == 0.0 && oy == 0.0 {
        return;
    }
    for rect in &mut hit_areas.candidates {
        if rect.width > 0.0 && rect.height > 0.0 {
            rect.x += ox;
            rect.y += oy;
        }
    }
    if let Some(rect) = &mut hit_areas.previous_page {
        rect.x += ox;
        rect.y += oy;
    }
    if let Some(rect) = &mut hit_areas.next_page {
        rect.x += ox;
        rect.y += oy;
    }
}

/// Shift `WM_NCHITTEST` interactive hit boxes into window client coordinates.
pub fn offset_interactive_rects(rects: &mut [(f32, f32, f32, f32)], ox: f32, oy: f32) {
    if ox == 0.0 && oy == 0.0 {
        return;
    }
    for (x, y, _, _) in rects.iter_mut() {
        *x += ox;
        *y += oy;
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VisibleWindowAbove {
    None,
    Window(usize),
    /// Walk reached its window-count cap without confirming the top of Z-order.
    LimitReached,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TopmostDecision {
    pub call_set_window_pos: bool,
    pub show_window: bool,
    pub next_ceiling: Option<usize>,
}

/// Decide whether `SetWindowPos(HWND_TOPMOST)` is needed right now.
///
/// Only re-asserts topmost when the window was not yet visible, its owner
/// changed, `WS_EX_TOPMOST` was stripped, a new visible window appeared above
/// our recorded higher-band ceiling (e.g. an Electron/CEF topmost popover), or
/// the Z-order walk hit its scan limit without reaching the top.
pub fn decide_raise_topmost(
    was_visible: bool,
    owner_changed: bool,
    has_topmost_style: bool,
    first_visible_above: VisibleWindowAbove,
    recorded_ceiling: Option<usize>,
) -> TopmostDecision {
    let observed = match first_visible_above {
        VisibleWindowAbove::Window(above) => Some(above),
        VisibleWindowAbove::None | VisibleWindowAbove::LimitReached => None,
    };
    if !was_visible || owner_changed || !has_topmost_style {
        return TopmostDecision {
            call_set_window_pos: true,
            show_window: !was_visible,
            next_ceiling: observed,
        };
    }
    match first_visible_above {
        VisibleWindowAbove::None => TopmostDecision {
            call_set_window_pos: false,
            show_window: false,
            next_ceiling: None,
        },
        VisibleWindowAbove::Window(above) if Some(above) == recorded_ceiling => TopmostDecision {
            call_set_window_pos: false,
            show_window: false,
            next_ceiling: recorded_ceiling,
        },
        VisibleWindowAbove::Window(above) => TopmostDecision {
            call_set_window_pos: true,
            show_window: false,
            next_ceiling: Some(above),
        },
        VisibleWindowAbove::LimitReached => TopmostDecision {
            call_set_window_pos: true,
            show_window: false,
            next_ceiling: None,
        },
    }
}

/// Compute the `(left, top, right, bottom)` dirty rectangle covering both the
/// previously blitted content box (cleared to transparent) and the new box.
pub fn dirty_rect_for_blit(
    prev: Option<(u32, u32, u32, u32)>,
    next: (u32, u32, u32, u32),
) -> (u32, u32, u32, u32) {
    let (nx, ny, nw, nh) = next;
    let nr = nx.saturating_add(nw);
    let nb = ny.saturating_add(nh);
    match prev {
        Some((ox, oy, ow, oh)) if ow > 0 && oh > 0 => (
            ox.min(nx),
            oy.min(ny),
            ox.saturating_add(ow).max(nr),
            oy.saturating_add(oh).max(nb),
        ),
        _ => (nx, ny, nr, nb),
    }
}

/// Run a layered-window upload, falling back immediately to a full upload
/// (`use_dirty = false`) when a dirty-rect upload fails. If that full retry
/// succeeds, `force_full_upload` is latched for this window so later frames go
/// straight to full uploads without destroying the popup on every key.
pub fn run_layered_upload<E, F>(
    force_full_upload: &mut bool,
    can_use_dirty: bool,
    mut try_upload: F,
) -> Result<(), E>
where
    F: FnMut(bool) -> Result<(), E>,
{
    let use_dirty = !*force_full_upload && can_use_dirty;
    match try_upload(use_dirty) {
        Ok(()) => Ok(()),
        Err(_) if use_dirty => {
            let full = try_upload(false);
            if full.is_ok() {
                *force_full_upload = true;
            }
            full
        }
        Err(err) => Err(err),
    }
}

/// Holds back a transient composing-only AI loading pill briefly after key
/// presses so rapid typing never makes the native bar jump up and down per key,
/// while post-commit loading and real AI results appear immediately.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ComposingLoadingGate {
    pending_since_ms: Option<u64>,
}

impl ComposingLoadingGate {
    pub fn reset(&mut self) {
        self.pending_since_ms = None;
    }

    pub fn resolve(
        &mut self,
        shows_native: bool,
        raw_loading_only: bool,
        had_visible_card: bool,
        now_ms: u64,
    ) -> bool {
        if !raw_loading_only {
            self.pending_since_ms = None;
            return false;
        }
        if !shows_native || had_visible_card {
            self.pending_since_ms = None;
            return true;
        }
        let since = *self.pending_since_ms.get_or_insert(now_ms);
        now_ms.saturating_sub(since) >= COMPOSING_LOADING_HOLD_MS
    }
}

/// When the panel is already visible on screen and `resolve_caret` only found a
/// real viewport/window corner fallback (never a clipped caret), keep the last
/// shown caret only if the owner window is the same and the held position still
/// lies inside the current viewport or client area.
pub fn prefer_last_shown_over_corner_fallback(
    panel_visible: bool,
    resolved_is_corner_fallback: bool,
    shown_owner: usize,
    current_owner: usize,
    shown_pos: ScreenPoint,
    current_area: Option<ScreenRect>,
) -> bool {
    if !panel_visible
        || !resolved_is_corner_fallback
        || shown_owner == 0
        || shown_owner != current_owner
    {
        return false;
    }
    let Some(area) = current_area else {
        return false;
    };
    shown_pos.x >= area.left
        && shown_pos.x <= area.right
        && shown_pos.y >= area.top
        && shown_pos.y <= area.bottom
}

/// True when `(x, y)` falls inside one of the visible panel/card boxes.
/// Gaps, shadow halos, and empty areas beside the narrower box return false so
/// `WM_NCHITTEST` lets clicks pass through (`HTTRANSPARENT`).
pub fn point_in_boxes(boxes: &[(f32, f32, f32, f32)], x: f64, y: f64) -> bool {
    let (x, y) = (x as f32, y as f32);
    boxes
        .iter()
        .any(|&(bx, by, bw, bh)| x >= bx && x < bx + bw && y >= by && y < by + bh)
}

/// Rule 11: card entrance runs only when the card appears beside a visible
/// native panel, not when animations are disabled or nothing appears.
pub fn should_start_card_entrance(
    shows_card: bool,
    shows_native: bool,
    had_visible_card: bool,
    animations_enabled: bool,
) -> bool {
    shows_card && shows_native && !had_visible_card && animations_enabled
}

/// Do not run the multi-frame slide entrance animation for a transient loading
/// pill; only animate when actual AI suggestions appear beside the native bar.
pub fn should_start_card_entrance_for_parts(
    shows_card: bool,
    shows_native: bool,
    loading_only: bool,
    had_visible_card: bool,
    animations_enabled: bool,
) -> bool {
    !loading_only
        && should_start_card_entrance(shows_card, shows_native, had_visible_card, animations_enabled)
}

/// Rule 11 / reduced motion: loading sparkle only twinkles when animations are enabled.
pub fn should_animate_loading_sparkle(loading_only: bool, animations_enabled: bool) -> bool {
    loading_only && animations_enabled
}

/// Clamp `ITfRange::GetText` count against the stack buffer length.
/// Returns `None` when a buggy host reports more UTF-16 units than fit in the
/// buffer so callers ignore the corrupt read without panicking.
pub fn clamp_utf16_fetched(fetched: u32, buf_len: usize) -> Option<usize> {
    let count = fetched as usize;
    (count <= buf_len).then_some(count)
}

/// AppKit's attributed-string foreground alpha curve (`1 - (1 - a)^2`),
/// matching macOS rendered contrast on muted preedit carets (`0.35 -> 0.5775`)
/// and correction strikethroughs (`0.88 -> 0.9856`).
#[allow(dead_code)]
pub fn effective_appkit_alpha(base_alpha: u8) -> u8 {
    (keytao_theme::ai_card::muted_span_opacity(f32::from(base_alpha) / 255.0) * 255.0).round() as u8
}

/// Vector preedit caret bar `(x, y, width, height)` matching macOS SF Pro `|`
/// geometry relative to `baseline` and `font_size`.
#[allow(dead_code)]
pub fn preedit_caret_rect(
    x: f32,
    advance: f32,
    baseline: f32,
    font_size: f32,
) -> (f32, f32, f32, f32) {
    keytao_theme::ai_card::preedit_caret_rect(x, advance, baseline, font_size)
}

/// Crossed-out red line RGBA matching macOS `NSColor.systemRed.withAlphaComponent(0.88)`
/// over the selected pill (`(255, 66, 69)` at effective alpha `251/255`).
#[allow(dead_code)]
pub fn correction_strikethrough_rgba() -> [u8; 4] {
    let c = keytao_theme::ai_card::CORRECTION_STRIKE_COLOR;
    [c.red, c.green, c.blue, c.alpha]
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TailShiftStatus {
    Full,
    Shorter,
    Empty,
}

/// Classify the result of `ITfRange::ShiftStart(ec, -requested_utf16, &mut shifted)`
/// when verifying an inline correction tail before the caret.
///
/// Only `shifted == 0 && !has_following_text` classifies as `Empty` (host has
/// zero TSF text). Any shorter shift, zero shift at the start of a non-empty
/// document, or corrupt out-of-range shift classifies as `Shorter`.
pub fn classify_tail_shift(
    requested_utf16: usize,
    shifted: i32,
    has_following_text: bool,
) -> TailShiftStatus {
    let want = -(requested_utf16 as i32);
    if shifted == want {
        TailShiftStatus::Full
    } else if shifted == 0 && !has_following_text {
        TailShiftStatus::Empty
    } else {
        TailShiftStatus::Shorter
    }
}

/// Rule (a) text read-back verification: returns true only when `GetText`
/// succeeded, returned a valid length matching `expected`, and every UTF-16
/// code unit matches `expected`. A failed, empty, truncated, or corrupt-length
/// read is never considered verified.
pub fn verify_tsf_read_utf16(read_ok: bool, fetched: u32, buf: &[u16], expected: &[u16]) -> bool {
    if !read_ok || expected.is_empty() || fetched == 0 {
        return false;
    }
    clamp_utf16_fetched(fetched, buf.len())
        .is_some_and(|len| len == expected.len() && buf[..len] == expected[..])
}

/// Live caret measurement methods usable for rule (b) no-TSF-text verification.
/// Cached, viewport, and window fallbacks are intentionally excluded because an
/// unknown caret position counts as moved.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CaretMeasurementSource {
    Probe,
    System,
    Accessibility,
}

/// Caret position recorded when a correction card was shown, together with the
/// context, keyboard-focus window (`GetGUIThreadInfo().hwndFocus`), and input
/// generation active at that moment.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ShownCorrectionAnchor {
    pub context_raw: usize,
    pub owner_hwnd: usize,
    pub focus_hwnd: usize,
    pub input_generation: u64,
    pub caret: Option<(CaretMeasurementSource, i32, i32, i32)>,
}

/// Result of attempting to verify and replace surrounding text through TSF.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SurroundingReplaceOutcome {
    /// Verified text before a collapsed caret in TSF and replaced it via `SetText`.
    Replaced,
    /// TSF exposed a readable document/selection and replacement must abort
    /// (non-empty selection, fewer/different/unverifiable chars, or failed `SetText`).
    /// Never fall back to synthetic Backspaces.
    Aborted,
    /// Host exposes no TSF text at all; eligible for synthetic Backspaces only
    /// when rule (b) holds.
    NoHostText,
}

/// Rule (b) gate for `send_atomic_backspace_and_unicode`: allow synthetic
/// Backspace + Unicode replacement only when the host gives no TSF text at all,
/// the card was shown in this same context, keyboard-focus window, and input
/// generation with a known live caret, and re-measuring the caret the same way
/// right now produces the exact same `(x, top, bottom)` position. An unknown
/// caret or unknown focus window counts as moved.
pub fn allows_no_text_fallback(
    outcome: SurroundingReplaceOutcome,
    shown: Option<ShownCorrectionAnchor>,
    current_context_raw: usize,
    current_focus_hwnd: usize,
    current_input_generation: u64,
    current_caret: Option<(CaretMeasurementSource, i32, i32, i32)>,
) -> bool {
    if outcome != SurroundingReplaceOutcome::NoHostText {
        return false;
    }
    let Some(shown) = shown else {
        return false;
    };
    let Some(shown_caret) = shown.caret else {
        return false;
    };
    let Some(current_caret) = current_caret else {
        return false;
    };
    shown.context_raw == current_context_raw
        && shown.focus_hwnd != 0
        && shown.focus_hwnd == current_focus_hwnd
        && shown.input_generation == current_input_generation
        && shown_caret == current_caret
}

/// Decision for a redraw or reposition update with respect to `shown_correction_anchor`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AnchorRedrawDecision {
    /// No active correction card is shown; drop any stored anchor.
    ClearAnchor,
    /// Store or keep this anchor (first appearance, fill-in from `caret: None`
    /// in the same `input_generation`, or unchanged caret on redraw/reposition).
    Keep(ShownCorrectionAnchor),
    /// A redraw or reposition measured a different live caret or focus window
    /// than the established anchor: end the correction (hide card and clear context).
    EndCorrection,
}

/// Pure rule ("redraw -> what happens to the anchor"):
/// - Written once when no anchor exists yet; a redraw never overwrites an
///   established anchor with a new position.
/// - When the initial measurement had no position (`caret == None`), the first
///   later live measurement in the same `context_raw` and `input_generation`
///   fills it.
/// - When a redraw or reposition measures a different live caret (or different
///   keyboard-focus window) than an established anchor, return `EndCorrection`.
#[allow(clippy::too_many_arguments)]
pub fn decide_anchor_on_redraw(
    existing: Option<ShownCorrectionAnchor>,
    has_active_correction: bool,
    card_shown: bool,
    context_raw: usize,
    owner_hwnd: usize,
    focus_hwnd: usize,
    input_generation: u64,
    measured_caret: Option<(CaretMeasurementSource, i32, i32, i32)>,
) -> AnchorRedrawDecision {
    if !has_active_correction || !card_shown {
        return AnchorRedrawDecision::ClearAnchor;
    }
    let Some(prev) = existing else {
        return AnchorRedrawDecision::Keep(ShownCorrectionAnchor {
            context_raw,
            owner_hwnd,
            focus_hwnd,
            input_generation,
            caret: measured_caret,
        });
    };
    if prev.input_generation != input_generation || prev.context_raw != context_raw {
        return AnchorRedrawDecision::Keep(ShownCorrectionAnchor {
            context_raw,
            owner_hwnd,
            focus_hwnd,
            input_generation,
            caret: measured_caret,
        });
    }
    if prev.focus_hwnd != 0 && focus_hwnd != 0 && prev.focus_hwnd != focus_hwnd {
        return AnchorRedrawDecision::EndCorrection;
    }
    match (prev.caret, measured_caret) {
        (None, Some(caret)) => AnchorRedrawDecision::Keep(ShownCorrectionAnchor {
            caret: Some(caret),
            focus_hwnd: if prev.focus_hwnd != 0 {
                prev.focus_hwnd
            } else {
                focus_hwnd
            },
            owner_hwnd: if prev.owner_hwnd != 0 {
                prev.owner_hwnd
            } else {
                owner_hwnd
            },
            ..prev
        }),
        (None, None) | (Some(_), None) => AnchorRedrawDecision::Keep(prev),
        (Some(prev_caret), Some(now_caret)) => {
            if prev_caret == now_caret
                || (prev_caret.1 == now_caret.1
                    && prev_caret.2 == now_caret.2
                    && prev_caret.3 == now_caret.3)
            {
                AnchorRedrawDecision::Keep(prev)
            } else {
                AnchorRedrawDecision::EndCorrection
            }
        }
    }
}

/// Pure decision ("key answer -> what happens to the correction") for
/// `OnTestKeyDown` and `OnKeyDown`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PassedThroughKeyAction {
    /// Key was eaten by the IME, is our own synthetic input, or is a lone
    /// modifier press: leave active predictions/corrections untouched.
    Keep,
    /// Key returned FALSE and went to the application: notify core, drop the
    /// anchor and pending accessible correction, and hide the card.
    EndCorrection,
}

pub fn decide_key_passthrough_action(
    eaten: bool,
    is_synthetic: bool,
    is_lone_modifier: bool,
) -> PassedThroughKeyAction {
    if eaten || is_synthetic || is_lone_modifier {
        PassedThroughKeyAction::Keep
    } else {
        PassedThroughKeyAction::EndCorrection
    }
}

/// Gate for forwarding `key_left_to_application` over the engine pipe.
///
/// Sends at most one notification after something was committed or a prediction
/// was requested or shown, so plain English typing produces zero IPC traffic and
/// a single key whose `OnTestKeyDown` and `OnKeyDown` both answer `FALSE`
/// produces at most one message.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PredictionNotificationGate {
    prediction_may_exist: bool,
    last_notified_key: Option<(u16, isize)>,
}

impl PredictionNotificationGate {
    pub fn mark_possible(&mut self) {
        self.prediction_may_exist = true;
        self.last_notified_key = None;
    }

    pub fn ensure_possible(&mut self) {
        self.prediction_may_exist = true;
    }

    pub fn clear(&mut self) {
        self.prediction_may_exist = false;
        self.last_notified_key = None;
    }

    pub fn on_key_eaten(&mut self) {
        self.last_notified_key = None;
    }

    pub fn should_notify_key_left(&mut self, vk: u16, lparam: isize) -> bool {
        if !self.prediction_may_exist || self.last_notified_key == Some((vk, lparam)) {
            return false;
        }
        self.prediction_may_exist = false;
        self.last_notified_key = Some((vk, lparam));
        true
    }
}

/// True when `GetTextExt` of a wrong word precedes the caret either on the same
/// line (`rect_left < caret_x - 2`) or on an earlier wrapped line
/// (`rect_top < caret_top - 2`).
pub fn word_rect_precedes_caret(
    rect_left: i32,
    rect_top: i32,
    caret_x: i32,
    caret_top: i32,
) -> bool {
    rect_top < caret_top - 2 || rect_left < caret_x - 2
}

/// Keep the estimated left-shifted correction anchor on the caret's own monitor
/// so `MonitorFromPoint` never resolves an adjacent monitor to the left.
pub fn clamped_estimated_anchor_x(
    caret_x: i32,
    shift: i32,
    monitor_left: i32,
    monitor_right: i32,
) -> i32 {
    let max_x = monitor_right.saturating_sub(1).max(monitor_left);
    caret_x.saturating_sub(shift).clamp(monitor_left, max_x)
}

/// Estimated horizontal advance of `text` at `line_height` when the host cannot
/// report an exact character rectangle (mirrors macOS `InlineCorrection.estimatedAdvance`).
pub fn estimated_text_advance(text: &str, line_height: f32) -> f32 {
    let base = line_height.clamp(12.0, 36.0);
    text.chars()
        .map(|ch| {
            if is_cjk_scalar(ch) {
                base * 0.90
            } else {
                base * 0.52
            }
        })
        .sum()
}

/// Verify that text read before the caret still matches `expected`, ignoring
/// zero-width spaces (`U+200B`) inserted by some editors (mirrors macOS
/// `InlineCorrection.matches`).
pub fn correction_tail_matches(actual: Option<&str>, expected: &str) -> bool {
    let Some(actual) = actual else {
        return true;
    };
    let cleaned: String = actual.chars().filter(|&ch| ch != '\u{200B}').collect();
    if cleaned.is_empty() {
        return true;
    }
    cleaned == expected
}

fn is_cjk_scalar(ch: char) -> bool {
    matches!(
        ch as u32,
        0x3400..=0x4DBF
            | 0x4E00..=0x9FFF
            | 0xF900..=0xFAFF
            | 0x20000..=0x2FA1F
            | 0x3000..=0x303F
            | 0xFF00..=0xFFEF
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn work() -> ScreenRect {
        ScreenRect {
            left: 8,
            top: 8,
            right: 1912,
            bottom: 1072,
        }
    }

    #[test]
    fn native_panel_stays_at_caret_when_card_is_wider() {
        let inset = 24u32;
        let native_x = 140i32; // card is 140px wider than native panel
        let pos = popup_position(work(), 500, 280, 300, 488, 180, 4, inset, native_x, false);
        // Native panel left edge = window.x + inset + native_x == caret_x (500).
        assert_eq!(pos.x + inset as i32 + native_x, 500);
        assert_eq!(pos.y + inset as i32, 304);
    }

    #[test]
    fn screen_edges_clamp_without_overflowing_work_area() {
        let w = work();
        // Near left edge with wider card: clamps to work.left.
        let left = popup_position(w, 60, 200, 220, 480, 160, 4, 24, 200, false);
        assert_eq!(left.x, w.left);
        // Near right edge: clamps to work.right - width.
        let right = popup_position(w, 1850, 200, 220, 480, 160, 4, 24, 0, false);
        assert_eq!(right.x + 480, w.right);
        // Near bottom edge: flips above anchor_top.
        let flipped = popup_position(w, 500, 980, 1000, 300, 160, 4, 24, 0, false);
        assert_eq!(flipped.y + 160 - 24, 980 - 4);
    }

    #[test]
    fn prefer_above_places_correction_above_wrong_word_when_room_exists() {
        let w = work();
        let above = popup_position(w, 400, 300, 324, 260, 100, 4, 24, 0, true);
        // Bottom of card body sits 4px above anchor_top (300).
        assert_eq!(above.y + 100 - 24, 296);

        // No room above (anchor near top of screen): falls back below anchor_bottom.
        let below = popup_position(w, 400, 20, 44, 260, 100, 4, 24, 0, true);
        assert_eq!(below.y + 24, 48);
    }

    #[test]
    fn upload_cache_invalidates_on_focus_change_or_active_animation() {
        let sig = PanelUploadSignature {
            model: 42,
            position: (100, 200),
            scale: 1.0_f32.to_bits(),
            theme: 9,
            focus: (false, Some(4), false, false),
        };
        assert!(can_skip_panel_upload(true, false, Some(sig), sig));
        assert!(!can_skip_panel_upload(true, true, Some(sig), sig));
        assert!(!can_skip_panel_upload(false, false, Some(sig), sig));

        let tab_focused = PanelUploadSignature {
            focus: (false, Some(4), true, false),
            ..sig
        };
        assert!(!can_skip_panel_upload(true, false, Some(sig), tab_focused));
    }

    #[test]
    fn empty_area_and_gap_are_outside_interactive_boxes() {
        // Card options (only clickable items, not card header) + native options.
        let boxes = [(110.0, 24.0, 214.0, 36.0), (144.0, 64.0, 180.0, 48.0)];
        assert!(point_in_boxes(&boxes, 140.0, 40.0)); // inside card option
        assert!(point_in_boxes(&boxes, 200.0, 80.0)); // inside native option
        assert!(!point_in_boxes(&boxes, 40.0, 40.0)); // card header (sparkle/Tab/divider) passes through
        assert!(!point_in_boxes(&boxes, 200.0, 62.0)); // 4px gap between card & native
        assert!(!point_in_boxes(&boxes, 40.0, 80.0)); // empty area left of narrower native panel
        assert!(!point_in_boxes(&boxes, 10.0, 40.0)); // shadow halo
        assert!(!point_in_boxes(&[], 40.0, 40.0)); // loading-only pill has zero interactive rects
    }

    #[test]
    fn entrance_starts_only_when_card_appears_beside_native_and_motion_enabled() {
        assert!(should_start_card_entrance(true, true, false, true));
        assert!(!should_start_card_entrance(true, true, true, true));
        assert!(!should_start_card_entrance(true, true, false, false));
        assert!(!should_start_card_entrance(true, false, false, true));
        assert!(!should_start_card_entrance(false, true, false, true));
        assert!(!should_start_card_entrance(false, false, false, true));
    }

    #[test]
    fn correction_tail_verification_matches_macos_semantics() {
        assert!(correction_tail_matches(None, "格试文本"));
        assert!(correction_tail_matches(Some(""), "格试文本"));
        assert!(correction_tail_matches(Some("\u{200B}"), "格试文本"));
        assert!(correction_tail_matches(Some("格试文本"), "格试文本"));
        assert!(correction_tail_matches(Some("格试\u{200B}文本"), "格试文本"));
        assert!(!correction_tail_matches(Some("格式文本"), "格试文本"));
        assert!(estimated_text_advance("才别字", 20.0) > 40.0);
    }

    #[test]
    fn grow_only_surface_avoids_per_key_resizes_and_frees_on_hide() {
        // Simulate 6 keys of typical horizontal candidate bar widths/heights at 1x and 2x.
        for scale in [1.0_f32, 2.0_f32] {
            let scaled_work = ScreenRect {
                left: 8,
                top: 8,
                right: (1920.0 * scale) as i32 - 8,
                bottom: (1080.0 * scale) as i32 - 8,
            };
            let mut prev: Option<SurfaceState> = None;
            let sizes = [
                (310, 108),
                (400, 108),
                (480, 108),
                (450, 108),
                (540, 112),
                (620, 168), // AI card appears
                (410, 108), // AI card disappears
            ];
            let mut resizes = 0usize;
            let mut moves = 0usize;
            for (i, &(cw, ch)) in sizes.iter().enumerate() {
                let cw = (cw as f32 * scale) as u32;
                let ch = (ch as f32 * scale) as u32;
                let caret_x = (400.0 * scale) as i32 + (i as i32 * (12.0 * scale) as i32);
                let caret_y = (300.0 * scale) as i32;
                let placed = popup_placement(
                    scaled_work,
                    caret_x,
                    caret_y - 20,
                    caret_y,
                    cw,
                    ch,
                    (4.0 * scale) as i32,
                    (24.0 * scale) as u32,
                    0,
                    false,
                );
                let frame = plan_surface_frame(
                    prev,
                    scaled_work,
                    placed.position,
                    cw,
                    ch,
                    scale,
                    placed.placed_above,
                    true,
                );
                if prev.is_some() {
                    if frame.resized {
                        resizes += 1;
                    }
                    if frame.moved {
                        moves += 1;
                    }
                }
                // Exact screen placement of rendered pixels never drifts.
                assert_eq!(
                    frame.window_pos.x + frame.content_offset.0 as i32,
                    placed.position.x
                );
                assert_eq!(
                    frame.window_pos.y + frame.content_offset.1 as i32,
                    placed.position.y
                );
                // Surface stays inside work area and well below 4K full-screen 33 MB.
                assert!(frame.window_pos.x >= scaled_work.left);
                assert!(frame.window_pos.x + frame.surface_width as i32 <= scaled_work.right);
                assert!(frame.window_pos.y >= scaled_work.top);
                assert!(frame.window_pos.y + frame.surface_height as i32 <= scaled_work.bottom);
                let surface_bytes =
                    frame.surface_width as usize * frame.surface_height as usize * 4;
                assert!(
                    surface_bytes <= 4 * 1024 * 1024,
                    "surface at scale={scale} used {surface_bytes} bytes"
                );
                prev = Some(frame.state());
            }
            assert_eq!(resizes, 0, "standard typing must not resize after key 1");
            assert_eq!(moves, 0, "small caret advance fits inside existing surface");
        }
        // After hide(), prev resets to None so a smaller subsequent show shrinks back.
        let wide_work = ScreenRect {
            left: 8,
            top: 8,
            right: 1912,
            bottom: 1072,
        };
        let huge = plan_surface_frame(
            None,
            wide_work,
            ScreenPoint { x: 100, y: 100 },
            1100,
            400,
            1.0,
            false,
            true,
        );
        assert_eq!((huge.surface_width, huge.surface_height), (1280, 448));
        // While visible, smaller content keeps the larger surface.
        let kept = plan_surface_frame(
            Some(huge.state()),
            wide_work,
            ScreenPoint { x: 100, y: 100 },
            320,
            108,
            1.0,
            false,
            true,
        );
        assert_eq!((kept.surface_width, kept.surface_height), (1280, 448));
        assert!(!kept.resized);
        // After hide (prev = None), surface shrinks back to minimal step.
        let after_hide = plan_surface_frame(
            None,
            wide_work,
            ScreenPoint { x: 100, y: 100 },
            320,
            108,
            1.0,
            false,
            true,
        );
        assert_eq!((after_hide.surface_width, after_hide.surface_height), (768, 192));
    }

    #[test]
    fn bar_above_caret_keeps_lower_edge_fixed_across_height_changes() {
        let w = work();
        let anchor_top = 980;
        let anchor_bottom = 1000;
        let inset = 24u32;
        let gap = 4i32;

        let mut prev: Option<SurfaceState> = None;
        let heights = [108u32, 168, 112, 180, 108];
        let mut expected_bottom = None;
        for (idx, &ch) in heights.iter().enumerate() {
            let cw = 360 + (idx as u32 % 3) * 70;
            let placed = popup_placement(
                w,
                500,
                anchor_top,
                anchor_bottom,
                cw,
                ch,
                gap,
                inset,
                0,
                false, // flips above because near bottom edge
            );
            assert!(placed.placed_above);
            let frame = plan_surface_frame(
                prev,
                w,
                placed.position,
                cw,
                ch,
                1.0,
                placed.placed_above,
                true,
            );
            let win_bottom = frame.window_pos.y + frame.surface_height as i32;
            let content_bottom = frame.window_pos.y + frame.content_offset.1 as i32 + ch as i32;
            assert_eq!(content_bottom, anchor_top - gap + inset as i32);
            if let Some(prev_bottom) = expected_bottom {
                assert_eq!(win_bottom, prev_bottom, "lower edge must stay fixed");
                assert!(!frame.moved, "window must not move vertically above caret");
                assert!(!frame.resized, "window must not resize within step");
            } else {
                expected_bottom = Some(win_bottom);
            }
            prev = Some(frame.state());
        }
    }

    #[test]
    fn screen_edges_and_hit_areas_remain_exact_with_padded_surface() {
        use keytao_theme::panel_hit::{PanelClick, PanelHitAreas, PanelRect};

        let w = work();
        // Caret near right edge: panel body is clamped flush to work.right.
        let placed = popup_placement(w, 1880, 200, 220, 320, 108, 4, 24, 0, false);
        assert_eq!(placed.position.x + 320, w.right);
        let frame = plan_surface_frame(None, w, placed.position, 320, 108, 1.0, false, true);
        assert_eq!(frame.window_pos.x + frame.surface_width as i32, w.right);
        assert_eq!(
            frame.window_pos.x + frame.content_offset.0 as i32,
            placed.position.x
        );
        assert!(frame.content_offset.0 > 0);

        let mut hits = PanelHitAreas {
            candidates: vec![PanelRect {
                x: 30.0,
                y: 28.0,
                width: 60.0,
                height: 30.0,
            }],
            previous_page: Some(PanelRect {
                x: 240.0,
                y: 28.0,
                width: 20.0,
                height: 30.0,
            }),
            next_page: None,
        };
        let mut rects = vec![(30.0, 28.0, 60.0, 30.0), (240.0, 28.0, 20.0, 30.0)];
        let (ox, oy) = (frame.content_offset.0 as f32, frame.content_offset.1 as f32);
        offset_hit_areas(&mut hits, ox, oy);
        offset_interactive_rects(&mut rects, ox, oy);

        // Transparent padding to the left of content is click-through.
        assert!(!point_in_boxes(&rects, 10.0, 40.0));
        assert_eq!(hits.click_at(10.0, 40.0), None);
        // Shifted candidate box hits accurately.
        assert!(point_in_boxes(&rects, (ox + 45.0) as f64, (oy + 40.0) as f64));
        assert_eq!(
            hits.click_at((ox + 45.0) as f64, (oy + 40.0) as f64),
            Some(PanelClick::Candidate(0))
        );
        assert_eq!(
            hits.click_at((ox + 250.0) as f64, (oy + 40.0) as f64),
            Some(PanelClick::PreviousPage)
        );
    }

    #[test]
    fn topmost_decision_avoids_per_key_setwindowpos_while_preserving_topmost_recovery() {
        // Hidden -> must show and raise.
        let d = decide_raise_topmost(false, false, true, VisibleWindowAbove::None, None);
        assert!(d.call_set_window_pos && d.show_window);

        // Visible and at absolute top -> skip SetWindowPos.
        let d = decide_raise_topmost(true, false, true, VisibleWindowAbove::None, None);
        assert!(!d.call_set_window_pos && !d.show_window);

        // Visible under an unpassable higher Z-band ceiling -> skip SetWindowPos.
        let d = decide_raise_topmost(
            true,
            false,
            true,
            VisibleWindowAbove::Window(0x9000),
            Some(0x9000),
        );
        assert!(!d.call_set_window_pos && !d.show_window);

        // A new topmost popover (e.g. Electron/CEF) appeared above us -> raise!
        let d = decide_raise_topmost(
            true,
            false,
            true,
            VisibleWindowAbove::Window(0xCAFE),
            Some(0x9000),
        );
        assert!(d.call_set_window_pos && !d.show_window);

        // Z-order walk hit its 128-window limit -> raise instead of skipping.
        let d = decide_raise_topmost(
            true,
            false,
            true,
            VisibleWindowAbove::LimitReached,
            Some(0x9000),
        );
        assert!(d.call_set_window_pos && !d.show_window);

        // Host stripped WS_EX_TOPMOST -> raise!
        let d = decide_raise_topmost(true, false, false, VisibleWindowAbove::None, None);
        assert!(d.call_set_window_pos && !d.show_window);

        // Owner changed -> raise!
        let d = decide_raise_topmost(true, true, true, VisibleWindowAbove::None, None);
        assert!(d.call_set_window_pos && !d.show_window);
    }

    #[test]
    fn composing_loading_gate_prevents_per_key_jumps_but_shows_after_pause_and_post_commit() {
        let mut gate = ComposingLoadingGate::default();
        // Rapid keys with loading_only turning on every 80ms: suppressed.
        for t in [0u64, 80, 160, 240] {
            gate.reset();
            assert!(!gate.resolve(true, true, false, t));
            assert!(!gate.resolve(true, true, false, t + 60));
        }
        // User pauses >= 150ms -> loading pill shows cleanly.
        gate.reset();
        assert!(!gate.resolve(true, true, false, 1000));
        assert!(!gate.resolve(true, true, false, 1100));
        assert!(gate.resolve(true, true, false, 1150));

        // Standalone post-commit loading (shows_native = false) shows immediately.
        gate.reset();
        assert!(gate.resolve(false, true, false, 2000));

        // Already had a visible card -> keeps showing loading immediately without drop.
        gate.reset();
        assert!(gate.resolve(true, true, true, 3000));

        // Entrance animation does not start for a loading-only pill, only real AI results.
        assert!(!should_start_card_entrance_for_parts(
            true, true, true, false, true
        ));
        assert!(should_start_card_entrance_for_parts(
            true, true, false, false, true
        ));
    }

    #[test]
    fn corner_fallback_and_dirty_rect_rules() {
        let viewport = ScreenRect {
            left: 100,
            top: 200,
            right: 900,
            bottom: 700,
        };
        let inside = ScreenPoint { x: 320, y: 420 };
        let outside = ScreenPoint { x: 950, y: 420 };

        // Hold last shown caret only on real corner fallback + same non-null owner + inside area.
        assert!(prefer_last_shown_over_corner_fallback(
            true,
            true,
            0x100,
            0x100,
            inside,
            Some(viewport),
        ));
        // Clipped caret (not a corner fallback) uses the new answer.
        assert!(!prefer_last_shown_over_corner_fallback(
            true,
            false,
            0x100,
            0x100,
            inside,
            Some(viewport),
        ));
        // Different or unknown owner window uses the new answer.
        assert!(!prefer_last_shown_over_corner_fallback(
            true,
            true,
            0x100,
            0x200,
            inside,
            Some(viewport),
        ));
        assert!(!prefer_last_shown_over_corner_fallback(
            true,
            true,
            0,
            0,
            inside,
            Some(viewport),
        ));
        // Held position outside current viewport/client area (or missing area) uses the new answer.
        assert!(!prefer_last_shown_over_corner_fallback(
            true,
            true,
            0x100,
            0x100,
            outside,
            Some(viewport),
        ));
        assert!(!prefer_last_shown_over_corner_fallback(
            true,
            true,
            0x100,
            0x100,
            inside,
            None,
        ));
        assert!(!prefer_last_shown_over_corner_fallback(
            false,
            true,
            0x100,
            0x100,
            inside,
            Some(viewport),
        ));

        // Unchanged picture at an unchanged place skips uploading again even
        // after a document preedit rewrite; moving or changing content uploads.
        let placed = popup_placement(viewport, 320, 400, 420, 260, 72, 4, 16, 0, false);
        let unchanged = PanelUploadSignature {
            model: 42,
            position: (placed.position.x, placed.position.y),
            scale: 1.0_f32.to_bits(),
            theme: 7,
            focus: (false, None, false, false),
        };
        assert!(can_skip_panel_upload(true, false, Some(unchanged), unchanged));
        let moved = popup_placement(viewport, 336, 400, 420, 260, 72, 4, 16, 0, false);
        assert!(!can_skip_panel_upload(
            true,
            false,
            Some(unchanged),
            PanelUploadSignature {
                position: (moved.position.x, moved.position.y),
                ..unchanged
            }
        ));

        // Dirty rect covers both cleared old content and newly blitted content.
        assert_eq!(dirty_rect_for_blit(None, (12, 24, 300, 100)), (12, 24, 312, 124));
        assert_eq!(
            dirty_rect_for_blit(Some((12, 24, 300, 100)), (24, 16, 400, 108)),
            (12, 16, 424, 124)
        );
    }

    #[test]
    fn dirty_upload_failure_retries_full_and_latches_for_the_window() {
        let mut force_full = false;
        let mut calls = Vec::new();
        // Normal dirty upload succeeds once and leaves dirty uploads enabled.
        assert!(run_layered_upload(&mut force_full, true, |use_dirty| {
            calls.push(use_dirty);
            Ok::<(), &'static str>(())
        })
        .is_ok());
        assert_eq!(calls, [true]);
        assert!(!force_full);

        // When dirty fails, retry immediately with full upload and latch force_full.
        calls.clear();
        assert!(run_layered_upload(&mut force_full, true, |use_dirty| {
            calls.push(use_dirty);
            if use_dirty {
                Err("dirty unsupported")
            } else {
                Ok(())
            }
        })
        .is_ok());
        assert_eq!(calls, [true, false]);
        assert!(force_full);

        // Subsequent frames on the same window skip dirty upload directly.
        calls.clear();
        assert!(run_layered_upload(&mut force_full, true, |use_dirty| {
            calls.push(use_dirty);
            Ok::<(), &'static str>(())
        })
        .is_ok());
        assert_eq!(calls, [false]);

        // When both dirty and full fail, return the error without latching.
        let mut failed_full = false;
        calls.clear();
        assert!(run_layered_upload(&mut failed_full, true, |use_dirty| {
            calls.push(use_dirty);
            Err::<(), &'static str>("surface lost")
        })
        .is_err());
        assert_eq!(calls, [true, false]);
        assert!(!failed_full);

        // When dirty was not allowed, a failing full upload does not retry twice.
        calls.clear();
        assert!(run_layered_upload(&mut failed_full, false, |use_dirty| {
            calls.push(use_dirty);
            Err::<(), &'static str>("surface lost")
        })
        .is_err());
        assert_eq!(calls, [false]);
    }

    #[test]
    fn managed_window_timers_lists_every_live_timer_for_rearming() {
        let all_live = LiveWindowTimers {
            prediction_poll: true,
            caret_retry_delay_ms: Some(32),
            caret_retry_active: true,
            deployment_hint: true,
            deferred_keys: true,
            voice_menu_start: true,
        };
        let armed: Vec<(usize, u32)> = managed_window_timers(all_live)
            .into_iter()
            .filter_map(|(id, interval, is_live)| is_live.then_some(interval.map(|ms| (id, ms)))?)
            .collect();
        assert_eq!(
            armed,
            vec![
                (PREDICTION_POLL_TIMER_ID, 50),
                (CARET_RETRY_TIMER_ID, 32),
                (DEPLOYMENT_HINT_TIMER_ID, 250),
                (DEFERRED_KEY_TIMER_ID, 25),
                (VOICE_MENU_START_TIMER_ID, 25),
            ]
        );

        let partial = LiveWindowTimers {
            prediction_poll: true,
            caret_retry_delay_ms: None,
            caret_retry_active: true,
            deployment_hint: false,
            deferred_keys: true,
            voice_menu_start: false,
        };
        let partial_armed: Vec<usize> = managed_window_timers(partial)
            .into_iter()
            .filter_map(|(id, interval, is_live)| (is_live && interval.is_some()).then_some(id))
            .collect();
        assert_eq!(
            partial_armed,
            vec![PREDICTION_POLL_TIMER_ID, DEFERRED_KEY_TIMER_ID]
        );
    }
}
