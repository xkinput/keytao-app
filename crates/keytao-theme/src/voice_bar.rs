//! Shared desktop voice-input bar layout, colors, icons, and placement.
//!
//! Geometry, icon paths, and wording follow `.agent-runs/speech/pc-voice.html`
//! and `pc-voice-contract.md`. Windows and Linux render directly from this
//! layout; macOS mirrors the same rules.

use std::{
    borrow::Cow,
    f32::consts::{FRAC_PI_2, TAU},
    time::{Duration, Instant},
};

use crate::{
    contrast_ratio, mix_color, resolved_panel_shadow, EffectiveColorScheme, FontWeight,
    PanelShadow, ResolvedImeTheme, RgbaColor, ShadowLayer,
};

pub const BAR_HEIGHT: f32 = 38.0;
pub const BAR_MAX_WIDTH: f32 = 420.0;
pub const BAR_PADDING_X: f32 = 10.0;
pub const BAR_ITEM_GAP: f32 = 9.0;

pub const ICON_SIZE: f32 = 18.0;
pub const ICON_VIEWBOX: f32 = 24.0;
pub const ICON_STROKE_WIDTH: f32 = 1.75;
pub const ICON_LEVEL_GAP: f32 = 6.0;

pub const LEVEL_BAR_COUNT: usize = 4;
pub const LEVEL_BAR_WIDTH: f32 = 3.0;
pub const LEVEL_BAR_GAP: f32 = 2.0;
pub const LEVEL_BAR_RADIUS: f32 = 2.0;
pub const LEVEL_BAR_MIN_HEIGHT: f32 = 4.0;
pub const LEVEL_BAR_MAX_HEIGHT: f32 = 16.0;
pub const LEVEL_BAR_REDUCED_HEIGHT: f32 = 10.0;
const LEVEL_BAR_CYCLE_SECS: f32 = 1.0; // 0.5s alternate = 1.0s round-trip
const LEVEL_BAR_DELAYS_SECS: [f32; LEVEL_BAR_COUNT] = [0.0, 0.17, 0.33, 0.08];

pub const TEXT_FADE_LEFT_WIDTH: f32 = 26.0;

pub const BUTTON_FONT_SIZE: f32 = 13.0;
pub const BUTTON_PADDING_X: f32 = 10.0;
pub const BUTTON_PADDING_Y: f32 = 4.0;
pub const BUTTON_MARGIN_RIGHT: f32 = -3.0;
pub const BUTTON_RADIUS_FACTOR: f32 = 0.55;

pub const CARET_GAP_Y: f32 = 8.0;
pub const SPINNER_PERIOD_SECS: f32 = 0.8;
pub const FADE_DURATION: Duration = Duration::from_millis(140);
pub const FADE_SLIDE_PX: f32 = 3.0;
pub const NEXT_FRAME_INTERVAL: Duration = Duration::from_millis(16);
pub const VOICE_MODEL_DOWNLOAD_URI: &str = "keytao://ime/voice";

const MIN_TEXT_CONTRAST: f64 = 4.5;
const MIN_ACCENT_CONTRAST: f64 = 2.2;

pub const ICON_PATH_MICROPHONE: &str =
    "M9 5a3 3 0 0 1 6 0v5a3 3 0 0 1-6 0zM5 10a7 7 0 0 0 14 0M8 21h8M12 17v4";
pub const ICON_PATH_LOADER: &str = "M12 3a9 9 0 1 0 9 9";
pub const ICON_PATH_MICROPHONE_OFF: &str =
    "M3 3l18 18M9 5a3 3 0 0 1 6 0v5a3 3 0 0 1-.13.87m-2 2A3 3 0 0 1 9 10V9M5 10a7 7 0 0 0 10.850 5.850m2-2A7 7 0 0 0 19 10M8 21h8M12 17v4";
