//! Shared layout, splitting, styling, and inline-correction rules for the
//! floating AI card, ported from the macOS `CandidatePanel` reference.

use std::time::Duration;
use unicode_segmentation::UnicodeSegmentation;

use crate::{
    CandidateOptionModel, CandidatePanelModel, FontTheme, FontWeight, ResolvedImeTheme, RgbaColor,
};

const CARD_MAX_WIDTH: f32 = 540.0;
const CARD_PAD_X: f32 = 10.0;
const CARD_PAD_Y: f32 = 6.0;
const CARD_ITEM_GAP: f32 = 6.0;
const CARD_ROW_GAP: f32 = 5.0;
const CARD_DIVIDER_WIDTH: f32 = 1.0;
const CARD_MULTI_ROW_MAX_RADIUS: f32 = 14.0;
const CARD_MIN_OPTION_RADIUS: f32 = 5.0;
const CARD_STACK_GAP: f32 = 4.0;
const CARD_ENTRANCE_DURATION_SECS: f32 = 0.18;
const CARD_ENTRANCE_SLIDE_PX: f32 = 12.0;

/// Fixed soft cool grey (`#8B93A1`) for the sparkle icon when the post-commit
/// card shows only local input-habit suggestions and no AI request is in flight.
pub const HABIT_SPARKLE_COLOR: RgbaColor = RgbaColor {
    red: 0x8B,
    green: 0x93,
    blue: 0xA1,
    alpha: 0xFF,
};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum SparkleState {
    /// AI answer (or composing cloud): theme AI colour, still.
    #[default]
    AiStatic,
    /// AI request in flight (with or without own words shown): theme AI colour, moving.
    AiLoading,
    /// Own words only, no AI request in flight: fixed `#8B93A1`, still.
    HabitStatic,
}

#[derive(Clone, Debug)]
pub struct PanelParts {
    pub native: Vec<CandidateOptionModel>,
    pub card: Vec<CandidateOptionModel>,
    pub shows_native: bool,
    pub shows_card: bool,
    pub loading_only: bool,
    pub native_opacity: f32,
    pub sparkle: SparkleState,
}

/// `focus` carries prediction, cloud_start, cloud_focused, loading, habit_only.
/// Labels and selection are already final.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct AiFocus {
    pub prediction: bool,
    pub cloud_start: Option<usize>,
    pub cloud_focused: bool,
    pub loading: bool,
    pub habit_only: bool,
}

pub fn split_panel(model: &CandidatePanelModel, focus: AiFocus) -> PanelParts {
    let start = if focus.prediction {
        Some(0)
    } else {
        focus.cloud_start
    };

    let mut native = Vec::new();
    let mut card = Vec::new();
    for candidate in &model.candidates {
        if let Some(cloud_start) = start {
            if candidate.index >= cloud_start {
                card.push(candidate.clone());
                continue;
            }
        }
        native.push(candidate.clone());
    }

    let has_preedit = model.preedit.as_deref().is_some_and(|text| !text.is_empty());
    let shows_native = !focus.prediction && (!native.is_empty() || has_preedit);
    let loading_only = focus.loading && card.is_empty();
    let shows_card = !card.is_empty() || loading_only;
    let native_opacity = if shows_native && focus.cloud_focused {
        0.65
    } else {
        1.0
    };

    if shows_card {
        for candidate in &mut native {
            let number = candidate.index.saturating_add(1);
            candidate.label = if !focus.cloud_focused && (1..=9).contains(&number) {
                number.to_string()
            } else {
                String::new()
            };
        }
    }

    let card_start = start.unwrap_or(0);
    let focused = focus.prediction || focus.cloud_focused;
    for candidate in &mut card {
        let number = if focused {
            candidate.index.saturating_sub(card_start)
        } else {
            candidate.index
        }
        .saturating_add(1);
        candidate.label = if (1..=9).contains(&number) {
            number.to_string()
        } else {
            String::new()
        };
        candidate.selected = focused && candidate.selected;
    }

    let sparkle = if focus.loading {
        SparkleState::AiLoading
    } else if focus.prediction && focus.habit_only {
        SparkleState::HabitStatic
    } else {
        SparkleState::AiStatic
    };

    PanelParts {
        native,
        card,
        shows_native,
        shows_card,
        loading_only,
        native_opacity,
        sparkle,
    }
}

/// Sparkle icon colour for the card state: fixed `#8B93A1` for still own-word
/// lists, and the theme's AI accent colour while AI is thinking or answered.
pub fn sparkle_color(theme: &ResolvedImeTheme, state: SparkleState) -> RgbaColor {
    match state {
        SparkleState::HabitStatic => HABIT_SPARKLE_COLOR,
        SparkleState::AiStatic | SparkleState::AiLoading => {
            crate::voice_bar::panel_accent_color(theme)
        }
    }
}

fn sanitize_scale(scale: f32) -> f32 {
    if scale.is_finite() && scale > 0.0 {
        scale
    } else {
        1.0
    }
}

fn sanitize_non_negative(value: f32) -> f32 {
    if value.is_finite() && value > 0.0 {
        value
    } else {
        0.0
    }
}

fn sanitize_max_width(value: f32, scale: f32) -> f32 {
    if value.is_nan() || value <= 0.0 {
        0.0
    } else if value.is_infinite() {
        CARD_MAX_WIDTH * scale
    } else {
        value
    }
}

fn ceil_logical(value: f32, scale: f32) -> f32 {
    let logical = value as f64 / scale as f64;
    if !logical.is_finite() || logical <= 0.0 {
        return 0.0;
    }
    let nearest = logical.round();
    if (logical - nearest).abs() < 1e-5 {
        nearest as f32
    } else {
        logical.ceil() as f32
    }
}

/// All lengths of the module are logical px times `scale`; pass scale = 1.0 for logical px.
pub fn card_theme(theme: &ResolvedImeTheme, scale: f32) -> ResolvedImeTheme {
    let s = sanitize_scale(scale);
    let mut out = theme.clone();
    out.font.size = sanitize_non_negative(theme.font.size) * 0.84;
    out.font.label_size = sanitize_non_negative(theme.font.label_size) * 0.85;
    out.candidate.min_height =
        (24.0 * s).max(sanitize_non_negative(theme.candidate.min_height) * 0.78);
    out.candidate.padding_x = 8.0 * s;
    out.candidate.padding_y = 3.0 * s;
    out
}

