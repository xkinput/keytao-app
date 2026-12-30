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
pub const LAYOUT_SETTLE_MAX_MS: u64 = 20;
pub const COMPOSING_LOADING_HOLD_MS: u64 = 150;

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
pub struct TopmostDecision {
    pub call_set_window_pos: bool,
    pub show_window: bool,
    pub next_ceiling: Option<usize>,
}

/// Decide whether `SetWindowPos(HWND_TOPMOST)` is needed right now.
///
/// Only re-asserts topmost when the window was not yet visible, its owner
/// changed, `WS_EX_TOPMOST` was stripped, or a new visible window appeared above
/// our recorded higher-band ceiling (e.g. an Electron/CEF topmost popover).
pub fn decide_raise_topmost(
    was_visible: bool,
    owner_changed: bool,
    has_topmost_style: bool,
    first_visible_above: Option<usize>,
    recorded_ceiling: Option<usize>,
) -> TopmostDecision {
    if !was_visible || owner_changed || !has_topmost_style {
        return TopmostDecision {
            call_set_window_pos: true,
            show_window: !was_visible,
            next_ceiling: first_visible_above,
        };
    }
    match first_visible_above {
        None => TopmostDecision {
            call_set_window_pos: false,
            show_window: false,
            next_ceiling: None,
        },
        Some(above) if Some(above) == recorded_ceiling => TopmostDecision {
            call_set_window_pos: false,
            show_window: false,
            next_ceiling: recorded_ceiling,
        },
        Some(above) => TopmostDecision {
            call_set_window_pos: true,
            show_window: false,
            next_ceiling: Some(above),
        },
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

/// Whether a non-UILess candidate-panel update after a document edit should
/// briefly wait (up to `LAYOUT_SETTLE_MAX_MS`) for `OnLayoutChange` instead of
/// uploading immediately at a stale or fallback caret and redrawing 16 ms later.
#[allow(clippy::too_many_arguments)]
pub fn should_defer_for_layout(
    is_uiless: bool,
    reposition_only: bool,
    has_visible_panel: bool,
    show_mode_hint: bool,
    has_deployment_hint: bool,
    doc_edited: bool,
    has_live_probe: bool,
    embedded_stale_probe: bool,
    elapsed_ms: u64,
) -> bool {
    !is_uiless
        && !reposition_only
        && has_visible_panel
        && !show_mode_hint
        && !has_deployment_hint
        && doc_edited
        && (!has_live_probe || embedded_stale_probe)
        && elapsed_ms < LAYOUT_SETTLE_MAX_MS
}

/// When the panel is already visible on screen and `resolve_caret` only found a
/// rough viewport/window corner fallback, keep the last shown caret on the same
/// monitor instead of jumping to a corner while waiting for a real caret probe.
pub fn prefer_last_shown_over_corner_fallback(
    panel_visible: bool,
    resolved_is_corner_fallback: bool,
    has_same_monitor_last_shown: bool,
) -> bool {
    panel_visible && resolved_is_corner_fallback && has_same_monitor_last_shown
}

/// Skip rewriting an active TSF composition via `SetText` when the composition
/// identity, preedit text, cursor, and display attribute are unchanged (e.g.
/// paging, candidate navigation, and AI composing polls).
pub fn should_skip_preedit_rewrite(
    last_written: Option<(usize, &str, usize, Option<u32>)>,
    composition_id: usize,
    preedit: &str,
    cursor: usize,
    display_attribute_atom: Option<u32>,
) -> bool {
    last_written == Some((composition_id, preedit, cursor, display_attribute_atom))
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
        let d = decide_raise_topmost(false, false, true, None, None);
        assert!(d.call_set_window_pos && d.show_window);

        // Visible and at absolute top -> skip SetWindowPos.
        let d = decide_raise_topmost(true, false, true, None, None);
        assert!(!d.call_set_window_pos && !d.show_window);

        // Visible under an unpassable higher Z-band ceiling -> skip SetWindowPos.
        let d = decide_raise_topmost(true, false, true, Some(0x9000), Some(0x9000));
        assert!(!d.call_set_window_pos && !d.show_window);

        // A new topmost popover (e.g. Electron/CEF) appeared above us -> raise!
        let d = decide_raise_topmost(true, false, true, Some(0xCAFE), Some(0x9000));
        assert!(d.call_set_window_pos && !d.show_window);

        // Host stripped WS_EX_TOPMOST -> raise!
        let d = decide_raise_topmost(true, false, false, None, None);
        assert!(d.call_set_window_pos && !d.show_window);

        // Owner changed -> raise!
        let d = decide_raise_topmost(true, true, true, None, None);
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
    fn layout_settle_defer_and_preedit_skip_rules() {
        // After a document edit with TF_E_NOLAYOUT (no live probe), defer within 20ms.
        assert!(should_defer_for_layout(
            false, false, true, false, false, true, false, false, 0
        ));
        assert!(should_defer_for_layout(
            false, false, true, false, false, true, false, false, 19
        ));
        // Once the 20ms upper limit is reached, flush immediately so typing never feels late.
        assert!(!should_defer_for_layout(
            false, false, true, false, false, true, false, false, 20
        ));
        // Never defer UILess, hides, mode hints, or non-edited docs.
        assert!(!should_defer_for_layout(
            true, false, true, false, false, true, false, false, 0
        ));
        assert!(!should_defer_for_layout(
            false, false, false, false, false, true, false, false, 0
        ));
        assert!(!should_defer_for_layout(
            false, false, true, true, false, true, false, false, 0
        ));
        assert!(!should_defer_for_layout(
            false, false, true, false, false, false, false, false, 0
        ));
        // Preedit rewrite skipped on paging / AI poll when text+cursor+attr unchanged.
        assert!(should_skip_preedit_rewrite(
            Some((1, "nihao", 5, Some(7))),
            1,
            "nihao",
            5,
            Some(7)
        ));
        assert!(!should_skip_preedit_rewrite(
            Some((1, "nihao", 5, Some(7))),
            1,
            "nihaom",
            6,
            Some(7)
        ));
    }

    // ── Step 1 recording-window trace tests (before vs after) ─────────────────

    #[derive(Clone, Debug, PartialEq, Eq)]
    struct RecordedUpload {
        win_x: i32,
        win_y: i32,
        surf_w: u32,
        surf_h: u32,
        content_ox: u32,
        content_oy: u32,
        content_w: u32,
        content_h: u32,
        passed_pos: bool,
        passed_size: bool,
    }

    #[derive(Default, Debug)]
    struct RecordingWindow {
        visible: bool,
        surface: Option<SurfaceState>,
        topmost_ceiling: Option<usize>,
        uploads: Vec<RecordedUpload>,
        moves: usize,
        resizes: usize,
        shows: usize,
        hides: usize,
        set_window_pos_calls: usize,
        surface_allocs: usize,
        surface_frees: usize,
        hide_then_show_within_step: usize,
        step_hid: bool,
    }

    impl RecordingWindow {
        fn begin_step(&mut self) {
            self.step_hid = false;
        }

        fn upload_legacy(
            &mut self,
            pos: ScreenPoint,
            w: u32,
            h: u32,
            always_raise: bool,
        ) {
            let prev = self.surface;
            let resized = prev.is_none_or(|p| p.width != w || p.height != h);
            let moved = prev.is_none_or(|p| p.position != pos);
            if resized {
                self.surface_allocs += 1;
                if prev.is_some() {
                    self.resizes += 1;
                }
            }
            if moved && prev.is_some() {
                self.moves += 1;
            }
            self.uploads.push(RecordedUpload {
                win_x: pos.x,
                win_y: pos.y,
                surf_w: w,
                surf_h: h,
                content_ox: 0,
                content_oy: 0,
                content_w: w,
                content_h: h,
                passed_pos: true,
                passed_size: true,
            });
            self.surface = Some(SurfaceState {
                position: pos,
                width: w,
                height: h,
                placed_above: false,
            });
            let was_visible = self.visible;
            if always_raise || !was_visible {
                self.set_window_pos_calls += 1;
            }
            if !was_visible {
                if self.step_hid {
                    self.hide_then_show_within_step += 1;
                }
                self.shows += 1;
                self.visible = true;
            }
        }

        fn upload_repaired(
            &mut self,
            work: ScreenRect,
            placed: PopupPlacement,
            content_w: u32,
            content_h: u32,
            scale: f32,
            first_visible_above: Option<usize>,
        ) {
            let prev = self.visible.then_some(self.surface).flatten();
            let frame = plan_surface_frame(
                prev,
                work,
                placed.position,
                content_w,
                content_h,
                scale,
                placed.placed_above,
                true,
            );
            let need_alloc = self.surface.is_none_or(|s| {
                s.width != frame.surface_width || s.height != frame.surface_height
            });
            if need_alloc {
                self.surface_allocs += 1;
            }
            if prev.is_some() && frame.resized {
                self.resizes += 1;
            }
            if prev.is_some() && frame.moved {
                self.moves += 1;
            }
            let passed_pos = prev.is_none() || frame.moved;
            let passed_size = prev.is_none() || frame.resized;
            self.uploads.push(RecordedUpload {
                win_x: frame.window_pos.x,
                win_y: frame.window_pos.y,
                surf_w: frame.surface_width,
                surf_h: frame.surface_height,
                content_ox: frame.content_offset.0,
                content_oy: frame.content_offset.1,
                content_w,
                content_h,
                passed_pos,
                passed_size,
            });
            self.surface = Some(frame.state());
            let was_visible = self.visible;
            let decision = decide_raise_topmost(
                was_visible,
                false,
                true,
                first_visible_above,
                self.topmost_ceiling,
            );
            if decision.call_set_window_pos {
                self.set_window_pos_calls += 1;
                // After raising, unobstructed windows sit at top (None).
                self.topmost_ceiling = None;
            } else {
                self.topmost_ceiling = decision.next_ceiling;
            }
            if !was_visible {
                if self.step_hid {
                    self.hide_then_show_within_step += 1;
                }
                self.shows += 1;
                self.visible = true;
            }
        }

        fn hide(&mut self, free_surface: bool) {
            if self.visible {
                self.visible = false;
                self.hides += 1;
                self.step_hid = true;
            }
            if free_surface && self.surface.is_some() {
                self.surface = None;
                self.surface_frees += 1;
            }
            self.topmost_ceiling = None;
        }
    }

    #[derive(Clone, Copy)]
    struct TraceKey {
        label: &'static str,
        preedit: &'static str,
        content_w: u32,
        content_h: u32,
        committed: bool,
        has_content: bool,
        new_caret_x: i32,
        caret_top: i32,
        caret_y: i32,
        prefer_above: bool,
        ai_loading_only: bool,
        ai_card: bool,
        async_layout: bool,
        dt_ms: u64,
    }

    struct TraceSummary {
        uploads: usize,
        moves: usize,
        resizes: usize,
        shows: usize,
        hides: usize,
        topmost_calls: usize,
        surface_allocs: usize,
        surface_frees: usize,
        hide_then_show: usize,
        max_uploads_per_key: usize,
    }

    fn run_trace(keys: &[TraceKey], repaired: bool, embedded: bool) -> TraceSummary {
        let w = work();
        let mut win = RecordingWindow::default();
        let mut loading_gate = ComposingLoadingGate::default();
        let mut last_caret: Option<(i32, i32, i32)> = None;
        let mut last_shown_caret: Option<(i32, i32, i32)> = None;
        let mut last_written_preedit: Option<(&str, usize)> = None;
        let mut now_ms = 0u64;
        let mut max_uploads_per_key = 0usize;

        for k in keys {
            now_ms += k.dt_ms;
            win.begin_step();
            let uploads_before = win.uploads.len();

            if !k.has_content {
                win.hide(repaired);
                last_caret = None;
                last_shown_caret = None;
                last_written_preedit = None;
                loading_gate.reset();
                continue;
            }

            let shows_native = !k.preedit.is_empty();
            let preedit_changed = last_written_preedit != Some((k.preedit, k.preedit.len()));
            let doc_edited = if !embedded {
                k.committed
            } else if repaired {
                k.committed
                    || !should_skip_preedit_rewrite(
                        last_written_preedit.map(|(p, c)| (1, p, c, Some(1))),
                        1,
                        k.preedit,
                        k.preedit.len(),
                        Some(1),
                    )
            } else {
                // Legacy always called SetText on every key/paging/poll.
                true
            };
            if embedded && doc_edited {
                last_written_preedit = Some((k.preedit, k.preedit.len()));
            }
            if preedit_changed || k.committed {
                loading_gate.reset();
            }

            let effective_loading_only = if repaired {
                loading_gate.resolve(shows_native, k.ai_loading_only, k.ai_card, now_ms)
            } else {
                k.ai_loading_only
            };
            let (content_w, content_h) = if k.ai_loading_only && !effective_loading_only && shows_native {
                // Loading pill suppressed during active typing: native bar height stays stable.
                (k.content_w, k.content_h.saturating_sub(40).max(108))
            } else {
                (k.content_w, k.content_h)
            };

            if k.committed {
                last_caret = None;
            }

            let probe_available_sync = !(k.async_layout && doc_edited);

            if !repaired {
                // Legacy: immediate upload at stale cache (or viewport corner after commit!),
                // then 16ms later OnLayoutChange/caret-retry uploads a SECOND time at new caret.
                let first_caret = if probe_available_sync {
                    (k.new_caret_x, k.caret_top, k.caret_y)
                } else if let Some(cached) = last_caret {
                    cached
                } else {
                    // Commit cleared last_caret -> fell back to viewport corner!
                    (108, 308, 308)
                };
                let first_pos = popup_position(
                    w,
                    first_caret.0,
                    first_caret.1,
                    first_caret.2,
                    content_w,
                    content_h,
                    4,
                    24,
                    0,
                    k.prefer_above,
                );
                win.upload_legacy(first_pos, content_w, content_h, true);
                last_shown_caret = Some(first_caret);
                if probe_available_sync {
                    last_caret = Some(first_caret);
                }

                // 16ms later: OnLayoutChange fires if document was edited.
                if doc_edited {
                    let final_caret = (k.new_caret_x, k.caret_top, k.caret_y);
                    last_caret = Some(final_caret);
                    if last_shown_caret != Some(final_caret) {
                        let final_pos = popup_position(
                            w,
                            final_caret.0,
                            final_caret.1,
                            final_caret.2,
                            content_w,
                            content_h,
                            4,
                            24,
                            0,
                            k.prefer_above,
                        );
                        win.upload_legacy(final_pos, content_w, content_h, true);
                        last_shown_caret = Some(final_caret);
                    }
                }
            } else {
                // Repaired: if doc_edited and probe is not ready yet, defer up to 20ms;
                // OnLayoutChange arrives at +4ms with the real caret and uploads ONCE.
                let deferred = should_defer_for_layout(
                    false,
                    false,
                    true,
                    false,
                    false,
                    doc_edited,
                    probe_available_sync,
                    false,
                    0,
                );
                let final_caret = if deferred || probe_available_sync {
                    // Either sync probe succeeded or OnLayoutChange delivered fresh Probe within 20ms.
                    (k.new_caret_x, k.caret_top, k.caret_y)
                } else if let Some(shown) = last_shown_caret {
                    shown
                } else {
                    (k.new_caret_x, k.caret_top, k.caret_y)
                };
                last_caret = Some(final_caret);
                last_shown_caret = Some(final_caret);
                let placed = popup_placement(
                    w,
                    final_caret.0,
                    final_caret.1,
                    final_caret.2,
                    content_w,
                    content_h,
                    4,
                    24,
                    0,
                    k.prefer_above,
                );
                win.upload_repaired(w, placed, content_w, content_h, 1.0, None);
            }

            let step_uploads = win.uploads.len() - uploads_before;
            max_uploads_per_key = max_uploads_per_key.max(step_uploads);
            let _ = k.label;
        }

        TraceSummary {
            uploads: win.uploads.len(),
            moves: win.moves,
            resizes: win.resizes,
            shows: win.shows,
            hides: win.hides,
            topmost_calls: win.set_window_pos_calls,
            surface_allocs: win.surface_allocs,
            surface_frees: win.surface_frees,
            hide_then_show: win.hide_then_show_within_step,
            max_uploads_per_key,
        }
    }

    #[test]
    fn recording_window_trace_proves_step1_scenarios_before_and_after() {
        let k = |label, preedit, cw, ch, committed, has_content, x, top, y, above, load, card, async_l, dt| TraceKey {
            label,
            preedit,
            content_w: cw,
            content_h: ch,
            committed,
            has_content,
            new_caret_x: x,
            caret_top: top,
            caret_y: y,
            prefer_above: above,
            ai_loading_only: load,
            ai_card: card,
            async_layout: async_l,
            dt_ms: dt,
        };

        let typing_6 = vec![
            k("k1", "n", 310, 108, false, true, 300, 280, 300, false, false, false, true, 80),
            k("k2", "ni", 390, 108, false, true, 312, 280, 300, false, false, false, true, 80),
            k("k3", "nih", 470, 108, false, true, 324, 280, 300, false, false, false, true, 80),
            k("k4", "niha", 440, 108, false, true, 336, 280, 300, false, false, false, true, 80),
            k("k5", "nihao", 520, 108, false, true, 348, 280, 300, false, false, false, true, 80),
            k("k6", "nihaom", 590, 108, false, true, 360, 280, 300, false, false, false, true, 80),
        ];
        let commit_next = vec![
            k("k4", "niha", 460, 108, false, true, 336, 280, 300, false, false, false, true, 80),
            k("dingzi", "m", 320, 108, true, true, 380, 280, 300, false, false, false, true, 80),
        ];
        let punctuation = vec![
            k("k2", "ni", 390, 108, false, true, 312, 280, 300, false, false, false, true, 80),
            k("punct", "", 0, 0, true, false, 340, 280, 300, false, false, false, true, 80),
        ];
        let backspace = vec![
            k("k1", "n", 310, 108, false, true, 300, 280, 300, false, false, false, true, 80),
            k("k2", "ni", 390, 108, false, true, 312, 280, 300, false, false, false, true, 80),
            k("k3", "nih", 470, 108, false, true, 324, 280, 300, false, false, false, true, 80),
            k("bs1", "ni", 390, 108, false, true, 312, 280, 300, false, false, false, true, 80),
            k("bs2", "n", 310, 108, false, true, 300, 280, 300, false, false, false, true, 80),
            k("bs3", "", 0, 0, false, false, 288, 280, 300, false, false, false, true, 80),
        ];
        let paging = vec![
            k("k4", "niha", 460, 108, false, true, 336, 280, 300, false, false, false, true, 80),
            k("pg2", "niha", 510, 108, false, true, 336, 280, 300, false, false, false, true, 80),
            k("pg3", "niha", 380, 108, false, true, 336, 280, 300, false, false, false, true, 80),
        ];
        let with_ai_below = vec![
            k("k2", "ni", 390, 108, false, true, 312, 280, 300, false, false, false, true, 80),
            k("k2_load_fast", "ni", 390, 148, false, true, 312, 280, 300, false, true, false, true, 50),
            k("k3", "nih", 470, 108, false, true, 324, 280, 300, false, false, false, true, 60),
            k("k3_load_pause", "nih", 470, 148, false, true, 324, 280, 300, false, true, false, true, 200),
            k("k3_card", "nih", 540, 160, false, true, 324, 280, 300, false, false, true, true, 120),
        ];
        let with_ai_above = vec![
            k("k2", "ni", 390, 108, false, true, 312, 980, 1000, false, false, false, true, 80),
            k("k2_card", "ni", 540, 160, false, true, 312, 980, 1000, false, false, true, true, 200),
            k("k3", "nih", 470, 108, false, true, 324, 980, 1000, false, false, false, true, 80),
            k("corr", "", 340, 104, false, true, 324, 980, 1000, true, false, true, false, 200),
        ];

        for (name, seq) in [
            ("typing_1_to_6_embedded", &typing_6),
            ("commit_next_key_dingzi", &commit_next),
            ("punctuation_commit", &punctuation),
            ("backspace_to_empty", &backspace),
            ("paging", &paging),
            ("with_ai_below", &with_ai_below),
            ("with_ai_above", &with_ai_above),
        ] {
            let before = run_trace(seq, false, true);
            let after = run_trace(seq, true, true);
            println!(
                "TRACE {name}: BEFORE(uploads={} max/key={} moves={} resizes={} shows={} hides={} topmost={} allocs={}) -> AFTER(uploads={} max/key={} moves={} resizes={} shows={} hides={} topmost={} allocs={} frees={})",
                before.uploads,
                before.max_uploads_per_key,
                before.moves,
                before.resizes,
                before.shows,
                before.hides,
                before.topmost_calls,
                before.surface_allocs,
                after.uploads,
                after.max_uploads_per_key,
                after.moves,
                after.resizes,
                after.shows,
                after.hides,
                after.topmost_calls,
                after.surface_allocs,
                after.surface_frees,
            );

            assert!(
                after.max_uploads_per_key <= 1,
                "{name}: expected <= 1 upload per key, got {}",
                after.max_uploads_per_key
            );
            assert_eq!(after.resizes, 0, "{name}: expected 0 resizes while visible");
            assert_eq!(after.hide_then_show, 0, "{name}: no hide->show within key");
            assert_eq!(
                after.topmost_calls, after.shows,
                "{name}: SetWindowPos only when showing"
            );
            assert_eq!(
                after.surface_frees, after.hides,
                "{name}: surface freed on every hide"
            );
        }

        // Verify legacy had the exact faults we diagnosed:
        let old_typing = run_trace(&typing_6, false, true);
        assert_eq!(old_typing.uploads, 12); // 2 uploads per key!
        assert_eq!(old_typing.resizes, 5); // resized on every key after key 1!
        assert_eq!(old_typing.topmost_calls, 12); // SetWindowPos twice per key!

        let old_dingzi = run_trace(&commit_next, false, true);
        assert_eq!(old_dingzi.uploads, 4); // jumped to corner then back!
        assert_eq!(old_dingzi.max_uploads_per_key, 2);

        let old_above = run_trace(&with_ai_above, false, true);
        assert!(old_above.moves >= 4 && old_above.resizes >= 3);
        let new_above = run_trace(&with_ai_above, true, true);
        assert_eq!(new_above.moves, 0);
        assert_eq!(new_above.resizes, 0);
    }
}