pub const ICON_PATH_DOWNLOAD: &str =
    "M4 17v2a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-2M7 11l5 5 5-5M12 4v12";

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Point {
    pub x: f32,
    pub y: f32,
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Size {
    pub width: f32,
    pub height: f32,
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Rect {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

impl Rect {
    pub const fn new(x: f32, y: f32, width: f32, height: f32) -> Self {
        Self {
            x,
            y,
            width,
            height,
        }
    }

    pub fn right(self) -> f32 {
        self.x + self.width
    }

    pub fn bottom(self) -> f32 {
        self.y + self.height
    }

    pub fn contains(self, px: f32, py: f32) -> bool {
        px >= self.x && px <= self.right() && py >= self.y && py <= self.bottom()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VoiceBarPhase {
    Hidden,
    Listening,
    Converting,
    NoPermission,
    NoMicrophone,
    NoModel,
    Failed,
    StartFailed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VoiceBarIcon {
    Microphone,
    Loader,
    MicrophoneOff,
    Download,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VoiceBarButtonAction {
    OpenMicrophoneSettings,
    OpenModelDownload,
}

impl VoiceBarButtonAction {
    pub const fn uri(self) -> Option<&'static str> {
        match self {
            Self::OpenModelDownload => Some(VOICE_MODEL_DOWNLOAD_URI),
            Self::OpenMicrophoneSettings => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VoiceBarErrorSpec {
    pub icon: Option<VoiceBarIcon>,
    pub text: &'static str,
    pub button_label: Option<&'static str>,
    pub button_action: Option<VoiceBarButtonAction>,
}

/// Static icon, copy, and optional action button for each error phase.
pub const fn error_phase_spec(phase: VoiceBarPhase) -> Option<VoiceBarErrorSpec> {
    match phase {
        VoiceBarPhase::NoPermission => Some(VoiceBarErrorSpec {
            icon: Some(VoiceBarIcon::MicrophoneOff),
            text: "没有麦克风权限",
            button_label: Some("去开启"),
            button_action: Some(VoiceBarButtonAction::OpenMicrophoneSettings),
        }),
        VoiceBarPhase::NoModel => Some(VoiceBarErrorSpec {
            icon: Some(VoiceBarIcon::Download),
            text: "还没有语音模型",
            button_label: Some("去下载"),
            button_action: Some(VoiceBarButtonAction::OpenModelDownload),
        }),
        VoiceBarPhase::NoMicrophone => Some(VoiceBarErrorSpec {
            icon: Some(VoiceBarIcon::MicrophoneOff),
            text: "没有找到麦克风",
            button_label: None,
            button_action: None,
        }),
        VoiceBarPhase::Failed => Some(VoiceBarErrorSpec {
            icon: None,
            text: "没有识别成功",
            button_label: None,
            button_action: None,
        }),
        VoiceBarPhase::StartFailed => Some(VoiceBarErrorSpec {
            icon: None,
            text: "语音输入没有启动",
            button_label: None,
            button_action: None,
        }),
        VoiceBarPhase::Hidden | VoiceBarPhase::Listening | VoiceBarPhase::Converting => None,
    }
}

pub const fn icon_svg_path(icon: VoiceBarIcon) -> &'static str {
    match icon {
        VoiceBarIcon::Microphone => ICON_PATH_MICROPHONE,
        VoiceBarIcon::Loader => ICON_PATH_LOADER,
        VoiceBarIcon::MicrophoneOff => ICON_PATH_MICROPHONE_OFF,
        VoiceBarIcon::Download => ICON_PATH_DOWNLOAD,
    }
}

/// Cubic-Bezier path command in the icon's `24×24` viewBox.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum PathCmd {
    MoveTo {
        x: f32,
        y: f32,
    },
    LineTo {
        x: f32,
        y: f32,
    },
    CubicTo {
        x1: f32,
        y1: f32,
        x2: f32,
        y2: f32,
        x: f32,
        y: f32,
    },
    Close,
}

#[derive(Clone, Debug, PartialEq)]
pub enum VoiceBarItem {
    Icon {
        icon: VoiceBarIcon,
        rect: Rect,
        view_box: f32,
        stroke_width: f32,
        color: RgbaColor,
        rotation_rad: f32,
        commands: Vec<PathCmd>,
    },
    LevelBars {
        rects: [Rect; LEVEL_BAR_COUNT],
        corner_radius: f32,
        color: RgbaColor,
    },
    Text {
        text: String,
        x: f32,
        y: f32,
        width: f32,
        height: f32,
        clip: Rect,
        fade_left: f32,
        font_size: f32,
        weight: FontWeight,
        color: RgbaColor,
    },
    Button {
        label: String,
        rect: Rect,
        corner_radius: f32,
        background: RgbaColor,
        foreground: RgbaColor,
        font_size: f32,
        weight: FontWeight,
        text_x: f32,
        text_y: f32,
        action: VoiceBarButtonAction,
    },
}

#[derive(Clone, Debug)]
pub struct VoiceBarInput<'a> {
    pub theme: &'a ResolvedImeTheme,
    pub scale: f32,
    pub phase: VoiceBarPhase,
    pub text: &'a str,
    pub level: f32,
    pub time: Duration,
    pub reduce_motion: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct VoiceBarLayout {
    pub size: Size,
    pub corner_radius: f32,
    pub background: RgbaColor,
    pub background_gradient: Vec<RgbaColor>,
    pub background_gradient_angle: Option<f32>,
    pub highlight_color: Option<RgbaColor>,
    pub border_color: RgbaColor,
    pub border_width: f32,
    pub foreground: RgbaColor,
    pub accent: RgbaColor,
    pub shadow: Option<PanelShadow>,
    pub font_size: f32,
    pub font_weight: FontWeight,
    pub items: Vec<VoiceBarItem>,
    pub next_frame: Option<Duration>,
}

impl VoiceBarLayout {
    pub fn button_at(&self, x: f32, y: f32) -> Option<VoiceBarButtonAction> {
        self.items.iter().find_map(|item| match item {
            VoiceBarItem::Button { rect, action, .. } if rect.contains(x, y) => Some(*action),
            _ => None,
        })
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

fn flatten_single_line(text: &str) -> Cow<'_, str> {
    if !text.contains(['\n', '\r']) {
        return Cow::Borrowed(text);
    }
    let mut out = String::with_capacity(text.len());
    let mut in_break = false;
    for ch in text.chars() {
        if matches!(ch, '\n' | '\r') {
            if !in_break {
                out.push(' ');
                in_break = true;
            }
        } else {
            in_break = false;
            out.push(ch);
        }
    }
    Cow::Owned(out)
}

pub(crate) fn effective_background(theme: &ResolvedImeTheme) -> RgbaColor {
    let backdrop = match theme.ui.effective_color_scheme {
        EffectiveColorScheme::Light => RgbaColor {
            red: 255,
            green: 255,
            blue: 255,
            alpha: 255,
        },
        EffectiveColorScheme::Dark => RgbaColor {
            red: 30,
            green: 32,
            blue: 40,
            alpha: 255,
        },
    };
    let bg = theme.panel.background;
    if bg.alpha == 255 {
        bg
    } else {
        mix_color(backdrop, bg, f32::from(bg.alpha) / 255.0)
    }
}

/// Move `preferred` toward black or white until it reaches at least 4.5:1 on
/// `background`, matching the theme engine's readable-ink algorithm.
pub(crate) fn readable_ink(preferred: RgbaColor, background: RgbaColor) -> RgbaColor {
    if contrast_ratio(background, preferred) >= MIN_TEXT_CONTRAST {
        return preferred;
    }
    let black = RgbaColor {
        red: 0,
        green: 0,
        blue: 0,
        alpha: 255,
    };
    let white = RgbaColor {
        red: 255,
        green: 255,
        blue: 255,
        alpha: 255,
    };
    let base = RgbaColor {
        alpha: 255,
        ..preferred
    };
    let target = if contrast_ratio(background, black) > contrast_ratio(background, white) {
        black
    } else {
        white
    };
    (1..=20)
        .map(|step| mix_color(base, target, step as f32 / 20.0))
        .find(|candidate| contrast_ratio(background, *candidate) >= MIN_TEXT_CONTRAST)
        .unwrap_or(target)
}

/// The theme's accent for small marks on the panel (voice bar, AI card): the
/// first accent candidate that is visible on the panel background.
pub fn panel_accent_color(theme: &ResolvedImeTheme) -> RgbaColor {
    let effective_bg = effective_background(theme);
    let foreground = readable_ink(theme.candidate.foreground, effective_bg);
    let candidates = [
        theme.ui.accent_color,
        Some(theme.candidate.selected_border_color),
        Some(theme.candidate.selected_label_color),
        Some(theme.candidate.selected_background),
        Some(foreground),
    ];
    for candidate in candidates.into_iter().flatten() {
        if candidate.alpha < 120 {
            continue;
        }
        let solid = RgbaColor {
            alpha: 255,
            ..candidate
        };
        if contrast_ratio(effective_bg, solid) >= MIN_ACCENT_CONTRAST {
            return solid;
        }
    }
    RgbaColor {
        alpha: 255,
        ..foreground
    }
}

fn button_colors(accent: RgbaColor) -> (RgbaColor, RgbaColor) {
    let white = RgbaColor {
        red: 255,
        green: 255,
        blue: 255,
        alpha: 255,
    };
    let black = RgbaColor {
        red: 0,
        green: 0,
        blue: 0,
        alpha: 255,
    };
    let white_contrast = contrast_ratio(accent, white);
    if white_contrast >= MIN_TEXT_CONTRAST {
        return (accent, white);
    }
    // Medium-saturated accents (such as macOS #007AFF, ~4.0:1 against white)
    // keep crisp white text by darkening the button fill just enough to hit 4.5:1.
    if white_contrast >= 3.2 {
        let darkened = (1..=20)
            .map(|step| mix_color(accent, black, step as f32 / 20.0))
            .find(|candidate| contrast_ratio(*candidate, white) >= MIN_TEXT_CONTRAST)
            .unwrap_or(accent);
        if contrast_ratio(darkened, white) >= MIN_TEXT_CONTRAST {
            return (darkened, white);
        }
    }
    let deep_ink = RgbaColor {
        red: 0,
        green: 0,
        blue: 51,
        alpha: 255,
    };
    let fg = if contrast_ratio(accent, deep_ink) >= MIN_TEXT_CONTRAST {
        deep_ink
    } else {
        black
    };
    (accent, fg)
}

fn scale_shadow(shadow: PanelShadow, scale: f32) -> PanelShadow {
    PanelShadow {
        color: shadow.color,
        offset_y: shadow.offset_y * scale,
        blur_radius: shadow.blur_radius * scale,
        margin: shadow.margin * scale,
        contact: shadow.contact.map(|layer| ShadowLayer {
            color: layer.color,
            offset_y: layer.offset_y * scale,
            blur_radius: layer.blur_radius * scale,
        }),
        themed: shadow.themed,
    }
}

/// Turns the loudness of the microphone (RMS, `0.0..=1.0`) into the level the bars show.
///
/// Speech reaches only a few percent of the full amplitude, so the level follows decibels
/// (-50 dB..-10 dB, the same range on every platform). It rises fast and falls slowly, which
/// keeps the bars smooth between two updates.
#[derive(Clone, Copy, Debug, Default)]
pub struct LevelMeter {
    shown: f32,
    last: Option<Instant>,
}

impl LevelMeter {
    pub fn step(&mut self, rms: f32, now: Instant) -> f32 {
        let target = if rms.is_finite() && rms > 0.0 {
            ((20.0 * rms.log10() + 50.0) / 40.0).clamp(0.0, 1.0)
        } else {
            0.0
        };
        self.shown = match self.last {
            None => target,
            Some(last) => {
                let elapsed = now.saturating_duration_since(last).as_secs_f32().min(0.064);
                let time_constant = if target >= self.shown { 0.025 } else { 0.095 };
                self.shown + (target - self.shown) * (1.0 - (-elapsed / time_constant).exp())
            }
        };
        self.last = Some(now);
        self.shown
    }
}

fn level_bar_heights(level: f32, time_secs: f32, reduce_motion: bool) -> [f32; LEVEL_BAR_COUNT] {
    if reduce_motion {
        return [LEVEL_BAR_REDUCED_HEIGHT; LEVEL_BAR_COUNT];
    }
    let clamped_level = if level.is_finite() {
        level.clamp(0.0, 1.0)
    } else {
        0.0
    };
    // Subtle idle breathing at silence; full 4..16 px sweep as voice level rises.
    let amplitude = (LEVEL_BAR_MAX_HEIGHT - LEVEL_BAR_MIN_HEIGHT) * (0.25 + 0.75 * clamped_level);
    std::array::from_fn(|i| {
        let phase = (time_secs + LEVEL_BAR_DELAYS_SECS[i]).rem_euclid(LEVEL_BAR_CYCLE_SECS)
            / LEVEL_BAR_CYCLE_SECS;
        let triangle = if phase < 0.5 {
            phase * 2.0
        } else {
            (1.0 - phase) * 2.0
        };
        let eased = triangle * triangle * (3.0 - 2.0 * triangle);
        LEVEL_BAR_MIN_HEIGHT + amplitude * eased
    })
}

/// Lay out the floating desktop voice bar for `input`, returning `None` when
/// `input.phase == VoiceBarPhase::Hidden`.
///
/// `measure_text(text, font_size_px, weight)` measures single-line text in
/// physical pixels (at the already-scaled `font_size_px`).
pub fn layout_voice_bar<F>(input: &VoiceBarInput<'_>, mut measure_text: F) -> Option<VoiceBarLayout>
where
    F: FnMut(&str, f32, FontWeight) -> Size,
{
    if input.phase == VoiceBarPhase::Hidden {
        return None;
    }

    let s = sanitize_scale(input.scale);
    let bar_h = BAR_HEIGHT * s;
    let max_w = BAR_MAX_WIDTH * s;
    let pad_x = BAR_PADDING_X * s;
    let item_gap = BAR_ITEM_GAP * s;
    let icon_size = ICON_SIZE * s;
    let icon_level_gap = ICON_LEVEL_GAP * s;
    let corner_radius =
        sanitize_non_negative(input.theme.panel.corner_radius).min(BAR_HEIGHT * 0.5) * s;

    let effective_bg = effective_background(input.theme);
    let foreground = readable_ink(input.theme.candidate.foreground, effective_bg);
    let accent = panel_accent_color(input.theme);
    let shadow = resolved_panel_shadow(input.theme.panel.shadow, &input.theme.panel.shadow_layers)
        .map(|sh| scale_shadow(sh, s));

    let logical_font = if input.theme.font.size.is_finite() && input.theme.font.size > 0.0 {
        input.theme.font.size.clamp(12.0, 22.0)
    } else {
        15.0
    };
    let font_size = logical_font * s;
    let font_weight = input.theme.font.weight;
    let time_secs = input.time.as_secs_f32();

    let (icon_kind, has_levels, text_str, button_spec, next_frame) = match input.phase {
        VoiceBarPhase::Hidden => unreachable!(),
        VoiceBarPhase::Listening => (
            Some(VoiceBarIcon::Microphone),
            true,
            input.text,
            None,
            (!input.reduce_motion).then_some(NEXT_FRAME_INTERVAL),
        ),
        VoiceBarPhase::Converting => (
            Some(VoiceBarIcon::Loader),
            false,
            input.text,
            None,
            (!input.reduce_motion).then_some(NEXT_FRAME_INTERVAL),
        ),
        other => {
            let spec = error_phase_spec(other).expect("error phase spec");
            (
                spec.icon,
                false,
                // The hosts name the engine whose model is missing.
                if other == VoiceBarPhase::NoModel && !input.text.trim().is_empty() {
                    input.text
                } else {
                    spec.text
                },
                spec.button_label.zip(spec.button_action),
                None,
            )
        }
    };

    // Measure optional button first so we know how much width remains for text.
    let btn_font_size = BUTTON_FONT_SIZE * s;
    let btn_metrics = button_spec.map(|(label, action)| {
        let raw = measure_text(label, btn_font_size, font_weight);
        let text_w = sanitize_non_negative(raw.width);
        let text_h = sanitize_non_negative(raw.height).max(btn_font_size);
        let btn_w = text_w + BUTTON_PADDING_X * 2.0 * s;
        let btn_h = (text_h + BUTTON_PADDING_Y * 2.0 * s).min((bar_h - 6.0 * s).max(1.0));
        let btn_radius = (corner_radius * BUTTON_RADIUS_FACTOR).min(btn_h * 0.5);
        (label, action, text_w, text_h, btn_w, btn_h, btn_radius)
    });

    // Compute leading visual group width (icon + optional level bars).
    let level_group_w = if has_levels {
        (LEVEL_BAR_COUNT as f32 * LEVEL_BAR_WIDTH
            + (LEVEL_BAR_COUNT.saturating_sub(1) as f32) * LEVEL_BAR_GAP)
            * s
    } else {
        0.0
    };
    let leading_w = match (icon_kind.is_some(), has_levels) {
        (true, true) => icon_size + icon_level_gap + level_group_w,
        (true, false) => icon_size,
        (false, true) => level_group_w,
        (false, false) => 0.0,
    };

    let text_str = flatten_single_line(text_str);
    let has_text = !text_str.is_empty();
    let text_metrics = has_text.then(|| {
        let raw = measure_text(&text_str, font_size, font_weight);
        Size {
            width: sanitize_non_negative(raw.width),
            height: sanitize_non_negative(raw.height).max(font_size),
        }
    });

    let right_pad = if btn_metrics.is_some() {
        (pad_x + BUTTON_MARGIN_RIGHT * s).max(0.0)
    } else {
        pad_x
    };

    let leading_gap = if leading_w > 0.0 && (has_text || btn_metrics.is_some()) {
        item_gap
    } else {
        0.0
    };
    let trailing_gap = if has_text && btn_metrics.is_some() {
        item_gap
    } else {
        0.0
    };
    let btn_w = btn_metrics.map_or(0.0, |m| m.4);

    let fixed_w = pad_x + leading_w + leading_gap + trailing_gap + btn_w + right_pad;
    let available_text_w = (max_w - fixed_w).max(0.0);
    let slot_text_w = text_metrics.map_or(0.0, |m| m.width.min(available_text_w));
    let bar_w = (fixed_w + slot_text_w).min(max_w);

    let mut items = Vec::with_capacity(4);
    let mut cursor_x = pad_x;

    if let Some(icon) = icon_kind {
        let rotation_rad = if icon == VoiceBarIcon::Loader && !input.reduce_motion {
            (time_secs / SPINNER_PERIOD_SECS).rem_euclid(1.0) * TAU
        } else {
            0.0
        };
        let rect = Rect::new(cursor_x, (bar_h - icon_size) * 0.5, icon_size, icon_size);
        items.push(VoiceBarItem::Icon {
            icon,
            rect,
            view_box: ICON_VIEWBOX,
            stroke_width: ICON_STROKE_WIDTH,
            color: accent,
            rotation_rad,
            commands: icon_path_commands(icon),
        });
        cursor_x += icon_size;
        if has_levels {
            cursor_x += icon_level_gap;
        }
    }

    if has_levels {
        let heights = level_bar_heights(input.level, time_secs, input.reduce_motion);
        let bar_w_px = LEVEL_BAR_WIDTH * s;
        let bar_gap_px = LEVEL_BAR_GAP * s;
        let rects = std::array::from_fn(|i| {
            let h = heights[i] * s;
            let x = cursor_x + i as f32 * (bar_w_px + bar_gap_px);
            let y = (bar_h - h) * 0.5;
            Rect::new(x, y, bar_w_px, h)
        });
        items.push(VoiceBarItem::LevelBars {
            rects,
            corner_radius: (LEVEL_BAR_RADIUS * s).min(bar_w_px * 0.5),
            color: accent,
        });
        cursor_x += level_group_w;
    }

    if leading_gap > 0.0 {
        cursor_x += leading_gap;
    }

    if let Some(metrics) = text_metrics {
        let clip = Rect::new(cursor_x, 0.0, slot_text_w, bar_h);
        let overflow = metrics.width > slot_text_w + 0.25;
        let text_x = if overflow {
            clip.x + clip.width - metrics.width
        } else {
            clip.x
        };
        let fade_left = if overflow {
            (TEXT_FADE_LEFT_WIDTH * s).min(clip.width)
        } else {
            0.0
        };
        let text_y = (bar_h - metrics.height) * 0.5;
        items.push(VoiceBarItem::Text {
            text: text_str.into_owned(),
            x: text_x,
            y: text_y,
            width: metrics.width,
            height: metrics.height,
            clip,
            fade_left,
            font_size,
            weight: font_weight,
            color: foreground,
        });
        cursor_x += slot_text_w;
    }

    if trailing_gap > 0.0 {
        cursor_x += trailing_gap;
    }

    if let Some((label, action, text_w, text_h, btn_w, btn_h, btn_radius)) = btn_metrics {
        let btn_y = (bar_h - btn_h) * 0.5;
        let rect = Rect::new(cursor_x, btn_y, btn_w, btn_h);
        let text_x = rect.x + (btn_w - text_w) * 0.5;
        let text_y = rect.y + (btn_h - text_h) * 0.5;
        let (btn_bg, btn_fg) = button_colors(accent);
        items.push(VoiceBarItem::Button {
            label: label.to_owned(),
            rect,
            corner_radius: btn_radius,
            background: btn_bg,
            foreground: btn_fg,
            font_size: btn_font_size,
            weight: font_weight,
            text_x,
            text_y,
            action,
        });
    }

    Some(VoiceBarLayout {
        size: Size {
            width: bar_w,
            height: bar_h,
        },
        corner_radius,
        background: input.theme.panel.background,
        background_gradient: input.theme.panel.background_gradient.clone(),
        background_gradient_angle: input.theme.panel.background_gradient_angle,
        highlight_color: input.theme.panel.highlight_color,
        border_color: input.theme.panel.border_color,
        border_width: sanitize_non_negative(input.theme.panel.border_width) * s,
        foreground,
        accent,
        shadow,
        font_size,
        font_weight,
        items,
        next_frame,
    })
}

/// Place the voice bar 8 px below `caret` with its left edge aligned to
/// `caret.x`, clamped inside `work_area`, flipping above `caret` when there is
/// not enough room below. All rectangles and sizes use the same coordinate
/// space (scaled by `scale`).
pub fn place_voice_bar(caret: Rect, bar_size: Size, work_area: Rect, scale: f32) -> Point {
    let s = sanitize_scale(scale);
    let gap = CARET_GAP_Y * s;
    let bar_w = sanitize_non_negative(bar_size.width);
    let bar_h = sanitize_non_negative(bar_size.height);

    let work_right = work_area.right();
    let work_bottom = work_area.bottom();
    if !work_area.x.is_finite()
        || !work_area.y.is_finite()
        || !work_area.width.is_finite()
        || !work_area.height.is_finite()
        || !work_right.is_finite()
        || !work_bottom.is_finite()
    {
        return Point { x: 0.0, y: 0.0 };
    }

    let clamp_finite = |value: f32, lo: f32, hi: f32| {
        if value.is_nan() {
            lo
        } else if value.is_infinite() {
            if value.is_sign_positive() { hi } else { lo }
        } else {
            value.clamp(lo, hi)
        }
    };

    let max_x = {
        let diff = work_right - bar_w;
        if diff.is_finite() {
            diff.max(work_area.x)
        } else {
            work_area.x
        }
    };
    let caret_x = if caret.x.is_finite() {
        caret.x
    } else {
        work_area.x
    };
    let x = clamp_finite(caret_x, work_area.x, max_x);

    let max_y = {
        let diff = work_bottom - bar_h;
        if diff.is_finite() {
            diff.max(work_area.y)
        } else {
            work_area.y
        }
    };
    let (caret_y, caret_bottom) = if caret.y.is_finite() {
        let height = sanitize_non_negative(caret.height);
        let bottom = caret.y + height;
        if bottom.is_finite() {
            (caret.y, bottom)
        } else {
            (work_area.y, work_area.y)
        }
    } else {
        (work_area.y, work_area.y)
    };

    let below_y = caret_bottom + gap;
    let above_y = caret_y - gap - bar_h;

    let y = if below_y.is_finite() && (below_y + bar_h).is_finite() && below_y + bar_h <= work_bottom
    {
        below_y.clamp(work_area.y, max_y)
    } else if above_y.is_finite() && above_y >= work_area.y {
        above_y.clamp(work_area.y, max_y)
    } else {
        let space_below = work_bottom - caret_bottom;
        let space_above = caret_y - work_area.y;
        let preferred = if space_above.is_finite()
            && space_below.is_finite()
            && space_above > space_below
        {
            above_y
        } else {
            below_y
        };
        clamp_finite(preferred, work_area.y, max_y)
    };

    Point { x, y }
}

/// 140 ms fade-in / fade-out opacity and vertical slide offset (in logical px),
/// plus the next frame interval while animating. Instant when `reduce_motion`.
pub fn fade_state(
    elapsed: Duration,
    showing: bool,
    reduce_motion: bool,
) -> (f32, f32, Option<Duration>) {
    if reduce_motion {
        return (if showing { 1.0 } else { 0.0 }, 0.0, None);
    }
    let progress = (elapsed.as_secs_f32() / FADE_DURATION.as_secs_f32()).clamp(0.0, 1.0);
    let next = (progress < 1.0).then_some(NEXT_FRAME_INTERVAL);
    let opacity = if showing { progress } else { 1.0 - progress };
    let offset_y = -FADE_SLIDE_PX * (1.0 - opacity);
    (opacity, offset_y, next)
}

/// Return cubic-Bezier path commands in a `24×24` viewBox for `icon`.
pub fn icon_path_commands(icon: VoiceBarIcon) -> Vec<PathCmd> {
    let mut out = Vec::new();
    match icon {
        VoiceBarIcon::Microphone => {
            // M9 5a3 3 0 0 1 6 0v5a3 3 0 0 1-6 0z
            out.push(PathCmd::MoveTo { x: 9.0, y: 5.0 });
            push_svg_arc(&mut out, (9.0, 5.0), (15.0, 5.0), 3.0, 3.0, 0.0, false, true);
            out.push(PathCmd::LineTo { x: 15.0, y: 10.0 });
            push_svg_arc(
                &mut out,
                (15.0, 10.0),
                (9.0, 10.0),
                3.0,
                3.0,
                0.0,
                false,
                true,
            );
            out.push(PathCmd::Close);
            // M5 10a7 7 0 0 0 14 0
            out.push(PathCmd::MoveTo { x: 5.0, y: 10.0 });
            push_svg_arc(
                &mut out,
                (5.0, 10.0),
                (19.0, 10.0),
                7.0,
                7.0,
                0.0,
                false,
                false,
            );
            // M8 21h8
            out.push(PathCmd::MoveTo { x: 8.0, y: 21.0 });
            out.push(PathCmd::LineTo { x: 16.0, y: 21.0 });
            // M12 17v4
            out.push(PathCmd::MoveTo { x: 12.0, y: 17.0 });
            out.push(PathCmd::LineTo { x: 12.0, y: 21.0 });
        }
        VoiceBarIcon::Loader => {
            // M12 3a9 9 0 1 0 9 9
            out.push(PathCmd::MoveTo { x: 12.0, y: 3.0 });
            push_svg_arc(
                &mut out,
                (12.0, 3.0),
                (21.0, 12.0),
                9.0,
                9.0,
                0.0,
                true,
                false,
            );
        }
        VoiceBarIcon::MicrophoneOff => {
            // M3 3l18 18
            out.push(PathCmd::MoveTo { x: 3.0, y: 3.0 });
            out.push(PathCmd::LineTo { x: 21.0, y: 21.0 });
            // M9 5a3 3 0 0 1 6 0v5a3 3 0 0 1-.13.87
            out.push(PathCmd::MoveTo { x: 9.0, y: 5.0 });
            push_svg_arc(&mut out, (9.0, 5.0), (15.0, 5.0), 3.0, 3.0, 0.0, false, true);
            out.push(PathCmd::LineTo { x: 15.0, y: 10.0 });
            push_svg_arc(
                &mut out,
                (15.0, 10.0),
                (14.87, 10.87),
                3.0,
                3.0,
                0.0,
                false,
                true,
            );
            // m-2 2A3 3 0 0 1 9 10V9
            out.push(PathCmd::MoveTo { x: 12.87, y: 12.87 });
            push_svg_arc(
                &mut out,
                (12.87, 12.87),
                (9.0, 10.0),
                3.0,
                3.0,
                0.0,
                false,
                true,
            );
            out.push(PathCmd::LineTo { x: 9.0, y: 9.0 });
            // M5 10a7 7 0 0 0 10.850 5.850
            out.push(PathCmd::MoveTo { x: 5.0, y: 10.0 });
            push_svg_arc(
                &mut out,
                (5.0, 10.0),
                (15.85, 15.85),
                7.0,
                7.0,
                0.0,
                false,
                false,
            );
            // m2-2A7 7 0 0 0 19 10
            out.push(PathCmd::MoveTo { x: 17.85, y: 13.85 });
            push_svg_arc(
                &mut out,
                (17.85, 13.85),
                (19.0, 10.0),
                7.0,
                7.0,
                0.0,
                false,
                false,
            );
            // M8 21h8
            out.push(PathCmd::MoveTo { x: 8.0, y: 21.0 });
            out.push(PathCmd::LineTo { x: 16.0, y: 21.0 });
            // M12 17v4
            out.push(PathCmd::MoveTo { x: 12.0, y: 17.0 });
            out.push(PathCmd::LineTo { x: 12.0, y: 21.0 });
        }
        VoiceBarIcon::Download => {
            // M4 17v2a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-2
            out.push(PathCmd::MoveTo { x: 4.0, y: 17.0 });
            out.push(PathCmd::LineTo { x: 4.0, y: 19.0 });
            push_svg_arc(
                &mut out,
                (4.0, 19.0),
                (6.0, 21.0),
                2.0,
                2.0,
                0.0,
                false,
                false,
            );
            out.push(PathCmd::LineTo { x: 18.0, y: 21.0 });
            push_svg_arc(
                &mut out,
                (18.0, 21.0),
                (20.0, 19.0),
                2.0,
                2.0,
                0.0,
                false,
                false,
            );
            out.push(PathCmd::LineTo { x: 20.0, y: 17.0 });
            // M7 11l5 5 5-5
            out.push(PathCmd::MoveTo { x: 7.0, y: 11.0 });
            out.push(PathCmd::LineTo { x: 12.0, y: 16.0 });
            out.push(PathCmd::LineTo { x: 17.0, y: 11.0 });
            // M12 4v12
            out.push(PathCmd::MoveTo { x: 12.0, y: 4.0 });
            out.push(PathCmd::LineTo { x: 12.0, y: 16.0 });
        }
    }
    out
}

/// Convert an SVG elliptical arc (W3C SVG 1.1 F.6.5 / F.6.6) into cubic-Bezier
/// segments of at most 90 degrees each.
#[allow(clippy::too_many_arguments)]
fn push_svg_arc(
    out: &mut Vec<PathCmd>,
    from: (f32, f32),
    to: (f32, f32),
    rx_in: f32,
    ry_in: f32,
    x_rotation_deg: f32,
    large_arc: bool,
    sweep: bool,
) {
    let (x1, y1) = (f64::from(from.0), f64::from(from.1));
    let (x2, y2) = (f64::from(to.0), f64::from(to.1));
    if (x1 - x2).abs() < 1e-6 && (y1 - y2).abs() < 1e-6 {
        return;
    }
    let mut rx = f64::from(rx_in).abs();
    let mut ry = f64::from(ry_in).abs();
    if rx < 1e-6 || ry < 1e-6 {
        out.push(PathCmd::LineTo { x: to.0, y: to.1 });
        return;
    }

    let phi = f64::from(x_rotation_deg).to_radians();
    let (sin_phi, cos_phi) = phi.sin_cos();

    let dx2 = (x1 - x2) * 0.5;
    let dy2 = (y1 - y2) * 0.5;
    let x1p = cos_phi * dx2 + sin_phi * dy2;
    let y1p = -sin_phi * dx2 + cos_phi * dy2;

    let mut rx_sq = rx * rx;
    let mut ry_sq = ry * ry;
    let x1p_sq = x1p * x1p;
    let y1p_sq = y1p * y1p;

    let lambda = x1p_sq / rx_sq + y1p_sq / ry_sq;
    if lambda > 1.0 {
        let scale = lambda.sqrt();
        rx *= scale;
        ry *= scale;
        rx_sq = rx * rx;
        ry_sq = ry * ry;
    }

    let denom = rx_sq * y1p_sq + ry_sq * x1p_sq;
    let num = (rx_sq * ry_sq - denom).max(0.0);
    let sign = if large_arc == sweep { -1.0 } else { 1.0 };
    let coef = if denom > 1e-12 {
        sign * (num / denom).sqrt()
    } else {
        0.0
    };
    let cxp = coef * (rx * y1p / ry);
    let cyp = coef * (-ry * x1p / rx);

    let cx = cos_phi * cxp - sin_phi * cyp + (x1 + x2) * 0.5;
    let cy = sin_phi * cxp + cos_phi * cyp + (y1 + y2) * 0.5;

    let vector_angle = |ux: f64, uy: f64, vx: f64, vy: f64| -> f64 {
        let dot = ux * vx + uy * vy;
        let len = ((ux * ux + uy * uy) * (vx * vx + vy * vy)).sqrt();
        let cos_a = if len > 1e-12 {
            (dot / len).clamp(-1.0, 1.0)
        } else {
            1.0
        };
        let angle = cos_a.acos();
        if ux * vy - uy * vx < 0.0 {
            -angle
        } else {
            angle
        }
    };

    let ux = (x1p - cxp) / rx;
    let uy = (y1p - cyp) / ry;
    let vx = (-x1p - cxp) / rx;
    let vy = (-y1p - cyp) / ry;

    let theta1 = vector_angle(1.0, 0.0, ux, uy);
    let mut dtheta = vector_angle(ux, uy, vx, vy);
    let tau = std::f64::consts::TAU;
    if !sweep && dtheta > 0.0 {
        dtheta -= tau;
    } else if sweep && dtheta < 0.0 {
        dtheta += tau;
    }

    let segments = (dtheta.abs() / (f64::from(FRAC_PI_2) + 1e-6))
        .ceil()
        .max(1.0) as usize;
    let delta = dtheta / segments as f64;
    let alpha = (4.0 / 3.0) * (delta * 0.25).tan();

    let map_point = |px: f64, py: f64| -> (f32, f32) {
        let sx = px * rx;
        let sy = py * ry;
        (
            (cos_phi * sx - sin_phi * sy + cx) as f32,
            (sin_phi * sx + cos_phi * sy + cy) as f32,
        )
    };

    for i in 0..segments {
        let t1 = theta1 + delta * i as f64;
        let t2 = t1 + delta;
        let (sin1, cos1) = t1.sin_cos();
        let (sin2, cos2) = t2.sin_cos();

        let (c1x, c1y) = map_point(cos1 - alpha * sin1, sin1 + alpha * cos1);
        let (c2x, c2y) = map_point(cos2 + alpha * sin2, sin2 - alpha * cos2);
        let (ex, ey) = if i + 1 == segments {
            to
        } else {
            map_point(cos2, sin2)
        };
        out.push(PathCmd::CubicTo {
            x1: c1x,
            y1: c1y,
            x2: c2x,
            y2: c2y,
            x: ex,
            y: ey,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        resolve_theme_from_paths_with_system_scheme,
        theme_store::{apply_theme, list_themes},
    };

    fn fake_measure(text: &str, font_size: f32, _weight: FontWeight) -> Size {
        let width: f32 = text
            .chars()
            .map(|ch| if ch.is_ascii() { font_size * 0.56 } else { font_size })
            .sum();
        Size {
            width,
            height: font_size * 1.2,
        }
    }

    #[test]
    fn level_meter_shows_normal_speech_and_moves_without_jumps() {
        let start = Instant::now();
        let frame = Duration::from_millis(16);
        let mut meter = LevelMeter::default();
        assert_eq!(meter.step(0.0, start), 0.0);
        // Normal speech (RMS 0.05) must use a good part of the bar, not 5 %.
        let first = meter.step(0.05, start + frame);
        assert!(first > 0.1 && first < 0.4, "one frame jumped to {first}");
        let settled = (2..20).fold(0.0, |_, i| meter.step(0.05, start + frame * i));
        assert!((settled - 0.6).abs() < 0.02, "speech settled at {settled}");
        let falling = meter.step(f32::NAN, start + frame * 20);
        assert!(falling > 0.4 && falling < settled, "fell to {falling}");
    }

    #[test]
    fn panel_accent_is_never_the_white_text_of_the_selected_candidate() {
        let theme = resolve_built_in("keytao.macos", EffectiveColorScheme::Light);
        let background = effective_background(&theme);
        assert!(
            contrast_ratio(background, theme.candidate.selected_label_color) < MIN_ACCENT_CONTRAST
        );
        assert!(contrast_ratio(background, panel_accent_color(&theme)) >= MIN_ACCENT_CONTRAST);
    }

    fn resolve_built_in(theme_id: &str, scheme: EffectiveColorScheme) -> ResolvedImeTheme {
        let dir = std::env::temp_dir().join(format!(
            "keytao-voice-bar-sample-{}-{}",
            std::process::id(),
            theme_id.replace('.', "-")
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let theme_file = dir.join("theme.yaml");
        apply_theme(&theme_file, theme_id).unwrap();
        let resolved =
            resolve_theme_from_paths_with_system_scheme(None, Some(&theme_file), scheme);
        let _ = std::fs::remove_dir_all(&dir);
        resolved
    }

    fn sample_theme(scheme: EffectiveColorScheme) -> ResolvedImeTheme {
        resolve_built_in("keytao.macos", scheme)
    }

    #[test]
    fn hidden_phase_returns_none() {
        let theme = sample_theme(EffectiveColorScheme::Light);
        let input = VoiceBarInput {
            theme: &theme,
            scale: 1.0,
            phase: VoiceBarPhase::Hidden,
            text: "",
            level: 0.0,
            time: Duration::ZERO,
            reduce_motion: false,
        };
        assert!(layout_voice_bar(&input, fake_measure).is_none());
    }

    #[test]
    fn listening_empty_and_live_text_match_mockup_geometry() {
        let theme = sample_theme(EffectiveColorScheme::Light);
        let empty = layout_voice_bar(
            &VoiceBarInput {
                theme: &theme,
                scale: 1.0,
                phase: VoiceBarPhase::Listening,
                text: "",
                level: 0.6,
                time: Duration::from_millis(250),
                reduce_motion: false,
            },
            fake_measure,
        )
        .unwrap();

        // 10 + 18 + 6 + (4*3 + 3*2 = 18) + 10 = 62
        assert!((empty.size.width - 62.0).abs() < 0.01);
        assert!((empty.size.height - 38.0).abs() < 0.01);
        assert!(empty.corner_radius <= 19.0);
        assert!(empty.next_frame.is_some());
        assert_eq!(empty.items.len(), 2);

        // Long text clips to max width 420, aligns end to right edge, and applies 26px left fade.
        let long = "对了，明天的会改到下午三点，地点不变，资料我晚上发到群里，大家记得提前看。";
        let clipped = layout_voice_bar(
            &VoiceBarInput {
                theme: &theme,
                scale: 1.0,
                phase: VoiceBarPhase::Listening,
                text: long,
                level: 0.8,
                time: Duration::from_millis(300),
                reduce_motion: false,
            },
            fake_measure,
        )
        .unwrap();
        assert!((clipped.size.width - 420.0).abs() < 0.01);
        let text_item = clipped
            .items
            .iter()
            .find_map(|item| match item {
                VoiceBarItem::Text {
                    x,
                    width,
                    clip,
                    fade_left,
                    ..
                } => Some((*x, *width, *clip, *fade_left)),
                _ => None,
            })
            .expect("text item");
        assert!((text_item.0 + text_item.1 - text_item.2.right()).abs() < 0.01);
        assert!((text_item.3 - 26.0).abs() < 0.01);
    }

    #[test]
    fn converting_rotates_once_in_0_8s_and_reduce_motion_stops_all_frames() {
        let theme = sample_theme(EffectiveColorScheme::Dark);
        let quarter = layout_voice_bar(
            &VoiceBarInput {
                theme: &theme,
                scale: 2.0,
                phase: VoiceBarPhase::Converting,
                text: "我这边大概七点到",
                level: 0.0,
                time: Duration::from_millis(200),
                reduce_motion: false,
            },
            fake_measure,
        )
        .unwrap();
        assert!(quarter.next_frame.is_some());
        let rot = quarter
            .items
            .iter()
            .find_map(|item| match item {
                VoiceBarItem::Icon {
                    icon: VoiceBarIcon::Loader,
                    rotation_rad,
                    ..
                } => Some(*rotation_rad),
                _ => None,
            })
            .unwrap();
        assert!((rot - FRAC_PI_2).abs() < 0.01, "got {rot}");

        // reduce_motion: no rotation, static 10px level bars, next_frame == None.
        let reduced_conv = layout_voice_bar(
            &VoiceBarInput {
                theme: &theme,
                scale: 1.0,
                phase: VoiceBarPhase::Converting,
                text: "转换中",
                level: 0.0,
                time: Duration::from_millis(200),
                reduce_motion: true,
            },
            fake_measure,
        )
        .unwrap();
        assert_eq!(reduced_conv.next_frame, None);
        let reduced_rot = reduced_conv
            .items
            .iter()
            .find_map(|item| match item {
                VoiceBarItem::Icon { rotation_rad, .. } => Some(*rotation_rad),
                _ => None,
            })
            .unwrap();
        assert_eq!(reduced_rot, 0.0);

        let reduced_listen = layout_voice_bar(
            &VoiceBarInput {
                theme: &theme,
                scale: 1.0,
                phase: VoiceBarPhase::Listening,
                text: "",
                level: 0.9,
                time: Duration::from_millis(200),
                reduce_motion: true,
            },
            fake_measure,
        )
        .unwrap();
        assert_eq!(reduced_listen.next_frame, None);
        let rects = reduced_listen
            .items
            .iter()
            .find_map(|item| match item {
                VoiceBarItem::LevelBars { rects, .. } => Some(*rects),
                _ => None,
            })
            .unwrap();
        for rect in rects {
            assert!((rect.height - LEVEL_BAR_REDUCED_HEIGHT).abs() < 0.01);
        }
    }

    #[test]
    fn sanitizes_corner_radius_line_breaks_and_non_finite_geometry() {
        for bad_radius in [-10.0, f32::NAN, f32::NEG_INFINITY, f32::INFINITY] {
            let mut theme = sample_theme(EffectiveColorScheme::Light);
            theme.panel.corner_radius = bad_radius;
            let layout = layout_voice_bar(
                &VoiceBarInput {
                    theme: &theme,
                    scale: 1.5,
                    phase: VoiceBarPhase::Listening,
                    text: "第一行\n第二行\r\n第三行\r\r第四行",
                    level: 0.4,
                    time: Duration::ZERO,
                    reduce_motion: true,
                },
                fake_measure,
            )
            .unwrap();
            assert_eq!(layout.corner_radius, 0.0, "radius={bad_radius:?}");
            let rendered = layout
                .items
                .iter()
                .find_map(|item| match item {
                    VoiceBarItem::Text { text, .. } => Some(text.as_str()),
                    _ => None,
                })
                .unwrap();
            assert_eq!(rendered, "第一行 第二行 第三行 第四行");
            assert!(!rendered.contains('\n') && !rendered.contains('\r'));
        }

        let bar = Size {
            width: 200.0,
            height: BAR_HEIGHT,
        };
        let valid_work = Rect::new(10.0, 20.0, 1280.0, 720.0);
        let valid_caret = Rect::new(100.0, 200.0, 2.0, 18.0);

        for bad_work in [
            Rect::new(f32::NAN, 0.0, 1000.0, 800.0),
            Rect::new(0.0, f32::INFINITY, 1000.0, 800.0),
            Rect::new(0.0, 0.0, f32::NAN, 800.0),
            Rect::new(0.0, 0.0, 1000.0, f32::NEG_INFINITY),
            Rect::new(f32::MAX, 0.0, f32::MAX, 800.0),
        ] {
            let p = place_voice_bar(valid_caret, bar, bad_work, 1.0);
            assert_eq!(p, Point { x: 0.0, y: 0.0 }, "work={bad_work:?}");
        }

        for bad_caret in [
            Rect::new(f32::NAN, 200.0, 2.0, 18.0),
            Rect::new(100.0, f32::NAN, 2.0, 18.0),
            Rect::new(f32::INFINITY, f32::NEG_INFINITY, 2.0, 18.0),
            Rect::new(100.0, 200.0, 2.0, f32::NAN),
            Rect::new(100.0, f32::MAX, 2.0, 18.0),
        ] {
            let p = place_voice_bar(bad_caret, bar, valid_work, 1.0);
            assert!(p.x.is_finite() && p.y.is_finite(), "caret={bad_caret:?} -> {p:?}");
            assert!(
                p.x >= valid_work.x && p.x <= valid_work.right() - bar.width,
                "x out of work_area for caret={bad_caret:?}: {p:?}"
            );
            assert!(
                p.y >= valid_work.y && p.y <= valid_work.bottom() - bar.height,
                "y out of work_area for caret={bad_caret:?}: {p:?}"
            );
        }
    }

    #[test]
    fn error_phases_expose_exact_copy_icons_buttons_and_no_next_frame() {
        let theme = sample_theme(EffectiveColorScheme::Light);
        let cases = [
            (
                VoiceBarPhase::NoPermission,
                Some(VoiceBarIcon::MicrophoneOff),
                "没有麦克风权限",
                Some(("去开启", VoiceBarButtonAction::OpenMicrophoneSettings)),
            ),
            (
                VoiceBarPhase::NoModel,
                Some(VoiceBarIcon::Download),
                "还没有语音模型",
                Some(("去下载", VoiceBarButtonAction::OpenModelDownload)),
            ),
            (
                VoiceBarPhase::NoMicrophone,
                Some(VoiceBarIcon::MicrophoneOff),
                "没有找到麦克风",
                None,
            ),
            (VoiceBarPhase::Failed, None, "没有识别成功", None),
            (VoiceBarPhase::StartFailed, None, "语音输入没有启动", None),
        ];

        for (phase, expected_icon, expected_text, expected_btn) in cases {
            // Only a missing model may be named by the host.
            let text = if phase == VoiceBarPhase::NoModel { " " } else { "ignored" };
            let layout = layout_voice_bar(
                &VoiceBarInput {
                    theme: &theme,
                    scale: 1.0,
                    phase,
                    text,
                    level: 0.0,
                    time: Duration::ZERO,
                    reduce_motion: false,
                },
                fake_measure,
            )
            .unwrap();
            assert_eq!(layout.next_frame, None, "{phase:?}");

            let actual_icon = layout.items.iter().find_map(|item| match item {
                VoiceBarItem::Icon { icon, .. } => Some(*icon),
                _ => None,
            });
            assert_eq!(actual_icon, expected_icon, "{phase:?}");

            let actual_text = layout.items.iter().find_map(|item| match item {
                VoiceBarItem::Text { text, .. } => Some(text.as_str()),
                _ => None,
            });
            assert_eq!(actual_text, Some(expected_text), "{phase:?}");

            let actual_btn = layout.items.iter().find_map(|item| match item {
                VoiceBarItem::Button {
                    label,
                    rect,
                    action,
                    ..
                } => Some((label.as_str(), *action, *rect)),
                _ => None,
            });
            match expected_btn {
                Some((exp_label, exp_action)) => {
                    let (label, action, rect) = actual_btn.expect("button");
                    assert_eq!(label, exp_label);
                    assert_eq!(action, exp_action);
                    assert_eq!(
                        layout.button_at(rect.x + rect.width * 0.5, rect.y + rect.height * 0.5),
                        Some(exp_action)
                    );
                    assert_eq!(layout.button_at(-1.0, -1.0), None);
                }
                None => assert!(actual_btn.is_none(), "{phase:?}"),
            }
        }
        assert_eq!(
            VoiceBarButtonAction::OpenModelDownload.uri(),
            Some("keytao://ime/voice")
        );
        assert_eq!(VoiceBarButtonAction::OpenMicrophoneSettings.uri(), None);
    }

    #[test]
    fn contrast_is_at_least_4_5_across_every_built_in_theme_and_low_contrast_override() {
        let temp_dir = std::env::temp_dir().join(format!(
            "keytao-voice-bar-contrast-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&temp_dir);
        std::fs::create_dir_all(&temp_dir).unwrap();
        let theme_file = temp_dir.join("theme.yaml");
        let built_ins = list_themes(&theme_file).unwrap();
        assert!(!built_ins.is_empty());

        for item in &built_ins {
            if apply_theme(&theme_file, &item.id).is_err() {
                continue;
            }
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let resolved =
                    resolve_theme_from_paths_with_system_scheme(None, Some(&theme_file), scheme);
                let layout = layout_voice_bar(
                    &VoiceBarInput {
                        theme: &resolved,
                        scale: 1.0,
                        phase: VoiceBarPhase::NoModel,
                        text: "",
                        level: 0.0,
                        time: Duration::ZERO,
                        reduce_motion: false,
                    },
                    fake_measure,
                )
                .unwrap();
                let bg = effective_background(&resolved);
                let text_ratio = contrast_ratio(bg, layout.foreground);
                assert!(
                    text_ratio >= 4.5,
                    "{} {:?}: text contrast {text_ratio:.2} < 4.5",
                    item.id,
                    scheme
                );
                let btn = layout
                    .items
                    .iter()
                    .find_map(|it| match it {
                        VoiceBarItem::Button {
                            background,
                            foreground,
                            ..
                        } => Some((*background, *foreground)),
                        _ => None,
                    })
                    .unwrap();
                let btn_ratio = contrast_ratio(btn.0, btn.1);
                assert!(
                    btn_ratio >= 4.5,
                    "{} {:?}: button contrast {btn_ratio:.2} < 4.5",
                    item.id,
                    scheme
                );
            }
        }

        // Deliberately unreadable theme foreground is replaced with readable ink.
        let mut broken = sample_theme(EffectiveColorScheme::Light);
        broken.panel.background = RgbaColor {
            red: 245,
            green: 245,
            blue: 245,
            alpha: 255,
        };
        broken.candidate.foreground = RgbaColor {
            red: 235,
            green: 235,
            blue: 235,
            alpha: 255,
        };
        let fixed = layout_voice_bar(
            &VoiceBarInput {
                theme: &broken,
                scale: 1.0,
                phase: VoiceBarPhase::Failed,
                text: "",
                level: 0.0,
                time: Duration::ZERO,
                reduce_motion: false,
            },
            fake_measure,
        )
        .unwrap();
        assert!(contrast_ratio(broken.panel.background, fixed.foreground) >= 4.5);

        let _ = std::fs::remove_dir_all(&temp_dir);
    }

    #[test]
    fn placement_positions_below_clamps_horizontally_and_flips_above() {
        let work = Rect::new(0.0, 0.0, 1000.0, 600.0);
        let bar = Size {
            width: 240.0,
            height: 38.0,
        };

        // Room below: 8 px below caret, left edge at caret.
        let normal = place_voice_bar(Rect::new(100.0, 200.0, 2.0, 20.0), bar, work, 1.0);
        assert_eq!(normal, Point { x: 100.0, y: 228.0 });

        // Near right edge: clamped inside work area.
        let right = place_voice_bar(Rect::new(900.0, 200.0, 2.0, 20.0), bar, work, 1.0);
        assert_eq!(right, Point { x: 760.0, y: 228.0 });

        // Near bottom edge: flips 8 px above caret.
        let bottom = place_voice_bar(Rect::new(100.0, 560.0, 2.0, 20.0), bar, work, 1.0);
        assert_eq!(bottom, Point { x: 100.0, y: 514.0 });

        // HiDPI scale=2: gap is 16 px.
        let scaled = place_voice_bar(
            Rect::new(100.0, 200.0, 4.0, 40.0),
            Size {
                width: 480.0,
                height: 76.0,
            },
            Rect::new(0.0, 0.0, 2000.0, 1200.0),
            2.0,
        );
        assert_eq!(scaled, Point { x: 100.0, y: 256.0 });
    }

    #[test]
    fn icon_commands_are_finite_and_inside_24x24_box() {
        for icon in [
            VoiceBarIcon::Microphone,
            VoiceBarIcon::Loader,
            VoiceBarIcon::MicrophoneOff,
            VoiceBarIcon::Download,
        ] {
            let cmds = icon_path_commands(icon);
            assert!(!cmds.is_empty(), "{icon:?}");
            for cmd in cmds {
                match cmd {
                    PathCmd::MoveTo { x, y } | PathCmd::LineTo { x, y } => {
                        assert!((0.0..=24.0).contains(&x), "{icon:?} x={x}");
                        assert!((0.0..=24.0).contains(&y), "{icon:?} y={y}");
                    }
                    PathCmd::CubicTo {
                        x1,
                        y1,
                        x2,
                        y2,
                        x,
                        y,
                    } => {
                        for v in [x1, y1, x2, y2, x, y] {
                            assert!(v.is_finite() && (-2.0..=26.0).contains(&v), "{icon:?} {v}");
                        }
                    }
                    PathCmd::Close => {}
                }
            }
        }
    }

    #[test]
    fn fade_state_respects_140ms_and_reduce_motion() {
        let (op0, dy0, next0) = fade_state(Duration::ZERO, true, false);
        assert_eq!(op0, 0.0);
        assert!((dy0 + 3.0).abs() < 0.01);
        assert!(next0.is_some());

        let (op_done, dy_done, next_done) = fade_state(Duration::from_millis(140), true, false);
        assert_eq!(op_done, 1.0);
        assert_eq!(dy_done, 0.0);
        assert_eq!(next_done, None);

        let (op_red, dy_red, next_red) = fade_state(Duration::ZERO, true, true);
        assert_eq!(op_red, 1.0);
        assert_eq!(dy_red, 0.0);
        assert_eq!(next_red, None);
    }

    /// Proof renderer: paints the five mockup states over built-in themes (light
    /// and dark) into `.agent-runs/redesign/voice/pc/`.
    #[test]
    #[ignore = "renders visual proof PNGs into .agent-runs/redesign/voice/pc/"]
    fn render_voice_bar_proof_pngs() {
        use std::path::PathBuf;
        use tiny_skia::{
            Color, FillRule, LineCap, LineJoin, Paint, PathBuilder, Pixmap, Stroke, Transform,
        };

        let out_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../../.agent-runs/redesign/voice/pc");
        std::fs::create_dir_all(&out_dir).unwrap();

        let font = load_system_cjk_font();
        let measure = |text: &str, px: f32, _w: FontWeight| -> Size {
            if let Some(ref font) = font {
                let width: f32 = text
                    .chars()
                    .map(|ch| font.metrics(ch, px).advance_width)
                    .sum();
                let height = font
                    .horizontal_line_metrics(px)
                    .map(|m| m.new_line_size)
                    .unwrap_or(px * 1.2);
                Size { width, height }
            } else {
                fake_measure(text, px, _w)
            }
        };

        let states: [(&str, VoiceBarPhase, &str, f32); 5] = [
            ("listening-empty", VoiceBarPhase::Listening, "", 0.65),
            (
                "listening-text",
                VoiceBarPhase::Listening,
                "我这边大概七点",
                0.75,
            ),
            (
                "converting",
                VoiceBarPhase::Converting,
                "我这边大概七点到，你们先点菜吧。",
                0.0,
            ),
            ("no-permission", VoiceBarPhase::NoPermission, "", 0.0),
            ("no-model", VoiceBarPhase::NoModel, "", 0.0),
        ];

        let theme_ids = [
            "keytao.standard",
            "keytao.macos",
            "keytao.windows",
            "keytao.gnome",
            "keytao.celadon",
            "keytao.night-watch",
            "keytao.frosted-glass",
            "keytao.cinnabar",
            "keytao.qinghua",
            "keytao.terminal",
            "keytao.high-contrast",
            "keytao.neon",
        ];

        let scale = 2.0_f32;
        let pad_outer = 24.0 * scale;
        let row_gap = 18.0 * scale;
        let col_gap = 28.0 * scale;

        for theme_id in theme_ids {
            let light = resolve_built_in(theme_id, EffectiveColorScheme::Light);
            let dark = resolve_built_in(theme_id, EffectiveColorScheme::Dark);

            let col_w = (BAR_MAX_WIDTH + 32.0) * scale;
            let row_h = (BAR_HEIGHT + 12.0) * scale;
            let width = (pad_outer * 2.0 + col_w * 2.0 + col_gap).ceil() as u32;
            let height = (pad_outer * 2.0
                + states.len() as f32 * row_h
                + (states.len() - 1) as f32 * row_gap)
                .ceil() as u32;

            let mut pixmap = Pixmap::new(width, height).unwrap();
            // Left half: light backdrop; right half: dark backdrop.
            let mid_x = (pad_outer + col_w + col_gap * 0.5).round();
            fill_rect_solid(
                &mut pixmap,
                Rect::new(0.0, 0.0, mid_x, height as f32),
                RgbaColor {
                    red: 233,
                    green: 237,
                    blue: 246,
                    alpha: 255,
                },
            );
            fill_rect_solid(
                &mut pixmap,
                Rect::new(mid_x, 0.0, width as f32 - mid_x, height as f32),
                RgbaColor {
                    red: 22,
                    green: 24,
                    blue: 31,
                    alpha: 255,
                },
            );

            for (col, resolved) in [&light, &dark].into_iter().enumerate() {
                let origin_x = pad_outer + col as f32 * (col_w + col_gap);
                for (row, &(_name, phase, text, level)) in states.iter().enumerate() {
                    let origin_y = pad_outer + row as f32 * (row_h + row_gap);
                    let layout = layout_voice_bar(
                        &VoiceBarInput {
                            theme: resolved,
                            scale,
                            phase,
                            text,
                            level,
                            time: Duration::from_millis(220),
                            reduce_motion: false,
                        },
                        measure,
                    )
                    .unwrap();
                    draw_voice_bar_skia(
                        &mut pixmap,
                        &layout,
                        origin_x,
                        origin_y,
                        font.as_ref(),
                    );
                }
            }

            let short = theme_id.strip_prefix("keytao.").unwrap_or(theme_id);
            pixmap.save_png(out_dir.join(format!("{short}.png"))).unwrap();
        }

        // Also render a dedicated overflow-fade proof (long Chinese sentence).
        let light = sample_theme(EffectiveColorScheme::Light);
        let dark = sample_theme(EffectiveColorScheme::Dark);
        let long = "对了，明天的会改到下午三点，地点不变，资料我晚上发到群里，大家记得提前看。";
        let width = ((BAR_MAX_WIDTH + 60.0) * scale).ceil() as u32;
        let height = ((BAR_HEIGHT * 2.0 + 70.0) * scale).ceil() as u32;
        let mut overflow_pm = Pixmap::new(width, height).unwrap();
        fill_rect_solid(
            &mut overflow_pm,
            Rect::new(0.0, 0.0, width as f32, height as f32 * 0.5),
            RgbaColor {
                red: 233,
                green: 237,
                blue: 246,
                alpha: 255,
            },
        );
        fill_rect_solid(
            &mut overflow_pm,
            Rect::new(0.0, height as f32 * 0.5, width as f32, height as f32 * 0.5),
            RgbaColor {
                red: 22,
                green: 24,
                blue: 31,
                alpha: 255,
            },
        );
        for (idx, resolved) in [&light, &dark].into_iter().enumerate() {
            let layout = layout_voice_bar(
                &VoiceBarInput {
                    theme: resolved,
                    scale,
                    phase: VoiceBarPhase::Listening,
                    text: long,
                    level: 0.85,
                    time: Duration::from_millis(150),
                    reduce_motion: false,
                },
                measure,
            )
            .unwrap();
            let y = 18.0 * scale + idx as f32 * (height as f32 * 0.5);
            draw_voice_bar_skia(&mut overflow_pm, &layout, 30.0 * scale, y, font.as_ref());
        }
        overflow_pm
            .save_png(out_dir.join("overflow-fade.png"))
            .unwrap();

        fn sk_color(c: RgbaColor) -> Color {
            Color::from_rgba8(c.red, c.green, c.blue, c.alpha)
        }

        fn fill_rect_solid(pm: &mut Pixmap, rect: Rect, color: RgbaColor) {
            if let Some(r) = tiny_skia::Rect::from_xywh(rect.x, rect.y, rect.width, rect.height) {
                let mut paint = Paint::default();
                paint.set_color(sk_color(color));
                pm.fill_rect(r, &paint, Transform::identity(), None);
            }
        }

        fn rounded_rect_path(rect: Rect, radius: f32) -> Option<tiny_skia::Path> {
            let r = radius.clamp(0.0, (rect.width * 0.5).min(rect.height * 0.5));
            let k = r * 0.552_284_8;
            let (x0, y0, x1, y1) = (rect.x, rect.y, rect.right(), rect.bottom());
            let mut pb = PathBuilder::new();
            pb.move_to(x0 + r, y0);
            pb.line_to(x1 - r, y0);
            if r > 0.0 {
                pb.cubic_to(x1 - r + k, y0, x1, y0 + r - k, x1, y0 + r);
            }
            pb.line_to(x1, y1 - r);
            if r > 0.0 {
                pb.cubic_to(x1, y1 - r + k, x1 - r + k, y1, x1 - r, y1);
            }
            pb.line_to(x0 + r, y1);
            if r > 0.0 {
                pb.cubic_to(x0 + r - k, y1, x0, y1 - r + k, x0, y1 - r);
            }
            pb.line_to(x0, y0 + r);
            if r > 0.0 {
                pb.cubic_to(x0, y0 + r - k, x0 + r - k, y0, x0 + r, y0);
            }
            pb.close();
            pb.finish()
        }

        fn draw_voice_bar_skia(
            pm: &mut Pixmap,
            layout: &VoiceBarLayout,
            ox: f32,
            oy: f32,
            font: Option<&fontdue::Font>,
        ) {
            let pill_rect = Rect::new(ox, oy, layout.size.width, layout.size.height);

            // Soft multi-pass shadow approximation.
            if let Some(sh) = layout.shadow {
                for step in (1..=4).rev() {
                    let spread = sh.blur_radius * (step as f32 / 4.0) * 0.45;
                    let alpha = ((f32::from(sh.color.alpha) / 4.0) * (1.0 - step as f32 * 0.14))
                        .clamp(1.0, 255.0) as u8;
                    let shadow_rect = Rect::new(
                        pill_rect.x - spread,
                        pill_rect.y + sh.offset_y - spread * 0.5,
                        pill_rect.width + spread * 2.0,
                        pill_rect.height + spread * 2.0,
                    );
                    if let Some(path) = rounded_rect_path(shadow_rect, layout.corner_radius + spread)
                    {
                        let mut paint = Paint {
                            anti_alias: true,
                            ..Paint::default()
                        };
                        paint.set_color(Color::from_rgba8(
                            sh.color.red,
                            sh.color.green,
                            sh.color.blue,
                            alpha,
                        ));
                        pm.fill_path(&path, &paint, FillRule::Winding, Transform::identity(), None);
                    }
                }
            }

            // Pill background fill + border.
            if let Some(path) = rounded_rect_path(pill_rect, layout.corner_radius) {
                let mut paint = Paint {
                    anti_alias: true,
                    ..Paint::default()
                };
                paint.set_color(sk_color(layout.background));
                pm.fill_path(&path, &paint, FillRule::Winding, Transform::identity(), None);

                if layout.border_width > 0.0 && layout.border_color.alpha > 0 {
                    let mut border_paint = Paint {
                        anti_alias: true,
                        ..Paint::default()
                    };
                    border_paint.set_color(sk_color(layout.border_color));
                    let stroke = Stroke {
                        width: layout.border_width,
                        ..Stroke::default()
                    };
                    pm.stroke_path(&path, &border_paint, &stroke, Transform::identity(), None);
                }
            }

            for item in &layout.items {
                match item {
                    VoiceBarItem::Icon {
                        rect,
                        view_box,
                        stroke_width,
                        color,
                        rotation_rad,
                        commands,
                        ..
                    } => {
                        let mut pb = PathBuilder::new();
                        for cmd in commands {
                            match *cmd {
                                PathCmd::MoveTo { x, y } => pb.move_to(x, y),
                                PathCmd::LineTo { x, y } => pb.line_to(x, y),
                                PathCmd::CubicTo {
                                    x1,
                                    y1,
                                    x2,
                                    y2,
                                    x,
                                    y,
                                } => pb.cubic_to(x1, y1, x2, y2, x, y),
                                PathCmd::Close => pb.close(),
                            }
                        }
                        if let Some(path) = pb.finish() {
                            let sx = rect.width / view_box;
                            let sy = rect.height / view_box;
                            let cx = ox + rect.x + rect.width * 0.5;
                            let cy = oy + rect.y + rect.height * 0.5;
                            let half = view_box * 0.5;
                            let transform = Transform::from_translate(-half, -half)
                                .post_rotate(rotation_rad.to_degrees())
                                .post_scale(sx, sy)
                                .post_translate(cx, cy);
                            let mut paint = Paint {
                                anti_alias: true,
                                ..Paint::default()
                            };
                            paint.set_color(sk_color(*color));
                            let stroke = Stroke {
                                width: *stroke_width,
                                line_cap: LineCap::Round,
                                line_join: LineJoin::Round,
                                ..Stroke::default()
                            };
                            pm.stroke_path(&path, &paint, &stroke, transform, None);
                        }
                    }
                    VoiceBarItem::LevelBars {
                        rects,
                        corner_radius,
                        color,
                    } => {
                        let mut paint = Paint {
                            anti_alias: true,
                            ..Paint::default()
                        };
                        paint.set_color(sk_color(*color));
                        for r in rects {
                            let shifted = Rect::new(ox + r.x, oy + r.y, r.width, r.height);
                            if let Some(path) = rounded_rect_path(shifted, *corner_radius) {
                                pm.fill_path(
                                    &path,
                                    &paint,
                                    FillRule::Winding,
                                    Transform::identity(),
                                    None,
                                );
                            }
                        }
                    }
                    VoiceBarItem::Text {
                        text,
                        x,
                        y,
                        clip,
                        fade_left,
                        font_size,
                        color,
                        ..
                    } => {
                        if let Some(font) = font {
                            let clip_rect =
                                Rect::new(ox + clip.x, oy + clip.y, clip.width, clip.height);
                            draw_text_clipped(
                                pm,
                                font,
                                text,
                                ox + *x,
                                oy + *y,
                                *font_size,
                                *color,
                                clip_rect,
                                *fade_left,
                            );
                        }
                    }
                    VoiceBarItem::Button {
                        label,
                        rect,
                        corner_radius,
                        background,
                        foreground,
                        font_size,
                        text_x,
                        text_y,
                        ..
                    } => {
                        let btn_rect =
                            Rect::new(ox + rect.x, oy + rect.y, rect.width, rect.height);
                        if let Some(path) = rounded_rect_path(btn_rect, *corner_radius) {
                            let mut paint = Paint {
                                anti_alias: true,
                                ..Paint::default()
                            };
                            paint.set_color(sk_color(*background));
                            pm.fill_path(
                                &path,
                                &paint,
                                FillRule::Winding,
                                Transform::identity(),
                                None,
                            );
                        }
                        if let Some(font) = font {
                            draw_text_clipped(
                                pm,
                                font,
                                label,
                                ox + *text_x,
                                oy + *text_y,
                                *font_size,
                                *foreground,
                                btn_rect,
                                0.0,
                            );
                        }
                    }
                }
            }
        }

        #[allow(clippy::too_many_arguments)]
        fn draw_text_clipped(
            pm: &mut Pixmap,
            font: &fontdue::Font,
            text: &str,
            x: f32,
            y: f32,
            px: f32,
            color: RgbaColor,
            clip: Rect,
            fade_left: f32,
        ) {
            let ascent = font
                .horizontal_line_metrics(px)
                .map(|m| m.ascent)
                .unwrap_or(px * 0.85);
            let baseline = y + ascent;
            let mut pen_x = x;
            let pm_w = pm.width() as i32;
            let pm_h = pm.height() as i32;

            let pixels = pm.pixels_mut();
            for ch in text.chars() {
                let (metrics, bitmap) = font.rasterize(ch, px);
                let gx0 = (pen_x + metrics.xmin as f32).round() as i32;
                let gy0 = (baseline - metrics.height as f32 - metrics.ymin as f32).round() as i32;
                for row in 0..metrics.height {
                    let py = gy0 + row as i32;
                    if py < 0 || py >= pm_h || (py as f32) < clip.y || (py as f32) >= clip.bottom()
                    {
                        continue;
                    }
                    for col in 0..metrics.width {
                        let px_i = gx0 + col as i32;
                        if px_i < 0
                            || px_i >= pm_w
                            || (px_i as f32) < clip.x
                            || (px_i as f32) >= clip.right()
                        {
                            continue;
                        }
                        let cov = bitmap[row * metrics.width + col];
                        if cov == 0 {
                            continue;
                        }
                        let fade = if fade_left > 0.0 {
                            ((px_i as f32 - clip.x) / fade_left).clamp(0.0, 1.0)
                        } else {
                            1.0
                        };
                        let sa = (f32::from(cov) / 255.0)
                            * (f32::from(color.alpha) / 255.0)
                            * fade;
                        if sa <= 0.001 {
                            continue;
                        }
                        let idx = (py as usize) * (pm_w as usize) + (px_i as usize);
                        let dst = pixels[idx];
                        let da = f32::from(dst.alpha()) / 255.0;
                        let out_a = sa + da * (1.0 - sa);
                        let blend = |sc: u8, dc_premul: u8| -> u8 {
                            ((f32::from(sc) * sa + f32::from(dc_premul) * (1.0 - sa))
                                .round()
                                .clamp(0.0, 255.0)) as u8
                        };
                        if let Some(premul) = tiny_skia::PremultipliedColorU8::from_rgba(
                            blend(color.red, dst.red()),
                            blend(color.green, dst.green()),
                            blend(color.blue, dst.blue()),
                            (out_a * 255.0).round().clamp(0.0, 255.0) as u8,
                        ) {
                            pixels[idx] = premul;
                        }
                    }
                }
                pen_x += metrics.advance_width;
            }
        }

        fn load_system_cjk_font() -> Option<fontdue::Font> {
            let candidates = [
                "/System/Library/Fonts/Hiragino Sans GB.ttc",
                "/System/Library/Fonts/STHeiti Medium.ttc",
                "/System/Library/Fonts/STHeiti Light.ttc",
                "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
            ];
            for path in candidates {
                if let Ok(bytes) = std::fs::read(path) {
                    if let Ok(font) = fontdue::Font::from_bytes(
                        bytes,
                        fontdue::FontSettings {
                            collection_index: 0,
                            scale: 40.0,
                            ..fontdue::FontSettings::default()
                        },
                    ) {
                        return Some(font);
                    }
                }
            }
            None
        }
    }
}