pub fn card_icon_size(card_font_size: f32, scale: f32) -> f32 {
    let s = sanitize_scale(scale);
    let font_size = sanitize_non_negative(card_font_size);
    (16.0 * s).max((font_size + 2.0 * s).min(24.0 * s))
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct CardRect {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

#[derive(Clone, Debug, PartialEq)]
pub struct AiCardLayout {
    pub width: f32,
    pub height: f32,
    pub options: Vec<CardRect>,
    pub rows: usize,
    pub icon: CardRect,
    pub tab: Option<CardRect>,
    pub divider: CardRect,
    pub radius: f32,
    pub option_radius: f32,
}

pub fn layout_card(
    option_widths: &[f32],
    max_width: f32,
    icon: f32,
    tab: (f32, f32),
    row_height: f32,
    theme: &ResolvedImeTheme,
    scale: f32,
) -> AiCardLayout {
    let s = sanitize_scale(scale);
    let max_w = sanitize_max_width(max_width, s) / s;
    let icon_w = sanitize_non_negative(icon) / s;
    let tab_w = sanitize_non_negative(tab.0) / s;
    let tab_h = sanitize_non_negative(tab.1) / s;
    let row_h = sanitize_non_negative(row_height) / s;
    let panel_radius = sanitize_non_negative(theme.panel.corner_radius) / s;
    let candidate_radius = sanitize_non_negative(theme.candidate.corner_radius) / s;

    let card_max_width = max_w.min(CARD_MAX_WIDTH);
    let right_limit = card_max_width - CARD_PAD_X;
    let inner_width = (right_limit - CARD_PAD_X).max(0.0);
    let row_stride = row_h + CARD_ROW_GAP;
    let header_tab_x = CARD_PAD_X + icon_w + CARD_ITEM_GAP;
    let shows_tab = !option_widths.is_empty()
        && header_tab_x + tab_w + CARD_ITEM_GAP + CARD_DIVIDER_WIDTH <= right_limit;
    let divider_x = header_tab_x
        + if shows_tab {
            tab_w + CARD_ITEM_GAP
        } else {
            0.0
        };
    let header_end_x = divider_x + CARD_DIVIDER_WIDTH;

    let mut options = Vec::with_capacity(option_widths.len());
    let mut row: usize = 0;
    let mut x = header_end_x + CARD_ITEM_GAP;
    let mut right_edge = header_end_x;

    for &natural_width in option_widths {
        let width = ceil_logical(sanitize_non_negative(natural_width), s).min(inner_width);
        if x + width > right_limit {
            row += 1;
            x = CARD_PAD_X;
        }
        options.push(CardRect {
            x: x * s,
            y: (CARD_PAD_Y + row as f32 * row_stride) * s,
            width: width * s,
            height: row_h * s,
        });
        right_edge = right_edge.max(x + width);
        x += width + CARD_ITEM_GAP;
    }

    let rows = row + 1;
    let width = card_max_width.min(right_edge + CARD_PAD_X).max(0.0);
    let height = CARD_PAD_Y + row as f32 * row_stride + row_h + CARD_PAD_Y;
    let radius = panel_radius.min(if rows == 1 {
        height / 2.0
    } else {
        CARD_MULTI_ROW_MAX_RADIUS
    });
    let option_radius = CARD_MIN_OPTION_RADIUS.max(candidate_radius.min(radius - CARD_PAD_Y));

    let top_row_y = CARD_PAD_Y;
    let icon_rect = CardRect {
        x: CARD_PAD_X * s,
        y: (top_row_y + (row_h - icon_w) / 2.0) * s,
        width: icon_w * s,
        height: icon_w * s,
    };
    let tab_rect = shows_tab.then_some(CardRect {
        x: header_tab_x * s,
        y: (top_row_y + (row_h - tab_h) / 2.0) * s,
        width: tab_w * s,
        height: tab_h * s,
    });
    let divider_height = (row_h * 0.52).round();
    let divider_rect = CardRect {
        x: divider_x * s,
        y: (top_row_y + (row_h - divider_height) / 2.0) * s,
        width: CARD_DIVIDER_WIDTH * s,
        height: divider_height * s,
    };

    AiCardLayout {
        width: width * s,
        height: height * s,
        options,
        rows,
        icon: icon_rect,
        tab: tab_rect,
        divider: divider_rect,
        radius: radius * s,
        option_radius: option_radius * s,
    }
}

pub fn layout_loading_pill(icon: f32, max_width: f32, scale: f32) -> AiCardLayout {
    let s = sanitize_scale(scale);
    let icon_w = sanitize_non_negative(icon) / s;
    let max_w = sanitize_max_width(max_width, s) / s;
    let row_height = ceil_logical((icon_w + 4.0).max(24.0) * s, s);
    let width = max_w
        .min(CARD_MAX_WIDTH)
        .min(ceil_logical((row_height + CARD_PAD_X * 2.0) * s, s))
        .max(0.0);
    let height = row_height + CARD_PAD_Y * 2.0;
    let radius = height / 2.0;

    AiCardLayout {
        width: width * s,
        height: height * s,
        options: Vec::new(),
        rows: 1,
        icon: CardRect {
            x: ((width - icon_w) / 2.0) * s,
            y: ((height - icon_w) / 2.0) * s,
            width: icon_w * s,
            height: icon_w * s,
        },
        tab: None,
        divider: CardRect::default(),
        radius: radius * s,
        option_radius: 0.0,
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct StackPlacement {
    pub width: f32,
    pub height: f32,
    pub native_x: f32,
    pub native_y: f32,
    pub card_x: f32,
    pub card_y: f32,
}

/// `align_left_when_wider` is for Wayland (see limits).
pub fn stack(
    native: Option<(f32, f32)>,
    card: Option<(f32, f32)>,
    scale: f32,
    align_left_when_wider: bool,
) -> StackPlacement {
    let s = sanitize_scale(scale);
    match (native, card) {
        (None, None) => StackPlacement::default(),
        (Some((nw, nh)), None) => StackPlacement {
            width: sanitize_non_negative(nw),
            height: sanitize_non_negative(nh),
            native_x: 0.0,
            native_y: 0.0,
            card_x: 0.0,
            card_y: 0.0,
        },
        (None, Some((cw, ch))) => StackPlacement {
            width: sanitize_non_negative(cw),
            height: sanitize_non_negative(ch),
            native_x: 0.0,
            native_y: 0.0,
            card_x: 0.0,
            card_y: 0.0,
        },
        (Some((nw, nh)), Some((cw, ch))) => {
            let nw = sanitize_non_negative(nw);
            let nh = sanitize_non_negative(nh);
            let cw = sanitize_non_negative(cw);
            let ch = sanitize_non_negative(ch);
            let gap = CARD_STACK_GAP * s;
            let width = nw.max(cw);
            let height = ch + gap + nh;
            let (native_x, card_x) = if align_left_when_wider && cw > nw {
                (0.0, 0.0)
            } else {
                (width - nw, width - cw)
            };
            StackPlacement {
                width,
                height,
                native_x,
                native_y: ch + gap,
                card_x,
                card_y: 0.0,
            }
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CorrectionPiece {
    Context(String),
    Change {
        wrong: String,
        fixed: String,
        whole_word: bool,
    },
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

fn is_stop_scalar(ch: char) -> bool {
    if ch.is_whitespace() || ch.is_ascii_punctuation() {
        return true;
    }
    let cp = ch as u32;
    matches!(
        cp,
        0x00A1..=0x00BF
            | 0x00D7
            | 0x00F7
            | 0x2010..=0x2027
            | 0x2030..=0x205E
            | 0x20A0..=0x20CF
            | 0x2190..=0x27BF
            | 0x2900..=0x2BFF
            | 0x3001..=0x3004
            | 0x3008..=0x3020
            | 0x3030
            | 0x3036..=0x3037
            | 0x303D..=0x303F
            | 0xFE10..=0xFE19
            | 0xFE30..=0xFE6B
            | 0xFF01..=0xFF0F
            | 0xFF1A..=0xFF20
            | 0xFF3B..=0xFF40
            | 0xFF5B..=0xFF65
            | 0xFFE0..=0xFFEE
            | 0x1F000..=0x1FAFF
    )
}

fn diff_pieces(replace: &str, text: &str) -> Vec<CorrectionPiece> {
    let has_cjk = replace.chars().any(is_cjk_scalar) || text.chars().any(is_cjk_scalar);
    if !has_cjk {
        return vec![CorrectionPiece::Change {
            wrong: replace.to_string(),
            fixed: text.to_string(),
            whole_word: true,
        }];
    }

    let a: Vec<&str> = replace.graphemes(true).collect();
    let b: Vec<&str> = text.graphemes(true).collect();
    let m = a.len();
    let n = b.len();
    if m == 0 || n == 0 || m > 40 || n > 40 {
        return vec![CorrectionPiece::Change {
            wrong: replace.to_string(),
            fixed: text.to_string(),
            whole_word: true,
        }];
    }

    let mut dp = vec![vec![0usize; n + 1]; m + 1];
    for i in (0..m).rev() {
        for j in (0..n).rev() {
            dp[i][j] = if a[i] == b[j] {
                dp[i + 1][j + 1] + 1
            } else {
                dp[i + 1][j].max(dp[i][j + 1])
            };
        }
    }
    if dp[0][0] == 0 {
        return vec![CorrectionPiece::Change {
            wrong: replace.to_string(),
            fixed: text.to_string(),
            whole_word: true,
        }];
    }

    let mut pieces = Vec::new();
    let mut i = 0;
    let mut j = 0;
    let mut ctx_buf = String::new();
    let mut wrong_buf = String::new();
    let mut fixed_buf = String::new();

    let flush_context = |pieces: &mut Vec<CorrectionPiece>, ctx_buf: &mut String| {
        if !ctx_buf.is_empty() {
            pieces.push(CorrectionPiece::Context(std::mem::take(ctx_buf)));
        }
    };
    let flush_change =
        |pieces: &mut Vec<CorrectionPiece>, wrong_buf: &mut String, fixed_buf: &mut String| {
            if !wrong_buf.is_empty() || !fixed_buf.is_empty() {
                pieces.push(CorrectionPiece::Change {
                    wrong: std::mem::take(wrong_buf),
                    fixed: std::mem::take(fixed_buf),
                    whole_word: false,
                });
            }
        };

    while i < m || j < n {
        if i < m && j < n && a[i] == b[j] {
            flush_change(&mut pieces, &mut wrong_buf, &mut fixed_buf);
            ctx_buf.push_str(a[i]);
            i += 1;
            j += 1;
        } else if i < m && (j == n || dp[i + 1][j] >= dp[i][j + 1]) {
            flush_context(&mut pieces, &mut ctx_buf);
            wrong_buf.push_str(a[i]);
            i += 1;
        } else {
            flush_context(&mut pieces, &mut ctx_buf);
            fixed_buf.push_str(b[j]);
            j += 1;
        }
    }
    flush_change(&mut pieces, &mut wrong_buf, &mut fixed_buf);
    flush_context(&mut pieces, &mut ctx_buf);

    if pieces.is_empty() {
        vec![CorrectionPiece::Change {
            wrong: replace.to_string(),
            fixed: text.to_string(),
            whole_word: true,
        }]
    } else {
        pieces
    }
}

pub fn correction_pieces(
    replace: &str,
    text: &str,
    replace_tail: Option<&str>,
) -> Vec<CorrectionPiece> {
    let mut pieces = diff_pieces(replace, text);
    let has_context = pieces
        .iter()
        .any(|piece| matches!(piece, CorrectionPiece::Context(_)));
    if has_context {
        return pieces;
    }
    let Some(tail) = replace_tail else {
        return pieces;
    };
    let replace_clusters: Vec<&str> = replace.graphemes(true).collect();
    let tail_clusters: Vec<&str> = tail.graphemes(true).collect();
    if tail_clusters.len() < replace_clusters.len()
        || tail_clusters[..replace_clusters.len()] != replace_clusters[..]
    {
        return pieces;
    }

    let mut extra = String::new();
    let mut count = 0usize;
    for &cluster in &tail_clusters[replace_clusters.len()..] {
        if count >= 2 {
            break;
        }
        if cluster.chars().all(is_stop_scalar) {
            break;
        }
        extra.push_str(cluster);
        count += 1;
    }
    if !extra.is_empty() {
        pieces.push(CorrectionPiece::Context(extra));
    }
    pieces
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CorrectionStyle {
    pub size: f32,
    pub weight: FontWeight,
    pub opacity: f32,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CorrectionStyles {
    pub context: CorrectionStyle,
    pub wrong: CorrectionStyle,
    pub arrow: CorrectionStyle,
    pub fixed: CorrectionStyle,
}

fn lighter_weight(weight: FontWeight) -> FontWeight {
    match weight {
        FontWeight::Black | FontWeight::Heavy | FontWeight::Bold => FontWeight::Regular,
        FontWeight::SemiBold | FontWeight::Medium | FontWeight::Regular => FontWeight::Light,
        FontWeight::Light | FontWeight::Thin | FontWeight::UltraLight => FontWeight::Thin,
    }
}

fn emphasized_weight(weight: FontWeight) -> FontWeight {
    match weight {
        FontWeight::UltraLight
        | FontWeight::Thin
        | FontWeight::Light
        | FontWeight::Regular
        | FontWeight::Medium => FontWeight::SemiBold,
        FontWeight::SemiBold | FontWeight::Bold | FontWeight::Heavy | FontWeight::Black => weight,
    }
}

pub fn correction_styles(font: &FontTheme, scale: f32) -> CorrectionStyles {
    let s = sanitize_scale(scale);
    let size = sanitize_non_negative(font.size);
    let light_weight = lighter_weight(font.weight);
    let bold_weight = emphasized_weight(font.weight);
    CorrectionStyles {
        context: CorrectionStyle {
            size: (11.0 * s).max(size - 2.0 * s),
            weight: light_weight,
            opacity: 0.62,
        },
        wrong: CorrectionStyle {
            size: (11.0 * s).max(size - 1.5 * s),
            weight: light_weight,
            opacity: 0.55,
        },
        arrow: CorrectionStyle {
            size: (10.0 * s).max(size - 3.0 * s),
            weight: FontWeight::Regular,
            opacity: 0.48,
        },
        fixed: CorrectionStyle {
            size,
            weight: bold_weight,
            opacity: 1.0,
        },
    }
}

/// Synthetic thickening factor shared by Windows and Linux renderers when a font
/// family lacks a real Medium (500) or Bold (>=600) face:
/// - `1.0`: wanted >= 600 and the closest real face is more than 150 lighter
/// - `0.45`: wanted in 500..600 (e.g. default theme's Medium 500) and the closest
///   real face is more than 50 lighter (e.g. Noto Sans CJK / Microsoft YaHei
///   shipping only Regular 400 and Bold 700)
/// - `0.0`: real face (or variable font) is close enough; no thickening.
/// Gentle synthetic Medium strength tuned for static TrueType CJK fonts
/// (Windows Microsoft YaHei Regular 400 with bitmap dilation).
pub const SYNTHETIC_MEDIUM_STRENGTH: f32 = 0.45;

/// Synthetic Medium strength tuned for FreeType outline emboldening
/// (`FT_Outline_EmboldenXY`) on static CFF CJK fonts such as Linux Noto Sans
/// CJK Regular (400), where outline expansion adds clean geometric width
/// without bitmap-dilation bloom. Real Medium / variable faces return 0.0.
pub const FREETYPE_SYNTHETIC_MEDIUM_STRENGTH: f32 = 0.95;

/// Red strikethrough color for crossed-out inline-correction text, matching
/// macOS `NSColor.systemRed.withAlphaComponent(0.88)` under AppKit's effective
/// alpha curve (`1 - (1 - 224/255)^2 ≈ 251/255`).
pub const CORRECTION_STRIKE_COLOR: RgbaColor = RgbaColor {
    red: 255,
    green: 66,
    blue: 69,
    alpha: 251,
};

pub fn synthetic_bold_strength(wanted_weight: u16, face_weight: u16) -> f32 {
    synthetic_bold_strength_with_medium(wanted_weight, face_weight, SYNTHETIC_MEDIUM_STRENGTH)
}

pub fn synthetic_bold_strength_with_medium(
    wanted_weight: u16,
    face_weight: u16,
    medium_strength: f32,
) -> f32 {
    if wanted_weight >= 600 && face_weight.saturating_add(150) < wanted_weight {
        1.0
    } else if (500..600).contains(&wanted_weight)
        && face_weight.saturating_add(50) < wanted_weight
    {
        medium_strength
    } else {
        0.0
    }
}

/// Effective synthetic thickening strength for a specific character.
/// Under gentle synthetic Medium thickening (`0 < base < 0.99`), ASCII digits
/// (`0..=9`) receive `2.2x` strength (capped at `1.0`) to match macOS SF Pro's
/// optical-size (`opsz`) digit stem weight at label sizes (10-12 pt).
pub fn effective_synthetic_strength(ch: char, base_strength: f32) -> f32 {
    if base_strength <= 0.0 {
        0.0
    } else if base_strength < 0.99 && ch.is_ascii_digit() {
        (base_strength * 2.2).min(1.0)
    } else {
        base_strength
    }
}

/// Effective alpha for muted inline-correction spans (`context`, `wrong`, `arrow`)
/// matching macOS CoreGraphics rendered peak alpha: `1 - (1 - a)^2`.
pub fn muted_span_opacity(base_opacity: f32) -> f32 {
    let a = base_opacity.clamp(0.0, 1.0);
    1.0 - (1.0 - a) * (1.0 - a)
}

/// Effective preedit caret color applying AppKit's attributed-string alpha
/// curve (`1 - (1 - a)^2`) to `preedit_caret_color(foreground)`.
pub fn effective_preedit_caret_color(foreground: RgbaColor) -> RgbaColor {
    let base = crate::preedit_caret_color(foreground);
    let alpha = (muted_span_opacity(f32::from(base.alpha) / 255.0) * 255.0)
        .round()
        .clamp(0.0, 255.0) as u8;
    RgbaColor { alpha, ..base }
}

/// Vector preedit caret bar `(x, y, width, height)` matching macOS SF Pro `|`
/// geometry relative to `baseline` and `font_size` (`width = max(1, 0.11 * size)`,
/// `top = baseline - 0.705 * size`, `height = 0.882 * size`), centered inside
/// the glyph's horizontal `advance`.
pub fn preedit_caret_rect(
    x: f32,
    advance: f32,
    baseline: f32,
    font_size: f32,
) -> (f32, f32, f32, f32) {
    let width = (font_size * 0.11).max(1.0);
    let raw_x = x + ((advance - width) * 0.5).max(0.0);
    let cx = if advance - width >= 1.0 {
        raw_x.round()
    } else {
        raw_x
    };
    let top = baseline - font_size * 0.705;
    let height = font_size * 0.882;
    (cx, top, width, height)
}

/// None when the entrance is over; offset in px (downwards), opacity 0..1.
pub fn entrance(elapsed: Duration, scale: f32) -> Option<(f32, f32)> {
    let secs = elapsed.as_secs_f32();
    if !secs.is_finite() || secs >= CARD_ENTRANCE_DURATION_SECS {
        return None;
    }
    let s = sanitize_scale(scale);
    let t = (secs / CARD_ENTRANCE_DURATION_SECS).clamp(0.0, 1.0);
    let eased = 1.0 - (1.0 - t).powi(3);
    let offset_y = CARD_ENTRANCE_SLIDE_PX * s * (1.0 - eased);
    Some((offset_y, eased))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{PageNavigationModel, PanelOrientation, ResolvedCapabilities};

    fn assert_approx(actual: f32, expected: f32) {
        assert!(
            (actual - expected).abs() <= 1e-4,
            "expected {expected}, got {actual}"
        );
    }

    fn assert_rect_approx(actual: CardRect, expected: CardRect) {
        assert_approx(actual.x, expected.x);
        assert_approx(actual.y, expected.y);
        assert_approx(actual.width, expected.width);
        assert_approx(actual.height, expected.height);
    }

    fn scaled_theme(scale: f32) -> ResolvedImeTheme {
        let mut theme = ResolvedImeTheme::default();
        theme.font.size *= scale;
        theme.font.label_size *= scale;
        theme.font.comment_size *= scale;
        theme.font.preedit_size *= scale;
        theme.panel.corner_radius *= scale;
        theme.candidate.corner_radius *= scale;
        theme.candidate.min_height *= scale;
        theme.candidate.padding_x *= scale;
        theme.candidate.padding_y *= scale;
        theme
    }

    fn sample_panel(preedit: Option<&str>, count: usize, selected: Option<usize>) -> CandidatePanelModel {
        let candidates = (0..count)
            .map(|index| CandidateOptionModel {
                index,
                label: format!("{}.", index + 1),
                text: format!("词{index}"),
                comment: None,
                selected: selected == Some(index),
                replace: None,
                delete_chars: None,
                replace_tail: None,
            })
            .collect();
        CandidatePanelModel {
            preedit: preedit.map(str::to_string),
            orientation: PanelOrientation::Horizontal,
            candidates,
            navigation: PageNavigationModel {
                can_go_previous: false,
                can_go_next: false,
            },
            capabilities: ResolvedCapabilities {
                custom_colors: true,
                vertical: true,
                hover: true,
                shadow: true,
                separator: true,
                system_lookup_table_only: false,
            },
        }
    }

    fn rects_intersect(a: CardRect, b: CardRect) -> bool {
        a.x < b.x + b.width && a.x + a.width > b.x && a.y < b.y + b.height && a.y + a.height > b.y
    }

    #[test]
    fn swift_cloud_card_layout_cases_match_reference() {
        let theme = ResolvedImeTheme::default();
        let tab = (43.0, 24.0);

        let short = layout_card(&[49.2, 57.0, 51.0], 640.0, 14.0, tab, 24.0, &theme, 1.0);
        assert_eq!(short.rows, 1);
        assert_approx(short.divider.x, 79.0);
        assert_eq!(
            short.options.iter().map(|r| r.width).collect::<Vec<_>>(),
            vec![50.0, 57.0, 51.0]
        );
        assert_eq!(
            short.options.iter().map(|r| r.x).collect::<Vec<_>>(),
            vec![86.0, 142.0, 205.0]
        );
        assert_eq!(
            short.options.iter().map(|r| r.y).collect::<Vec<_>>(),
            vec![6.0, 6.0, 6.0]
        );
        assert_approx(short.width, 266.0);
        assert_approx(short.height, 36.0);
        assert_rect_approx(
            short.tab.expect("tab should fit"),
            CardRect {
                x: 30.0,
                y: 6.0,
                width: 43.0,
                height: 24.0,
            },
        );

        let phrase_widths = [134.1, 146.0, 148.3, 172.0, 190.0];
        let wrapped = layout_card(&phrase_widths, 640.0, 14.0, tab, 24.0, &theme, 1.0);
        assert_eq!(wrapped.rows, 2);
        assert_approx(wrapped.divider.x, 79.0);
        assert_eq!(
            wrapped.options.iter().map(|r| r.width).collect::<Vec<_>>(),
            vec![135.0, 146.0, 149.0, 172.0, 190.0]
        );
        // Swift bottom-up minY [35, 35, 35, 6, 6] in height 65 becomes top-down [6, 6, 6, 35, 35].
        assert_eq!(
            wrapped.options.iter().map(|r| r.y).collect::<Vec<_>>(),
            vec![6.0, 6.0, 6.0, 35.0, 35.0]
        );
        assert_approx(wrapped.options[3].x, 10.0);
        assert!(wrapped
            .options
            .iter()
            .all(|r| r.x + r.width <= wrapped.width - 10.0));
        assert_approx(wrapped.width, 538.0);
        assert_approx(wrapped.height, 65.0);

        let narrow = layout_card(&[370.0, 420.0], 400.0, 14.0, tab, 24.0, &theme, 1.0);
        assert_eq!(narrow.rows, 3);
        assert_approx(narrow.divider.x, 79.0);
        // Swift bottom-up minY [35, 6] in height 94 becomes top-down [35, 64].
        assert_eq!(
            narrow.options.iter().map(|r| r.y).collect::<Vec<_>>(),
            vec![35.0, 64.0]
        );
        assert_eq!(
            narrow.options.iter().map(|r| r.width).collect::<Vec<_>>(),
            vec![370.0, 380.0]
        );
        assert_approx(narrow.width, 400.0);
        assert_approx(narrow.height, 94.0);

        for layout in [&short, &wrapped, &narrow] {
            let badge = layout.tab.expect("Tab badge should fit");
            assert!(badge.x + badge.width <= layout.width - CARD_PAD_X);
            assert!(layout
                .options
                .iter()
                .all(|r| !rects_intersect(*r, badge) && r.x + r.width <= layout.width - CARD_PAD_X));
        }

        let too_narrow_for_tab = layout_card(&[40.0, 48.0], 76.0, 14.0, tab, 24.0, &theme, 1.0);
        assert!(too_narrow_for_tab.tab.is_none());
        assert_approx(too_narrow_for_tab.divider.x, 30.0);
        assert_eq!(too_narrow_for_tab.options.len(), 2);
        assert!(too_narrow_for_tab
            .options
            .iter()
            .all(|r| r.width > 0.0 && r.x + r.width <= too_narrow_for_tab.width - CARD_PAD_X));
    }

    #[test]
    fn swift_inline_correction_diff_and_display_pieces_match_reference() {
        assert_eq!(
            diff_pieces("才别字", "错别字"),
            vec![
                CorrectionPiece::Change {
                    wrong: "才".into(),
                    fixed: "错".into(),
                    whole_word: false,
                },
                CorrectionPiece::Context("别字".into()),
            ]
        );
        assert_eq!(
            diff_pieces("权为", "权威"),
            vec![
                CorrectionPiece::Context("权".into()),
                CorrectionPiece::Change {
                    wrong: "为".into(),
                    fixed: "威".into(),
                    whole_word: false,
                },
            ]
        );
        assert_eq!(
            diff_pieces("我门明天去吃反", "我们明天去吃饭"),
            vec![
                CorrectionPiece::Context("我".into()),
                CorrectionPiece::Change {
                    wrong: "门".into(),
                    fixed: "们".into(),
                    whole_word: false,
                },
                CorrectionPiece::Context("明天去吃".into()),
                CorrectionPiece::Change {
                    wrong: "反".into(),
                    fixed: "饭".into(),
                    whole_word: false,
                },
            ]
        );
        assert_eq!(
            diff_pieces("documetn", "document"),
            vec![CorrectionPiece::Change {
                wrong: "documetn".into(),
                fixed: "document".into(),
                whole_word: true,
            }]
        );
        assert_eq!(
            correction_pieces("才误", "错误", Some("才误的词条")),
            vec![
                CorrectionPiece::Change {
                    wrong: "才".into(),
                    fixed: "错".into(),
                    whole_word: false,
                },
                CorrectionPiece::Context("误".into()),
            ]
        );
        assert_eq!(
            correction_pieces("才", "错", Some("才误的词条")),
            vec![
                CorrectionPiece::Change {
                    wrong: "才".into(),
                    fixed: "错".into(),
                    whole_word: true,
                },
                CorrectionPiece::Context("误的".into()),
            ]
        );
        assert_eq!(
            correction_pieces("才", "错", Some("才，词条")),
            vec![CorrectionPiece::Change {
                wrong: "才".into(),
                fixed: "错".into(),
                whole_word: true,
            }]
        );
        // Grapheme clusters (emoji ZWJ and skin tone modifiers) are compared intact.
        assert_eq!(
            correction_pieces("我👨‍👩‍👧‍👦吃反", "我👨‍👩‍👧‍👦吃饭", None),
            vec![
                CorrectionPiece::Context("我👨‍👩‍👧‍👦吃".into()),
                CorrectionPiece::Change {
                    wrong: "反".into(),
                    fixed: "饭".into(),
                    whole_word: false,
                },
            ]
        );
        assert_eq!(
            correction_pieces("才", "错", Some("才👍🏽好词")),
            vec![
                CorrectionPiece::Change {
                    wrong: "才".into(),
                    fixed: "错".into(),
                    whole_word: true,
                },
            ]
        );
    }

    #[test]
    fn split_panel_covers_rules_1_6_and_7_combinations() {
        // 1) Plain composing without AI preserves original labels.
        let plain_model = sample_panel(Some("nihk"), 4, Some(0));
        let plain = split_panel(&plain_model, AiFocus::default());
        assert!(plain.shows_native);
        assert!(!plain.shows_card);
        assert!(!plain.loading_only);
        assert_approx(plain.native_opacity, 1.0);
        assert_eq!(plain.native.len(), 4);
        assert!(plain.card.is_empty());
        assert_eq!(
            plain.native.iter().map(|c| c.label.as_str()).collect::<Vec<_>>(),
            vec!["1.", "2.", "3.", "4."]
        );

        // 2) Composing + AI unfocused: native keeps 1..4, card gets 5..6, card selection hidden.
        let mixed_model = sample_panel(Some("nihk"), 6, Some(4));
        let unfocused = split_panel(
            &mixed_model,
            AiFocus {
                prediction: false,
                cloud_start: Some(4),
                cloud_focused: false,
                loading: false,
                habit_only: false,
            },
        );
        assert!(unfocused.shows_native);
        assert!(unfocused.shows_card);
        assert!(!unfocused.loading_only);
        assert_approx(unfocused.native_opacity, 1.0);
        assert_eq!(
            unfocused.native.iter().map(|c| c.label.as_str()).collect::<Vec<_>>(),
            vec!["1", "2", "3", "4"]
        );
        assert_eq!(
            unfocused.card.iter().map(|c| c.label.as_str()).collect::<Vec<_>>(),
            vec!["5", "6"]
        );
        assert!(unfocused.card.iter().all(|c| !c.selected));

        // 3) Composing + AI focused: native dimmed to 0.65 with empty labels; card labels 1..2 with selection.
        let focused = split_panel(
            &mixed_model,
            AiFocus {
                prediction: false,
                cloud_start: Some(4),
                cloud_focused: true,
                loading: false,
                habit_only: false,
            },
        );
        assert!(focused.shows_native);
        assert!(focused.shows_card);
        assert!(!focused.loading_only);
        assert_approx(focused.native_opacity, 0.65);
        assert!(focused.native.iter().all(|c| c.label.is_empty()));
        assert_eq!(
            focused.card.iter().map(|c| c.label.as_str()).collect::<Vec<_>>(),
            vec!["1", "2"]
        );
        assert!(focused.card[0].selected);
        assert!(!focused.card[1].selected);

        // 4) Rule 6: results always win over loading.
        let results_with_loading = split_panel(
            &mixed_model,
            AiFocus {
                prediction: false,
                cloud_start: Some(4),
                cloud_focused: false,
                loading: true,
                habit_only: false,
            },
        );
        assert!(results_with_loading.shows_card);
        assert!(!results_with_loading.loading_only);
        assert_eq!(results_with_loading.card.len(), 2);

        // 5) Composing while loading with no AI results yet -> loading pill + native panel.
        let composing_loading = split_panel(
            &plain_model,
            AiFocus {
                prediction: false,
                cloud_start: None,
                cloud_focused: false,
                loading: true,
                habit_only: false,
            },
        );
        assert!(composing_loading.shows_native);
        assert!(composing_loading.shows_card);
        assert!(composing_loading.loading_only);
        assert_eq!(
            composing_loading
                .native
                .iter()
                .map(|c| c.label.as_str())
                .collect::<Vec<_>>(),
            vec!["1", "2", "3", "4"]
        );

        // 6) Loading alone (post-commit prediction loading).
        let empty_model = sample_panel(None, 0, None);
        let loading_alone = split_panel(
            &empty_model,
            AiFocus {
                prediction: true,
                cloud_start: None,
                cloud_focused: false,
                loading: true,
                habit_only: false,
            },
        );
        assert!(!loading_alone.shows_native);
        assert!(loading_alone.shows_card);
        assert!(loading_alone.loading_only);
        assert_approx(loading_alone.native_opacity, 1.0);

        // 7) Prediction mode: start=0, native hidden even if preedit non-empty, card focused.
        let pred_model = sample_panel(Some("ignored"), 3, Some(1));
        let pred = split_panel(
            &pred_model,
            AiFocus {
                prediction: true,
                cloud_start: Some(2),
                cloud_focused: false,
                loading: false,
                habit_only: false,
            },
        );
        assert!(!pred.shows_native);
        assert!(pred.shows_card);
        assert!(!pred.loading_only);
        assert!(pred.native.is_empty());
        assert_eq!(
            pred.card.iter().map(|c| c.label.as_str()).collect::<Vec<_>>(),
            vec!["1", "2", "3"]
        );
        assert!(pred.card[1].selected);

        // 8) Preedit only + cloud_start = Some(0) keeps native panel visible for preedit.
        let preedit_only = sample_panel(Some("nihk"), 2, Some(0));
        let split_preedit = split_panel(
            &preedit_only,
            AiFocus {
                prediction: false,
                cloud_start: Some(0),
                cloud_focused: false,
                loading: false,
                habit_only: false,
            },
        );
        assert!(split_preedit.shows_native);
        assert!(split_preedit.native.is_empty());
        assert_eq!(split_preedit.card.len(), 2);

        // 9) Labels above 9 are empty in both native (when card is shown) and card.
        let large_model = sample_panel(Some("a"), 11, Some(10));
        let large_unfocused = split_panel(
            &large_model,
            AiFocus {
                prediction: false,
                cloud_start: Some(8),
                cloud_focused: false,
                loading: false,
                habit_only: false,
            },
        );
        assert_eq!(
            large_unfocused
                .card
                .iter()
                .map(|c| c.label.as_str())
                .collect::<Vec<_>>(),
            vec!["9", "", ""]
        );
        let large_focused = split_panel(
            &large_model,
            AiFocus {
                prediction: false,
                cloud_start: Some(8),
                cloud_focused: true,
                loading: false,
                habit_only: false,
            },
        );
        assert_eq!(
            large_focused
                .card
                .iter()
                .map(|c| c.label.as_str())
                .collect::<Vec<_>>(),
            vec!["1", "2", "3"]
        );
        let ten_native = split_panel(
            &sample_panel(Some("a"), 11, Some(0)),
            AiFocus {
                prediction: false,
                cloud_start: Some(10),
                cloud_focused: false,
                loading: false,
                habit_only: false,
            },
        );
        assert_eq!(ten_native.native[8].label, "9");
        assert_eq!(ten_native.native[9].label, "");
    }

    #[test]
    fn card_layout_and_theme_scale_linearly_at_1_15_and_2() {
        let cases: &[(&str, &[f32])] = &[
            ("one", &[80.0]),
            ("several", &[49.2, 57.0, 51.0]),
            ("wrapped", &[134.1, 146.0, 148.3, 172.0, 190.0]),
        ];

        let base_theme = scaled_theme(1.0);
        let base_card = card_theme(&base_theme, 1.0);
        let base_icon = card_icon_size(base_card.font.size, 1.0);
        let base_pill = layout_loading_pill(base_icon, 640.0, 1.0);
        let base_corr = correction_styles(&base_card.font, 1.0);

        for scale in [1.0_f32, 1.5, 2.0] {
            let theme = scaled_theme(scale);
            let card = card_theme(&theme, scale);
            assert_approx(card.font.size, base_card.font.size * scale);
            assert_approx(card.font.label_size, base_card.font.label_size * scale);
            assert_approx(card.candidate.min_height, base_card.candidate.min_height * scale);
            assert_approx(card.candidate.padding_x, 8.0 * scale);
            assert_approx(card.candidate.padding_y, 3.0 * scale);

            let icon = card_icon_size(card.font.size, scale);
            assert_approx(icon, base_icon * scale);

            let pill = layout_loading_pill(icon, 640.0 * scale, scale);
            assert_approx(pill.width, base_pill.width * scale);
            assert_approx(pill.height, base_pill.height * scale);
            assert_approx(pill.radius, base_pill.radius * scale);
            assert_rect_approx(
                pill.icon,
                CardRect {
                    x: base_pill.icon.x * scale,
                    y: base_pill.icon.y * scale,
                    width: base_pill.icon.width * scale,
                    height: base_pill.icon.height * scale,
                },
            );
            assert!(pill.options.is_empty());
            assert!(pill.tab.is_none());

            let corr = correction_styles(&card.font, scale);
            assert_approx(corr.context.size, base_corr.context.size * scale);
            assert_approx(corr.wrong.size, base_corr.wrong.size * scale);
            assert_approx(corr.arrow.size, base_corr.arrow.size * scale);
            assert_approx(corr.fixed.size, base_corr.fixed.size * scale);

            for &(_name, widths) in cases {
                let base_layout = layout_card(
                    widths,
                    640.0,
                    base_icon,
                    (40.0, 18.0),
                    26.0,
                    &base_theme,
                    1.0,
                );
                let scaled_widths: Vec<f32> = widths.iter().map(|w| w * scale).collect();
                let layout = layout_card(
                    &scaled_widths,
                    640.0 * scale,
                    icon,
                    (40.0 * scale, 18.0 * scale),
                    26.0 * scale,
                    &theme,
                    scale,
                );
                assert_eq!(layout.rows, base_layout.rows);
                assert_approx(layout.width, base_layout.width * scale);
                assert_approx(layout.height, base_layout.height * scale);
                assert_approx(layout.radius, base_layout.radius * scale);
                assert_approx(layout.option_radius, base_layout.option_radius * scale);
                assert_rect_approx(
                    layout.icon,
                    CardRect {
                        x: base_layout.icon.x * scale,
                        y: base_layout.icon.y * scale,
                        width: base_layout.icon.width * scale,
                        height: base_layout.icon.height * scale,
                    },
                );
                assert_rect_approx(
                    layout.divider,
                    CardRect {
                        x: base_layout.divider.x * scale,
                        y: base_layout.divider.y * scale,
                        width: base_layout.divider.width * scale,
                        height: base_layout.divider.height * scale,
                    },
                );
                let base_tab = base_layout.tab.expect("base tab fits");
                let tab = layout.tab.expect("scaled tab fits");
                assert_rect_approx(
                    tab,
                    CardRect {
                        x: base_tab.x * scale,
                        y: base_tab.y * scale,
                        width: base_tab.width * scale,
                        height: base_tab.height * scale,
                    },
                );
                assert_eq!(layout.options.len(), base_layout.options.len());
                for (opt, base_opt) in layout.options.iter().zip(&base_layout.options) {
                    assert_rect_approx(
                        *opt,
                        CardRect {
                            x: base_opt.x * scale,
                            y: base_opt.y * scale,
                            width: base_opt.width * scale,
                            height: base_opt.height * scale,
                        },
                    );
                }
            }
        }
    }

    #[test]
    fn card_handles_missing_tab_room_and_oversized_option() {
        let theme = ResolvedImeTheme::default();

        // Tab does not fit when max_width is too narrow for icon + gap + tab + gap + divider.
        let no_tab = layout_card(&[35.0], 70.0, 16.0, (44.0, 18.0), 24.0, &theme, 1.0);
        assert!(no_tab.tab.is_none());
        assert_approx(no_tab.divider.x, 32.0);

        // Option wider than the card max width (540) clamps to inner width (520) and wraps.
        let wide = layout_card(&[900.0], 800.0, 16.0, (40.0, 18.0), 24.0, &theme, 1.0);
        assert_eq!(wide.rows, 2);
        assert_approx(wide.width, 540.0);
        assert_approx(wide.options[0].x, 10.0);
        assert_approx(wide.options[0].y, 35.0);
        assert_approx(wide.options[0].width, 520.0);
        assert!(wide.radius <= 14.0);
    }

    #[test]
    fn stack_handles_wider_and_narrower_card_in_both_modes() {
        // Wider card, macOS/Windows mode (right edges aligned).
        let wider_right = stack(Some((200.0, 40.0)), Some((320.0, 36.0)), 1.0, false);
        assert_eq!(
            wider_right,
            StackPlacement {
                width: 320.0,
                height: 80.0,
                native_x: 120.0,
                native_y: 40.0,
                card_x: 0.0,
                card_y: 0.0,
            }
        );

        // Wider card, Wayland mode (both start at left edge).
        let wider_left = stack(Some((200.0, 40.0)), Some((320.0, 36.0)), 1.0, true);
        assert_eq!(
            wider_left,
            StackPlacement {
                width: 320.0,
                height: 80.0,
                native_x: 0.0,
                native_y: 40.0,
                card_x: 0.0,
                card_y: 0.0,
            }
        );

        // Narrower card: right edges aligned in BOTH modes, gap scales.
        for align_left in [false, true] {
            let narrower = stack(Some((450.0, 60.0)), Some((270.0, 54.0)), 1.5, align_left);
            assert_eq!(
                narrower,
                StackPlacement {
                    width: 450.0,
                    height: 120.0,
                    native_x: 0.0,
                    native_y: 60.0,
                    card_x: 180.0,
                    card_y: 0.0,
                }
            );
        }

        // Card alone starts at left edge.
        let card_only = stack(None, Some((180.0, 36.0)), 2.0, false);
        assert_eq!(
            card_only,
            StackPlacement {
                width: 180.0,
                height: 36.0,
                native_x: 0.0,
                native_y: 0.0,
                card_x: 0.0,
                card_y: 0.0,
            }
        );

        // Native alone starts at left edge.
        let native_only = stack(Some((240.0, 44.0)), None, 2.0, true);
        assert_eq!(
            native_only,
            StackPlacement {
                width: 240.0,
                height: 44.0,
                native_x: 0.0,
                native_y: 0.0,
                card_x: 0.0,
                card_y: 0.0,
            }
        );
    }

    #[test]
    fn entrance_eases_out_at_0_90_and_180_ms() {
        let (off0, op0) = entrance(Duration::from_millis(0), 1.5).expect("active at 0ms");
        assert_approx(off0, 18.0);
        assert_approx(op0, 0.0);

        let (off90, op90) = entrance(Duration::from_millis(90), 1.5).expect("active at 90ms");
        assert!(off90 > 0.0 && off90 < 9.0, "expected ease-out offset < half, got {off90}");
        assert!(op90 > 0.5 && op90 < 1.0, "expected ease-out opacity > 0.5, got {op90}");
        let (off90_1x, op90_1x) = entrance(Duration::from_millis(90), 1.0).expect("active at 90ms");
        assert_approx(off90, off90_1x * 1.5);
        assert_approx(op90, op90_1x);

        assert!(entrance(Duration::from_millis(180), 1.0).is_none());
        assert!(entrance(Duration::from_millis(250), 2.0).is_none());
    }

    #[test]
    fn correction_styles_follow_reference() {
        let mut font = ResolvedImeTheme::default().font;
        font.size = 16.0;
        font.weight = FontWeight::Medium;
        let styles = correction_styles(&font, 1.0);
        assert_approx(styles.context.size, 14.0);
        assert_eq!(styles.context.weight, FontWeight::Light);
        assert_approx(styles.context.opacity, 0.62);
        assert_approx(styles.wrong.size, 14.5);
        assert_eq!(styles.wrong.weight, FontWeight::Light);
        assert_approx(styles.wrong.opacity, 0.55);
        assert_approx(styles.arrow.size, 13.0);
        assert_eq!(styles.arrow.weight, FontWeight::Regular);
        assert_approx(styles.arrow.opacity, 0.48);
        assert_approx(styles.fixed.size, 16.0);
        assert_eq!(styles.fixed.weight, FontWeight::SemiBold);
        assert_approx(styles.fixed.opacity, 1.0);

        font.weight = FontWeight::Bold;
        let bold_styles = correction_styles(&font, 1.0);
        assert_eq!(bold_styles.context.weight, FontWeight::Regular);
        assert_eq!(bold_styles.fixed.weight, FontWeight::Bold);

        font.weight = FontWeight::Light;
        let light_styles = correction_styles(&font, 1.0);
        assert_eq!(light_styles.context.weight, FontWeight::Thin);
        assert_eq!(light_styles.fixed.weight, FontWeight::SemiBold);
    }

    #[test]
    fn empty_strings_and_broken_numbers_never_panic() {
        assert_eq!(
            correction_pieces("", "", None),
            vec![CorrectionPiece::Change {
                wrong: String::new(),
                fixed: String::new(),
                whole_word: true,
            }]
        );
        assert_eq!(
            correction_pieces("", "测试", Some("")),
            vec![CorrectionPiece::Change {
                wrong: String::new(),
                fixed: "测试".into(),
                whole_word: true,
            }]
        );

        let mut broken_theme = ResolvedImeTheme::default();
        broken_theme.font.size = f32::NAN;
        broken_theme.font.label_size = -10.0;
        broken_theme.panel.corner_radius = f32::INFINITY;
        broken_theme.candidate.corner_radius = f32::NEG_INFINITY;
        broken_theme.candidate.min_height = f32::NAN;

        let card = card_theme(&broken_theme, f32::NAN);
        assert!(card.font.size.is_finite() && card.font.size >= 0.0);
        assert!(card.candidate.min_height.is_finite() && card.candidate.min_height >= 24.0);

        let icon = card_icon_size(f32::NAN, -2.0);
        assert!(icon.is_finite() && icon >= 16.0);

        let layout = layout_card(
            &[f32::NAN, -50.0, f32::INFINITY, 20.0],
            -100.0,
            f32::NAN,
            (-10.0, f32::NAN),
            f32::NEG_INFINITY,
            &broken_theme,
            0.0,
        );
        assert!(layout.width.is_finite() && layout.width >= 0.0);
        assert!(layout.height.is_finite() && layout.height >= 0.0);
        assert!(layout.radius.is_finite() && layout.radius >= 0.0);
        assert!(layout.option_radius.is_finite() && layout.option_radius >= 0.0);

        let pill = layout_loading_pill(-5.0, f32::NAN, f32::INFINITY);
        assert!(pill.width.is_finite() && pill.width >= 0.0);
        assert!(pill.height.is_finite() && pill.height >= 0.0);

        let placed = stack(
            Some((f32::NAN, -1.0)),
            Some((-10.0, f32::INFINITY)),
            f32::NAN,
            false,
        );
        assert!(placed.width.is_finite() && placed.width >= 0.0);
        assert!(placed.height.is_finite() && placed.height >= 0.0);

        let corr = correction_styles(&broken_theme.font, -1.0);
        assert!(corr.context.size.is_finite() && corr.context.size >= 11.0);
        assert!(corr.arrow.size.is_finite() && corr.arrow.size >= 10.0);

        assert!(entrance(Duration::from_millis(0), f32::NAN).is_some());
    }

    #[test]
    fn synthetic_bold_strength_thickens_only_missing_medium_or_bold() {
        assert_approx(synthetic_bold_strength(300, 400), 0.0);
        assert_approx(synthetic_bold_strength(400, 400), 0.0);
        assert_approx(synthetic_bold_strength(500, 400), 0.45);
        assert_approx(synthetic_bold_strength(500, 500), 0.0);
        assert_approx(synthetic_bold_strength(500, 460), 0.0);
        assert_approx(synthetic_bold_strength(600, 400), 1.0);
        assert_approx(synthetic_bold_strength(600, 500), 0.0);
        assert_approx(synthetic_bold_strength(600, 700), 0.0);
        assert_approx(synthetic_bold_strength(700, 400), 1.0);
        assert_approx(synthetic_bold_strength(700, 500), 1.0);
        assert_approx(synthetic_bold_strength(700, 600), 0.0);
        assert_approx(synthetic_bold_strength(700, 700), 0.0);

        assert_approx(effective_synthetic_strength('5', 0.45), 0.99);
        assert_approx(effective_synthetic_strength('好', 0.45), 0.45);
        assert_approx(effective_synthetic_strength('5', 0.0), 0.0);
        assert_approx(effective_synthetic_strength('5', 1.0), 1.0);

        assert_approx(muted_span_opacity(0.62), 0.8556);
        assert_approx(muted_span_opacity(0.55), 0.7975);
        assert_approx(muted_span_opacity(0.48), 0.7296);
    }

    #[test]
    fn split_panel_unifies_habit_and_ai_cards_with_stateful_sparkle() {
        let model = sample_panel(None, 3, Some(0));

        // 1. Own words only, no AI running: numbered 1..3, first selected, fixed soft grey sparkle.
        let habit_still = split_panel(
            &model,
            AiFocus {
                prediction: true,
                cloud_start: None,
                cloud_focused: true,
                loading: false,
                habit_only: true,
            },
        );
        assert!(!habit_still.shows_native);
        assert!(habit_still.shows_card);
        assert!(!habit_still.loading_only);
        assert_eq!(habit_still.sparkle, SparkleState::HabitStatic);
        assert_eq!(
            habit_still
                .card
                .iter()
                .map(|c| c.label.as_str())
                .collect::<Vec<_>>(),
            vec!["1", "2", "3"]
        );
        assert_eq!(
            habit_still.card.iter().map(|c| c.selected).collect::<Vec<_>>(),
            vec![true, false, false]
        );

        // 2. Own words visible while AI is thinking: same card, AI-colour animated sparkle.
        let habit_loading = split_panel(
            &model,
            AiFocus {
                prediction: true,
                cloud_start: None,
                cloud_focused: true,
                loading: true,
                habit_only: true,
            },
        );
        assert!(!habit_loading.loading_only);
        assert!(habit_loading.shows_card);
        assert_eq!(habit_loading.sparkle, SparkleState::AiLoading);
        assert_eq!(
            habit_loading
                .card
                .iter()
                .map(|c| c.label.as_str())
                .collect::<Vec<_>>(),
            vec!["1", "2", "3"]
        );

        // 3. AI / Mixed answer: identical labels & selection, AI-colour static sparkle.
        let focused_model = sample_panel(None, 3, Some(1));
        let ai_list = split_panel(
            &focused_model,
            AiFocus {
                prediction: true,
                cloud_start: None,
                cloud_focused: true,
                loading: false,
                habit_only: false,
            },
        );
        assert_eq!(ai_list.sparkle, SparkleState::AiStatic);
        assert_eq!(
            ai_list
                .card
                .iter()
                .map(|c| c.label.as_str())
                .collect::<Vec<_>>(),
            vec!["1", "2", "3"]
        );
        assert_eq!(
            ai_list.card.iter().map(|c| c.selected).collect::<Vec<_>>(),
            vec![false, true, false]
        );
    }

    #[test]
    fn habit_sparkle_color_is_fixed_constant_across_themes() {
        assert_eq!(
            HABIT_SPARKLE_COLOR,
            RgbaColor {
                red: 0x8B,
                green: 0x93,
                blue: 0xA1,
                alpha: 0xFF,
            }
        );
        for scheme in [
            crate::EffectiveColorScheme::Light,
            crate::EffectiveColorScheme::Dark,
        ] {
            let theme = crate::resolve_theme_from_paths_with_system_scheme(None, None, scheme);
            assert_eq!(
                sparkle_color(&theme, SparkleState::HabitStatic),
                HABIT_SPARKLE_COLOR
            );
            assert_eq!(
                sparkle_color(&theme, SparkleState::AiLoading),
                crate::voice_bar::panel_accent_color(&theme)
            );
            assert_eq!(
                sparkle_color(&theme, SparkleState::AiStatic),
                crate::voice_bar::panel_accent_color(&theme)
            );
        }
    }
}
