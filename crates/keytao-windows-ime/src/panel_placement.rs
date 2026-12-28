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

/// Place the layered popup window inside `work`:
/// - keeps the native panel's left edge (or the card's left edge when no native
///   panel is shown) at `anchor_x`, shifted left by `native_x` when the card is
///   wider than the native panel,
/// - places below `anchor_bottom + gap` by default and flips above
///   `anchor_top - gap` when it would overflow `work.bottom`; when
///   `prefer_above` is set (inline correction), places above `anchor_top - gap`
///   whenever there is room inside `work.top`,
/// - clamps to `work` on all four edges (matching macOS `CandidatePanel`).
#[allow(clippy::too_many_arguments)]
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
    let inset = shadow_inset as i32;
    let max_x = (work.right - width as i32).max(work.left);
    let x = (anchor_x - inset - native_x).clamp(work.left, max_x);
    let below = anchor_bottom + gap - inset;
    let above = anchor_top - height as i32 - gap + inset;
    let y = if prefer_above {
        if above >= work.top {
            above
        } else {
            below
        }
    } else if below + height as i32 <= work.bottom {
        below
    } else {
        above
    }
    .clamp(work.top, (work.bottom - height as i32).max(work.top));
    ScreenPoint { x, y }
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
}
