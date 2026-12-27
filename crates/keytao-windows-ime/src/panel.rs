//! Candidate panel renderer — direct port of keytao-linux-ime/src/panel.rs.
//!
//! Renders to a raw BGRA pixel buffer.  On Windows this buffer is fed to
//! UpdateLayeredWindow; on Linux to wl_shm / XCB image upload.
//!
use keytao_core::ImeState;
use keytao_theme::{
    panel_hit::{fit_candidate_widths, layout, PanelClick, PanelGeometry, PanelHitAreas, PanelRect},
    preedit_caret_color, resolved_panel_shadow, scaled_candidate_panel, CandidatePanelInput,
    CandidatePanelModel, CommentPosition, PanelOrientation, ResolvedImeTheme, RgbaColor,
    ThemeCandidate, ThemeResolver, UiCapabilities,
};
use std::{
    borrow::Cow,
    cell::RefCell,
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock},
};
use tiny_skia::*;

#[path = "../../keytao-theme/src/ai_sparkle.rs"]
mod ai_sparkle;
#[path = "../../keytao-theme/src/panel_background.rs"]
mod panel_background;
use panel_background::{draw_rounded_rect, PanelBackground};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum AiPanelBadge {
    #[default]
    None,
    Loading {
        leading: bool,
    },
    Ready {
        leading: bool,
    },
}

impl AiPanelBadge {
    pub(crate) fn from_state(state: &ImeState) -> Self {
        if state.prediction_loading {
            Self::Loading {
                leading: state.prediction,
            }
        } else if state.prediction || state.cloud_start.is_some() {
            Self::Ready {
                leading: state.prediction,
            }
        } else {
            Self::None
        }
    }

    pub(crate) fn is_visible(self) -> bool {
        !matches!(self, Self::None)
    }

    pub(crate) fn is_loading(self) -> bool {
        matches!(self, Self::Loading { .. })
    }

    fn is_leading(self) -> bool {
        matches!(self, Self::Loading { leading: true } | Self::Ready { leading: true })
    }
}

use crate::{
    color_emoji::{
        composite_premultiplied_rgba, text_clusters, ColorEmojiGlyph, ColorEmojiRasterizer,
    },
    globals::dll_related_dirs,
    outline_font::{FontData, Metrics, OutlineFont},
};

// ── Font loader ───────────────────────────────────────────────────────────────

const FONT_PROBE_SIZE: f32 = 24.0;

pub struct FontSet {
    family: String,
    fonts: Vec<Arc<OutlineFont>>,
}

impl FontSet {
    /// First visible glyph in fallback order.
    pub fn rasterize(&self, ch: char, size: f32) -> Option<(Metrics, Vec<u8>)> {
        self.fonts.iter().find_map(|font| {
            if !font.has_glyph(ch) {
                return None;
            }
            let (metrics, bitmap) = font.rasterize(ch, size);
            (ch.is_whitespace()
                || (metrics.width > 0
                    && metrics.height > 0
                    && bitmap.iter().any(|alpha| *alpha != 0)))
            .then_some((metrics, bitmap))
        })
    }
}

/// Mapped pages are shared with GDI and other hosts instead of private memory.
fn map_font(path: &Path) -> Option<FontData> {
    let file = std::fs::File::open(path).ok()?;
    // SAFETY: callers pass system fonts only, and Windows refuses to truncate a mapped file.
    let data = unsafe { memmap2::Mmap::map(&file) }.ok()?;
    Some(Arc::new(data))
}

/// A mapping would block uninstalling or replacing a font that the user installed.
fn read_font(path: &Path) -> Option<FontData> {
    Some(Arc::new(std::fs::read(path).ok()?))
}

fn is_system_font(path: &Path) -> bool {
    let root = std::env::var_os("SystemRoot").unwrap_or_else(|| r"C:\Windows".into());
    path.parent().is_some_and(|dir| {
        dir.as_os_str()
            .eq_ignore_ascii_case(Path::new(&root).join("Fonts"))
    })
}

fn has_visible_sample(font: &OutlineFont, samples: &[char]) -> bool {
    samples.iter().any(|sample| {
        if !font.has_glyph(*sample) {
            return false;
        }
        let (metrics, bitmap) = font.rasterize(*sample, FONT_PROBE_SIZE);
        metrics.width > 0 && metrics.height > 0 && bitmap.iter().any(|alpha| *alpha != 0)
    })
}

fn load_font_with_samples(path: &str, samples: &[char]) -> Option<OutlineFont> {
    let data = map_font(Path::new(path))?;
    for collection_index in 0..16 {
        let Some(font) = OutlineFont::new(Arc::clone(&data), collection_index) else {
            if collection_index == 0 {
                tracing::debug!("rejected unreadable font: {path}");
            }
            break;
        };
        if has_visible_sample(&font, samples) {
            tracing::info!("loaded font: {path} (collection index {collection_index})");
            return Some(font);
        }
    }
    None
}

fn font_database() -> &'static fontdb::Database {
    keytao_theme::font_resolution::system_font_database()
}

/// Share the active theme's faces and the default CJK/emoji fallbacks process-wide.
pub fn load_font(family: Option<&str>) -> Option<Arc<FontSet>> {
    static DEFAULT_FONTS: OnceLock<FontSet> = OnceLock::new();
    static FONTS: Mutex<Option<Arc<FontSet>>> = Mutex::new(None);
    let family = family.unwrap_or("").trim();
    let mut cached = FONTS.lock().unwrap_or_else(|error| error.into_inner());
    if let Some(fonts) = cached.as_ref().filter(|fonts| fonts.family == family) {
        return Some(Arc::clone(fonts));
    }
    let mut fonts = Vec::new();
    for name in family
        .split(',')
        .map(str::trim)
        .filter(|name| !name.is_empty())
    {
        let database = font_database();
        let Some(id) = database.query(&fontdb::Query {
            families: &[fontdb::Family::Name(name)],
            ..Default::default()
        }) else {
            continue;
        };
        let Some((fontdb::Source::File(path), index)) = database.face_source(id) else {
            continue;
        };
        let data = if is_system_font(&path) {
            map_font(&path)
        } else {
            read_font(&path)
        };
        if let Some(font) = data.and_then(|data| OutlineFont::new(data, index)) {
            fonts.push(Arc::new(font));
        }
    }
    if DEFAULT_FONTS.get().is_none() {
        if let Some(defaults) = load_font_set() {
            let _ = DEFAULT_FONTS.set(defaults);
        }
    }
    if let Some(defaults) = DEFAULT_FONTS.get() {
        fonts.extend(defaults.fonts.iter().cloned());
    }
    if fonts.is_empty() {
        return None;
    }
    let fonts = Arc::new(FontSet {
        family: family.to_owned(),
        fonts,
    });
    *cached = Some(Arc::clone(&fonts));
    Some(fonts)
}

fn load_font_set() -> Option<FontSet> {
    const TEXT_PATHS: &[&str] = &[
        r"C:\Windows\Fonts\msyh.ttc", // Microsoft YaHei
        r"C:\Windows\Fonts\msyhbd.ttc",
        r"C:\Windows\Fonts\simsun.ttc",   // SimSun
        r"C:\Windows\Fonts\simhei.ttf",   // SimHei
        r"C:\Windows\Fonts\STZHONGS.TTF", // STZhongSong
        r"C:\Windows\Fonts\NotoSansCJK-Regular.ttc",
    ];

    const FALLBACK_PATHS: &[&str] = &[
        r"C:\Windows\Fonts\seguiemj.ttf", // Segoe UI Emoji
        r"C:\Windows\Fonts\seguisym.ttf", // Segoe UI Symbol
        r"C:\Windows\Fonts\segoeui.ttf",  // Segoe UI
    ];

    let mut fonts = Vec::new();
    for path in TEXT_PATHS {
        if let Some(font) = load_font_with_samples(path, &['中', '候']) {
            fonts.push(Arc::new(font));
            break;
        }
    }
    if fonts.is_empty() {
        tracing::warn!("no CJK font found; candidate text may be blank");
        return None;
    }

    let fallback_samples = ['🚫', '😀', '⚠', '♥', '✓', '☯'];
    for path in FALLBACK_PATHS {
        if let Some(font) = load_font_with_samples(path, &fallback_samples) {
            fonts.push(Arc::new(font));
        }
    }
    if fonts.len() == 1 {
        tracing::warn!("no Windows emoji or symbol fallback font found");
    }

    Some(FontSet {
        family: String::new(),
        fonts,
    })
}

// ── Renderer ──────────────────────────────────────────────────────────────────

type RasterizedGlyph = (Metrics, Arc<[u8]>);

const MAX_MONO_GLYPHS: usize = 1024;
const MAX_COLOR_GLYPHS: usize = 256;

enum ColorEmojiBackend {
    Uninitialized,
    Ready(ColorEmojiRasterizer),
    Unavailable,
}

type ShadowCacheKey = (u32, u32, u32, u32);

struct CandidateMeasurements {
    width: f32,
    label_width: f32,
    wrong_width: f32,
    text_width: f32,
    text_extra_height: f32,
    content_height: f32,
}

pub struct PanelRenderer {
    fonts: Arc<FontSet>,
    background: RefCell<PanelBackground>,
    glyph_cache: RefCell<HashMap<(char, u32), Option<RasterizedGlyph>>>,
    color_glyph_cache: RefCell<HashMap<u32, HashMap<String, Option<ColorEmojiGlyph>>>>,
    color_emoji: RefCell<ColorEmojiBackend>,
    shadow_cache: RefCell<Option<(ShadowCacheKey, Pixmap, u32)>>,
}

pub struct RenderedPanel {
    pub pixels: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub shadow_inset: u32,
    pub hit_areas: PanelHitAreas,
}

impl RenderedPanel {
    fn empty() -> Self {
        Self {
            pixels: Vec::new(),
            width: 0,
            height: 0,
            shadow_inset: 0,
            hit_areas: PanelHitAreas::default(),
        }
    }
}

impl PanelRenderer {
    pub fn new(fonts: Arc<FontSet>) -> Self {
        Self {
            fonts,
            background: RefCell::default(),
            glyph_cache: RefCell::new(HashMap::new()),
            color_glyph_cache: RefCell::new(HashMap::new()),
            color_emoji: RefCell::new(ColorEmojiBackend::Uninitialized),
            shadow_cache: RefCell::new(None),
        }
    }

    pub fn font_family(&self) -> &str {
        &self.fonts.family
    }

    /// Render panel to a premultiplied BGRA byte buffer plus the hit areas the
    /// window needs for mouse selection.
    #[cfg(test)]
    pub fn render(
        &self,
        model: &CandidatePanelModel,
        scale: f32,
        theme: ResolvedImeTheme,
        available_width: f32,
        preedit_caret: Option<usize>,
    ) -> RenderedPanel {
        self.render_with_pointer(
            model,
            scale,
            &theme,
            available_width,
            preedit_caret,
            None,
            None,
            AiPanelBadge::None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn render_with_pointer(
        &self,
        model: &CandidatePanelModel,
        scale: f32,
        theme: &ResolvedImeTheme,
        available_width: f32,
        preedit_caret: Option<usize>,
        hovered: Option<PanelClick>,
        pressed: Option<PanelClick>,
        ai_badge: AiPanelBadge,
    ) -> RenderedPanel {
        let mut theme = scaled_candidate_panel(theme);
        let scale = scale_candidate_ui_metrics(&mut theme, scale);
        let font_size = theme.font.size;
        let label_size = theme.font.label_size;
        let comment_size = theme.font.comment_size;
        let preedit_size = theme.font.preedit_size;
        let panel_pad_left = theme.panel.padding_left;
        let panel_pad_right = theme.panel.padding_right;
        let panel_pad_top = theme.panel.padding_top;
        let panel_pad_bottom = theme.panel.padding_bottom;
        let panel_gap = theme.panel.gap;
        let option_pad_x = theme.candidate.padding_x;
        let option_pad_y = theme.candidate.padding_y;
        let inline_gap = theme.candidate.inline_gap;
        let comment_below = theme.candidate.comment_position == CommentPosition::Below;
        let align_stacked_row = comment_below
            && model.orientation == PanelOrientation::Horizontal
            && model
                .candidates
                .iter()
                .any(|candidate| candidate.comment.is_some());
        let single_line_height = if comment_below {
            font_size.max(label_size)
        } else {
            font_size.max(label_size).max(comment_size)
        };
        let measurements: Vec<_> = model
            .candidates
            .iter()
            .map(|candidate| {
                let label_width = self.text_width(&candidate.label, label_size);
                let wrong_width = candidate
                    .replace
                    .as_deref()
                    .filter(|s| !s.is_empty())
                    .map_or(0.0, |wrong| {
                        self.text_width(wrong, font_size) + inline_gap * 0.6
                    });
                let (text_width, text_extra_height) =
                    self.text_block_dimensions(&candidate.text, font_size);
                let combined_text_width = wrong_width + text_width;
                let (word_width, extra_height) = match candidate.comment.as_deref() {
                    Some(comment) => {
                        let (comment_width, comment_extra_height) =
                            self.text_block_dimensions(comment, comment_size);
                        if comment_below {
                            (
                                combined_text_width.max(comment_width),
                                text_extra_height
                                    + inline_gap * 0.5
                                    + comment_size
                                    + comment_extra_height,
                            )
                        } else {
                            (
                                combined_text_width + inline_gap + comment_width,
                                text_extra_height.max(comment_extra_height),
                            )
                        }
                    }
                    None => (combined_text_width, text_extra_height),
                };
                CandidateMeasurements {
                    width: option_pad_x * 2.0 + label_width + inline_gap + word_width,
                    label_width,
                    wrong_width,
                    text_width,
                    text_extra_height,
                    content_height: single_line_height + extra_height,
                }
            })
            .collect();
        let row_content_height = measurements
            .iter()
            .map(|measure| measure.content_height)
            .fold(single_line_height, f32::max);
        let padded_height = |content_height| {
            theme
                .candidate
                .min_height
                .max(content_height + option_pad_y * 2.0)
        };
        let option_height = padded_height(row_content_height);
        let show_ai_badge = ai_badge.is_visible();
        let ai_phase = ai_badge.is_loading().then(ai_sparkle::ai_sparkle_phase);
        let ai_color = ai_sparkle::ai_accent_color(&theme);
        if ai_badge.is_loading() && model.candidates.is_empty() && model.preedit.is_none() {
            let pill_h = (option_height + panel_pad_top + panel_pad_bottom)
                .ceil()
                .max(1.0) as u32;
            let pill_w = (pill_h as f32 + 8.0 * scale).ceil().max(1.0) as u32;
            let Some(mut pm) = Pixmap::new(pill_w, pill_h) else {
                return RenderedPanel::empty();
            };
            pm.fill(Color::from_rgba8(0, 0, 0, 0));
            self.background.borrow_mut().draw(
                &mut pm,
                theme.panel.background_image.as_deref(),
                pill_h as f32 * 0.5,
                theme.panel.background,
                theme.panel.border_color,
                theme.panel.border_width,
                None,
                theme.panel.material,
            );
            let icon_size = (18.0 * scale).min(option_height * 0.72);
            ai_sparkle::draw_ai_sparkle(
                &mut pm,
                pill_w as f32 * 0.5,
                pill_h as f32 * 0.5,
                icon_size,
                ai_color,
                ai_phase,
            );
            let (pm, inset) = self.with_panel_shadow(pm, pill_h as f32 * 0.5, theme.panel.shadow, scale);
            let (width, height) = (pm.width(), pm.height());
            let mut out = pm.take();
            for px in out.chunks_exact_mut(4) {
                px.swap(0, 2);
            }
            return RenderedPanel {
                pixels: out,
                width,
                height,
                hit_areas: PanelHitAreas::default(),
                shadow_inset: inset,
            };
        }
        let ai_badge_slot = if show_ai_badge { 24.0 * scale } else { 0.0 };
        let ai_divider_w = scale.max(1.0);
        let ai_divider_slot = if show_ai_badge && !model.candidates.is_empty() {
            panel_gap + ai_divider_w + panel_gap
        } else {
            0.0
        };
        let ai_horizontal_extra =
            if show_ai_badge && model.orientation == PanelOrientation::Horizontal {
                ai_badge_slot + ai_divider_slot
            } else {
                0.0
            };
        let ai_leading = show_ai_badge
            && ai_badge.is_leading()
            && model.orientation == PanelOrientation::Horizontal;
        let option_heights = (model.orientation == PanelOrientation::Vertical).then(|| {
            measurements
                .iter()
                .map(|measure| padded_height(measure.content_height))
                .collect::<Vec<_>>()
        });
        let nav_button = theme.navigation.button_size;
        let nav_count = usize::from(model.navigation.can_go_previous)
            + usize::from(model.navigation.can_go_next);
        let nav_width = if nav_count == 0 {
            0.0
        } else {
            nav_count as f32 * nav_button + nav_count.saturating_sub(1) as f32 * panel_gap
        };
        let has_preedit = model.preedit.is_some();
        let vertical_ai_header =
            show_ai_badge && model.orientation == PanelOrientation::Vertical && !has_preedit;
        let nav_in_header =
            model.orientation == PanelOrientation::Vertical && has_preedit && nav_count > 0;
        let header_row_height = if has_preedit {
            let base = if nav_in_header {
                preedit_size.max(nav_button)
            } else {
                preedit_size
            };
            if show_ai_badge && model.orientation == PanelOrientation::Vertical {
                base.max(ai_badge_slot)
            } else {
                base
            }
        } else if vertical_ai_header {
            ai_badge_slot
        } else {
            0.0
        };
        let has_body = !model.candidates.is_empty() || (!nav_in_header && nav_count > 0);
        let preedit_height = if has_preedit || vertical_ai_header {
            header_row_height + if has_body { theme.panel.preedit_gap } else { 0.0 }
        } else {
            0.0
        };
        let screen_max_width = (available_width
            - resolved_panel_shadow(theme.panel.shadow)
                .map_or(0.0, |shadow| (shadow.margin * scale).ceil() * 2.0))
        .floor()
        .max(1.0);
        let width_limit = theme
            .ui
            .candidate_panel_max_width
            .unwrap_or(keytao_theme::DEFAULT_CANDIDATE_PANEL_MAX_WIDTH);
        let max_width = screen_max_width.min((width_limit * scale).floor().max(1.0));
        let inner_width = (max_width - panel_pad_left - panel_pad_right).max(0.0);
        let navigation_space = |candidate_count| {
            if nav_count == 0 {
                0.0
            } else {
                nav_width + panel_gap * if candidate_count == 0 { 1.0 } else { 2.0 }
            }
        };
        let natural_widths: Vec<_> = measurements.iter().map(|measure| measure.width).collect();
        let option_widths = if model.orientation == PanelOrientation::Horizontal {
            let count = natural_widths.len();
            let budget = inner_width
                - navigation_space(count)
                - ai_horizontal_extra
                - count.saturating_sub(1) as f32 * panel_gap;
            if natural_widths.iter().sum::<f32>() <= budget {
                natural_widths
            } else {
                let selected = model
                    .candidates
                    .iter()
                    .position(|option| option.selected)
                    .unwrap_or(0);
                let ellipsis_width = self.char_advance('…', font_size);
                let minimum_widths: Vec<_> = model
                    .candidates
                    .iter()
                    .zip(&measurements)
                    .enumerate()
                    .map(|(index, (candidate, measure))| {
                        let leading_width = if index.abs_diff(selected) <= 1 {
                            candidate
                                .text
                                .chars()
                                .next()
                                .map_or(0.0, |ch| self.char_advance(ch, font_size))
                        } else {
                            0.0
                        };
                        option_pad_x * 2.0
                            + measure.label_width + inline_gap + leading_width + ellipsis_width
                    })
                    .collect();
                fit_candidate_widths(&natural_widths, &minimum_widths, selected, budget)
            }
        } else {
            let mut widths: Vec<_> = natural_widths
                .into_iter()
                .map(|width| width.min(inner_width))
                .collect();
            if theme.candidate.vertical_full_width {
                let max_option_width = widths.iter().copied().fold(0.0, f32::max);
                widths.fill(max_option_width);
            }
            widths
        };
        let preedit_width = model
            .preedit
            .as_ref()
            .map(|preedit| self.text_width(preedit, preedit_size))
            .unwrap_or(0.0);
        let header_width = if has_preedit {
            let mut width = preedit_width;
            if show_ai_badge && model.orientation == PanelOrientation::Vertical {
                width += panel_gap + ai_badge_slot;
            }
            if nav_in_header {
                width += panel_gap + nav_width;
            }
            width
        } else if vertical_ai_header {
            ai_badge_slot
        } else {
            0.0
        };
        let (content_width, content_height) = if model.orientation == PanelOrientation::Vertical {
            let max_option_width = option_widths.iter().copied().fold(0.0, f32::max);
            let candidate_height = option_heights
                .as_ref()
                .map_or(model.candidates.len() as f32 * option_height, |heights| {
                    heights.iter().sum()
                })
                + model.candidates.len().saturating_sub(1) as f32 * panel_gap;
            (
                max_option_width.max(if nav_in_header { 0.0 } else { nav_width }),
                preedit_height
                    + candidate_height
                    + if !nav_in_header && nav_count > 0 {
                        panel_gap + nav_button
                    } else {
                        0.0
                    },
            )
        } else {
            let count = option_widths.iter().filter(|width| **width > 0.0).count();
            let candidate_width =
                option_widths.iter().sum::<f32>() + count.saturating_sub(1) as f32 * panel_gap;
            (
                candidate_width + ai_horizontal_extra + navigation_space(count),
                preedit_height + option_height,
            )
        };
        let width = theme
            .panel
            .min_width
            .max(content_width.max(header_width) + panel_pad_left + panel_pad_right)
            .ceil()
            .max(1.0)
            .min(max_width) as u32;
        let height = (content_height + panel_pad_top + panel_pad_bottom)
            .min(theme.panel.max_height)
            .ceil()
            .max(1.0) as u32;

        let Some(mut pm) = Pixmap::new(width, height) else {
            tracing::warn!("candidate panel: failed to allocate pixmap {width}x{height}");
            return RenderedPanel::empty();
        };
        pm.fill(Color::from_rgba8(0, 0, 0, 0));
        self.background.borrow_mut().draw(
            &mut pm,
            theme.panel.background_image.as_deref(),
            theme.panel.corner_radius,
            theme.panel.background,
            theme.panel.border_color,
            theme.panel.border_width,
            None,
            theme.panel.material,
        );

        let mut y = panel_pad_top;
        if let Some(preedit) = model.preedit.as_ref() {
            let preedit_top = y + (header_row_height - preedit_size) * 0.5;
            self.draw_text_with_caret(
                &mut pm,
                preedit,
                panel_pad_left,
                preedit_top + preedit_size,
                bgra(theme.candidate.foreground),
                preedit_size,
                preedit_caret
                    .map(|index| (index, bgra(preedit_caret_color(theme.candidate.foreground)))),
            );
            y += preedit_height;
        } else if vertical_ai_header {
            y += preedit_height;
        }

        let header_right_x = panel_pad_left
            + content_width
                .max(header_width)
                .max((theme.panel.min_width - panel_pad_left - panel_pad_right).max(0.0))
                .min(inner_width);
        let candidates_pad_x = if ai_leading {
            panel_pad_left + ai_badge_slot + ai_divider_slot
        } else {
            panel_pad_left
        };
        let mut hit_areas = layout(&PanelGeometry {
            vertical: model.orientation == PanelOrientation::Vertical,
            pad_x: candidates_pad_x,
            top: y,
            gap: panel_gap,
            option_widths: &option_widths,
            option_height,
            option_heights: option_heights.as_deref(),
            nav_button,
            can_go_previous: model.navigation.can_go_previous,
            can_go_next: model.navigation.can_go_next,
            header_nav: nav_in_header
                .then_some((header_right_x, panel_pad_top + header_row_height * 0.5)),
        });
        let last_visible = option_widths.iter().rposition(|width| *width > 0.0);
        if show_ai_badge && model.orientation == PanelOrientation::Horizontal && !ai_leading {
            for rect in hit_areas
                .previous_page
                .iter_mut()
                .chain(hit_areas.next_page.iter_mut())
            {
                rect.x += ai_horizontal_extra;
            }
        }
        let draw_divider = |pm: &mut Pixmap, x: f32, cy: f32| {
            let h = (option_height * 0.56).max(12.0 * scale);
            let color = RgbaColor {
                red: theme.candidate.foreground.red,
                green: theme.candidate.foreground.green,
                blue: theme.candidate.foreground.blue,
                alpha: 38,
            };
            draw_rounded_rect(pm, x, cy - h * 0.5, ai_divider_w, h, 0.0, color, color, 0.0);
        };
        if show_ai_badge {
            let icon_size = (18.0 * scale).min(option_height * 0.72);
            if model.orientation == PanelOrientation::Vertical {
                let cy = panel_pad_top + header_row_height * 0.5;
                let cx = if vertical_ai_header {
                    panel_pad_left + ai_badge_slot * 0.5
                } else if nav_in_header {
                    header_right_x - nav_width - panel_gap - ai_badge_slot * 0.5
                } else {
                    header_right_x - ai_badge_slot * 0.5
                };
                ai_sparkle::draw_ai_sparkle(&mut pm, cx, cy, icon_size, ai_color, ai_phase);
            } else if ai_leading {
                let cy = y + option_height * 0.5;
                ai_sparkle::draw_ai_sparkle(
                    &mut pm,
                    panel_pad_left + ai_badge_slot * 0.5,
                    cy,
                    icon_size,
                    ai_color,
                    ai_phase,
                );
                if !model.candidates.is_empty() {
                    draw_divider(&mut pm, panel_pad_left + ai_badge_slot + panel_gap, cy);
                }
            } else {
                let cy = y + option_height * 0.5;
                let tail_x = last_visible
                    .map(|idx| hit_areas.candidates[idx].x + hit_areas.candidates[idx].width)
                    .unwrap_or(panel_pad_left);
                if !model.candidates.is_empty() {
                    draw_divider(&mut pm, tail_x + panel_gap, cy);
                }
                let cx = tail_x + ai_divider_slot + ai_badge_slot * 0.5;
                ai_sparkle::draw_ai_sparkle(&mut pm, cx, cy, icon_size, ai_color, ai_phase);
            }
        }
        for (index, ((candidate, measure), rect)) in model
            .candidates
            .iter()
            .zip(measurements.iter())
            .zip(hit_areas.candidates.iter())
            .enumerate()
        {
            if rect.width <= 0.0 {
                continue;
            }
            let content_height = if model.orientation == PanelOrientation::Horizontal {
                row_content_height
            } else {
                measure.content_height
            };
            self.draw_candidate_option(
                &mut pm,
                candidate,
                *rect,
                measure,
                content_height,
                single_line_height,
                scale,
                &theme,
                align_stacked_row,
                hovered == Some(PanelClick::Candidate(index)),
                pressed == Some(PanelClick::Candidate(index)),
            );
            if theme.candidate.separator_visible && last_visible.is_some_and(|last| index < last) {
                let (x, y, width, height) = if model.orientation == PanelOrientation::Vertical {
                    (
                        rect.x,
                        rect.y + rect.height + panel_gap * 0.5,
                        rect.width,
                        scale,
                    )
                } else {
                    (
                        rect.x + rect.width + panel_gap * 0.5,
                        rect.y,
                        scale,
                        rect.height,
                    )
                };
                draw_rounded_rect(
                    &mut pm,
                    x,
                    y,
                    width,
                    height,
                    0.0,
                    theme.candidate.separator_color,
                    theme.candidate.separator_color,
                    0.0,
                );
            }
        }
        for (rect, glyph, target) in [
            (hit_areas.previous_page, "‹", PanelClick::PreviousPage),
            (hit_areas.next_page, "›", PanelClick::NextPage),
        ] {
            if let Some(rect) = rect {
                if hovered == Some(target) {
                    draw_rounded_rect(
                        &mut pm,
                        rect.x,
                        rect.y,
                        rect.width,
                        rect.height,
                        theme.navigation.corner_radius,
                        theme.navigation.hover_background,
                        theme.navigation.hover_background,
                        0.0,
                    );
                }
                self.draw_text(
                    &mut pm,
                    glyph,
                    rect.x + rect.width * 0.35,
                    rect.y + (rect.height + font_size) * 0.5 - 3.0 * scale,
                    bgra(theme.navigation.foreground),
                    font_size,
                );
            }
        }
        let (pm, inset) =
            self.with_panel_shadow(pm, theme.panel.corner_radius, theme.panel.shadow, scale);
        let (width, height) = (pm.width(), pm.height());
        // Preserve Windows' integer-pixel hit bounds after drawing at subpixel positions.
        for rect in hit_areas
            .candidates
            .iter_mut()
            .chain(hit_areas.previous_page.iter_mut())
            .chain(hit_areas.next_page.iter_mut())
        {
            rect.x += inset as f32;
            rect.y += inset as f32;
            rect.x = rect.x.floor() as i32 as f32;
            rect.y = rect.y.floor() as i32 as f32;
            rect.width = rect.width.ceil() as i32 as f32;
            rect.height = rect.height.ceil() as i32 as f32;
        }

        // Convert tiny-skia RGBA → BGRA (platform convention for both Windows and Linux)
        let mut out: Vec<u8> = pm.data().to_vec();
        for px in out.chunks_exact_mut(4) {
            px.swap(0, 2); // R ↔ B
        }

        RenderedPanel {
            pixels: out,
            width,
            height,
            shadow_inset: inset,
            hit_areas,
        }
    }

    pub fn render_mode_hint(
        &self,
        ascii_mode: bool,
        scale: f32,
        mut theme: ResolvedImeTheme,
        switch_hint: Option<&str>,
    ) -> RenderedPanel {
        scale_candidate_ui_metrics(&mut theme, scale);
        let model = theme.mode_hint_model(ascii_mode);
        let font_size = theme.mode_hint.font_size;
        let padding = font_size / 6.0;
        let label = switch_hint.unwrap_or(&model.text);
        let (text_left, text_bottom, text_right, text_top) = self.text_bounds(label, font_size);
        let text_width = text_right - text_left;
        let text_height = text_top - text_bottom;
        let width = theme
            .mode_hint
            .width
            .max(text_width + padding * 2.0)
            .ceil()
            .max(1.0) as u32;
        let height = theme
            .mode_hint
            .height
            .max(text_height + padding * 2.0)
            .ceil()
            .max(1.0) as u32;

        let Some(mut pm) = Pixmap::new(width, height) else {
            tracing::warn!("mode hint: failed to allocate pixmap {width}x{height}");
            return RenderedPanel::empty();
        };
        self.background.borrow_mut().draw(
            &mut pm,
            theme.panel.background_image.as_deref(),
            theme.mode_hint.corner_radius.min(height as f32 / 2.0),
            theme.mode_hint.background,
            theme.mode_hint.border_color,
            theme.mode_hint.border_width,
            Some(scale),
            theme.panel.material,
        );

        let x = (width as f32 - text_width) * 0.5 - text_left;
        let baseline = (height as f32 - text_height) * 0.5 + text_top;
        let outline = theme.mode_hint_outline_color();
        let offset = (font_size * 0.04).max(1.0);
        for (dx, dy) in [(0.0, -offset), (-offset, 0.0), (offset, 0.0), (0.0, offset)] {
            self.draw_text(&mut pm, label, x + dx, baseline + dy, bgra(outline), font_size);
        }
        self.draw_text(
            &mut pm,
            label,
            x,
            baseline,
            bgra(theme.mode_hint.foreground),
            font_size,
        );

        let (pm, shadow_inset) = self.with_panel_shadow(
            pm,
            theme.mode_hint.corner_radius,
            theme.mode_hint.shadow,
            scale,
        );
        let (width, height) = (pm.width(), pm.height());
        let mut out: Vec<u8> = pm.data().to_vec();
        for px in out.chunks_exact_mut(4) {
            px.swap(0, 2);
        }

        RenderedPanel {
            pixels: out,
            width,
            height,
            shadow_inset,
            hit_areas: PanelHitAreas::default(),
        }
    }

    pub fn mode_hint_duration_ms(theme: &ResolvedImeTheme) -> u32 {
        (theme.mode_hint.duration * 1000.0)
            .round()
            .clamp(150.0, 4000.0) as u32
    }

    #[allow(clippy::too_many_arguments)]
    fn draw_candidate_option(
        &self,
        pm: &mut Pixmap,
        candidate: &keytao_theme::CandidateOptionModel,
        rect: PanelRect,
        measure: &CandidateMeasurements,
        content_height: f32,
        single_line_height: f32,
        scale: f32,
        theme: &keytao_theme::ResolvedImeTheme,
        align_stacked_row: bool,
        hovered: bool,
        pressed: bool,
    ) {
        let option = &theme.candidate;
        let PanelRect {
            x,
            y,
            width,
            height,
        } = rect;
        let label_size = theme.font.label_size;
        let font_size = theme.font.size;
        let comment_size = theme.font.comment_size;
        let background = if pressed {
            option.pressed_background
        } else if candidate.selected {
            option.selected_background
        } else if hovered {
            option.hover_background
        } else {
            option.background
        };
        let border = if candidate.selected {
            option.selected_border_color
        } else {
            option.border_color
        };
        draw_rounded_rect(
            pm,
            x,
            y,
            width,
            height,
            option.corner_radius,
            background,
            border,
            option.border_width,
        );

        let label_x = x + option.padding_x;
        let text_x = label_x + measure.label_width + option.inline_gap;
        let text_area = x + width - option.padding_x - text_x;
        let comment_below =
            option.comment_position == CommentPosition::Below && candidate.comment.is_some();
        let comment_gap = option.inline_gap * 0.5;
        let first_baseline = if comment_below || align_stacked_row {
            single_line_height
        } else {
            (single_line_height + font_size) * 0.5
        };
        let baseline = y + (height - content_height) * 0.5 + first_baseline - 3.0 * scale;
        let label_color = if candidate.selected {
            option.selected_label_color
        } else {
            option.label_color
        };
        let text_color = if pressed {
            option.pressed_foreground
        } else if candidate.selected {
            option.selected_foreground
        } else {
            option.foreground
        };
        let comment_color = if candidate.selected {
            option.selected_comment_color
        } else {
            option.comment_color
        };
        let ellipsis_width = self.char_advance('…', font_size);
        if text_area < measure.text_width.min(ellipsis_width) - 0.01 {
            if width >= ellipsis_width {
                let line = text_block_lines(&candidate.text).next().unwrap_or_default();
                let text = self.ellipsize(line.trim(), font_size, width - 0.01);
                let text = if text.is_empty() { "…" } else { &text };
                self.draw_text(
                    pm,
                    text,
                    x + (width - self.text_width(text, font_size)) * 0.5,
                    baseline,
                    bgra(text_color),
                    font_size,
                );
            }
            return;
        }
        if let Some(color) = option
            .selected_indicator_color
            .filter(|color| candidate.selected && color.alpha > 0)
        {
            let indicator_width = (3.0 * scale).min(option.padding_x / 3.0).min(width / 3.0);
            let indicator_height = (20.0 * scale).min(height * 0.55);
            if indicator_width >= 1.0 && indicator_height >= 1.0 {
                draw_rounded_rect(
                    pm,
                    x + indicator_width,
                    y + (height - indicator_height) * 0.5,
                    indicator_width,
                    indicator_height,
                    indicator_width * 0.5,
                    color,
                    color,
                    0.0,
                );
            }
        }
        self.draw_text(
            pm,
            &candidate.label,
            label_x,
            baseline,
            bgra(label_color),
            label_size,
        );
        let mut word_draw_x = text_x;
        let mut word_area = text_area;
        if let Some(wrong) = candidate.replace.as_deref().filter(|s| !s.is_empty()) {
            let strike_color = RgbaColor {
                red: 221,
                green: 85,
                blue: 85,
                alpha: 220,
            };
            let wrong_text_w = self.text_width(wrong, font_size);
            self.draw_text(
                pm,
                wrong,
                word_draw_x,
                baseline,
                bgra(strike_color),
                font_size,
            );
            let strike_h = (1.5 * scale).max(1.0);
            let strike_y = baseline - font_size * 0.34;
            draw_rounded_rect(
                pm,
                word_draw_x,
                strike_y,
                wrong_text_w.min(word_area.max(0.0)),
                strike_h,
                0.0,
                strike_color,
                strike_color,
                0.0,
            );
            word_draw_x += measure.wrong_width;
            word_area = (word_area - measure.wrong_width).max(0.0);
        }
        self.draw_text_block(
            pm,
            &candidate.text,
            word_draw_x,
            baseline,
            bgra(text_color),
            font_size,
            word_area,
        );
        if let Some(comment) = candidate.comment.as_ref() {
            let (comment_x, comment_baseline) = if comment_below {
                (
                    text_x,
                    baseline + measure.text_extra_height + comment_gap + comment_size,
                )
            } else {
                (
                    text_x + measure.wrong_width + measure.text_width + option.inline_gap,
                    baseline,
                )
            };
            self.draw_text_block(
                pm,
                comment,
                comment_x,
                comment_baseline,
                bgra(comment_color),
                comment_size,
                x + width - option.padding_x - comment_x,
            );
        }
    }

    fn text_block_dimensions(&self, text: &str, size: f32) -> (f32, f32) {
        let mut width = 0.0_f32;
        let mut extra_lines = 0;
        for (index, line) in text_block_lines(text).enumerate() {
            width = width.max(self.text_width(line, size));
            extra_lines = index;
        }
        let extra_height = if extra_lines == 0 {
            0.0
        } else {
            extra_lines as f32 * self.line_advance(size)
        };
        (width, extra_height)
    }

    fn line_advance(&self, size: f32) -> f32 {
        self.fonts
            .fonts
            .iter()
            .map(|font| font.horizontal_line_metrics(size).new_line_size)
            .fold(size * 1.25, f32::max)
    }

    fn draw_text_block(
        &self,
        pm: &mut Pixmap,
        text: &str,
        x: f32,
        baseline: f32,
        color: [u8; 4],
        size: f32,
        width: f32,
    ) {
        if width <= 0.0 {
            return;
        }
        let step = if text.contains('\n') {
            self.line_advance(size)
        } else {
            0.0
        };
        for (index, line) in text_block_lines(text).enumerate() {
            let text = self.ellipsize(line, size, width);
            self.draw_text(pm, &text, x, baseline + index as f32 * step, color, size);
        }
    }

    fn ellipsize<'a>(&self, text: &'a str, size: f32, width: f32) -> Cow<'a, str> {
        let ellipsis_width = self.char_advance('…', size);
        let mut remaining = width + 0.01;
        let mut end = 0;
        for cluster in text_clusters(text) {
            remaining -= self.cluster_advance(&cluster, size);
            if remaining < 0.0 {
                return if ellipsis_width <= width {
                    format!("{}…", &text[..end]).into()
                } else {
                    "".into()
                };
            }
            if remaining >= ellipsis_width {
                end = cluster.byte_end;
            }
        }
        text.into()
    }

    fn draw_text(
        &self,
        pm: &mut Pixmap,
        text: &str,
        x: f32,
        baseline: f32,
        color: [u8; 4],
        size: f32,
    ) {
        self.draw_text_with_caret(pm, text, x, baseline, color, size, None);
    }

    fn draw_text_with_caret(
        &self,
        pm: &mut Pixmap,
        text: &str,
        mut x: f32,
        baseline: f32,
        color: [u8; 4],
        size: f32,
        caret: Option<(usize, [u8; 4])>,
    ) {
        for cluster in text_clusters(text) {
            let draw_color = match caret {
                Some((caret_index, caret_color)) if caret_index == cluster.char_start => {
                    caret_color
                }
                _ => color,
            };
            if cluster.is_emoji {
                if let Some(glyph) = self.rasterize_color_emoji(cluster.text, size) {
                    let gx = (x + glyph.xmin as f32) as i32;
                    let gy = (baseline - glyph.height as f32 - glyph.ymin as f32) as i32;
                    composite_premultiplied_rgba(
                        pm,
                        gx,
                        gy,
                        glyph.width,
                        glyph.height,
                        &glyph.rgba,
                        draw_color[3],
                    );
                    x += glyph.advance_width;
                    continue;
                }
            }
            for ch in cluster.text.chars() {
                if is_zero_width_emoji_component(ch) {
                    continue;
                }
                let Some((metrics, bitmap)) = self.rasterize_char(ch, size) else {
                    x += size * 0.5;
                    continue;
                };
                let gx = (x + metrics.xmin as f32) as i32;
                let gy = (baseline - metrics.height as f32 - metrics.ymin as f32) as i32;
                for row in 0..metrics.height {
                    for col in 0..metrics.width {
                        let alpha = bitmap[row * metrics.width + col];
                        if alpha == 0 {
                            continue;
                        }
                        let px = gx + col as i32;
                        let py = gy + row as i32;
                        if px < 0
                            || py < 0
                            || px >= pm.width() as i32
                            || py >= pm.height() as i32
                        {
                            continue;
                        }
                        let a = alpha as f32 / 255.0 * draw_color[3] as f32 / 255.0;
                        let off = (py as usize * pm.width() as usize + px as usize) * 4;
                        let d = pm.data_mut();
                        d[off] = lerp(d[off], draw_color[2], a); // R
                        d[off + 1] = lerp(d[off + 1], draw_color[1], a); // G
                        d[off + 2] = lerp(d[off + 2], draw_color[0], a); // B
                        d[off + 3] = (255.0 * a + d[off + 3] as f32 * (1.0 - a)).round() as u8;
                    }
                }
                x += metrics.advance_width;
            }
        }
    }

    fn text_width(&self, text: &str, size: f32) -> f32 {
        text_clusters(text)
            .map(|cluster| self.cluster_advance(&cluster, size))
            .sum()
    }

    fn cluster_advance(&self, cluster: &crate::color_emoji::TextCluster<'_>, size: f32) -> f32 {
        if cluster.is_emoji {
            if let Some(glyph) = self.rasterize_color_emoji(cluster.text, size) {
                return glyph.advance_width;
            }
        }
        cluster
            .text
            .chars()
            .map(|ch| self.char_advance(ch, size))
            .sum()
    }

    fn char_advance(&self, ch: char, size: f32) -> f32 {
        if is_zero_width_emoji_component(ch) {
            0.0
        } else {
            self.rasterize_char(ch, size)
                .map_or(size * 0.5, |(metrics, _)| metrics.advance_width)
        }
    }

    fn text_bounds(&self, text: &str, size: f32) -> (f32, f32, f32, f32) {
        let mut advance = 0.0;
        let mut left = 0.0_f32;
        let mut right = 0.0_f32;
        let mut bottom = f32::INFINITY;
        let mut top = f32::NEG_INFINITY;
        for cluster in text_clusters(text) {
            if cluster.is_emoji {
                if let Some(glyph) = self.rasterize_color_emoji(cluster.text, size) {
                    if glyph.width > 0 && glyph.height > 0 {
                        left = left.min(advance + glyph.xmin as f32);
                        right = right.max(advance + glyph.xmin as f32 + glyph.width as f32);
                        bottom = bottom.min(glyph.ymin as f32);
                        top = top.max(glyph.ymin as f32 + glyph.height as f32);
                    }
                    advance += glyph.advance_width;
                    continue;
                }
            }
            for ch in cluster.text.chars() {
                if is_zero_width_emoji_component(ch) {
                    continue;
                }
                if let Some((metrics, _)) = self.rasterize_char(ch, size) {
                    if metrics.width > 0 && metrics.height > 0 {
                        left = left.min(advance + metrics.xmin as f32);
                        right = right.max(advance + metrics.xmin as f32 + metrics.width as f32);
                        bottom = bottom.min(metrics.ymin as f32);
                        top = top.max(metrics.ymin as f32 + metrics.height as f32);
                    }
                    advance += metrics.advance_width;
                } else {
                    advance += size * 0.5;
                }
            }
        }
        if !bottom.is_finite() {
            bottom = 0.0;
            top = size;
        }
        (left, bottom, right.max(advance), top)
    }

    fn rasterize_color_emoji(&self, cluster: &str, size: f32) -> Option<ColorEmojiGlyph> {
        if self.fonts.fonts.is_empty() {
            return None;
        }
        let size_bits = size.to_bits();
        if let Some(cached) = self
            .color_glyph_cache
            .borrow()
            .get(&size_bits)
            .and_then(|bucket| bucket.get(cluster))
        {
            return cached.clone();
        }
        let glyph = {
            let mut backend = self.color_emoji.borrow_mut();
            if matches!(*backend, ColorEmojiBackend::Uninitialized) {
                *backend = match ColorEmojiRasterizer::new() {
                    Some(rasterizer) => ColorEmojiBackend::Ready(rasterizer),
                    None => ColorEmojiBackend::Unavailable,
                };
            }
            match &mut *backend {
                ColorEmojiBackend::Ready(rasterizer) => rasterizer.rasterize(cluster, size),
                ColorEmojiBackend::Uninitialized | ColorEmojiBackend::Unavailable => None,
            }
        };
        let mut cache = self.color_glyph_cache.borrow_mut();
        let total: usize = cache.values().map(HashMap::len).sum();
        if total >= MAX_COLOR_GLYPHS {
            cache.clear();
        }
        cache
            .entry(size_bits)
            .or_default()
            .insert(cluster.to_owned(), glyph.clone());
        glyph
    }

    fn rasterize_char(&self, ch: char, size: f32) -> Option<RasterizedGlyph> {
        let key = (ch, size.to_bits());
        if let Some(cached) = self.glyph_cache.borrow().get(&key) {
            return cached.clone();
        }
        let glyph = self
            .fonts
            .rasterize(ch, size)
            .map(|(metrics, bitmap)| (metrics, Arc::from(bitmap)));
        let mut cache = self.glyph_cache.borrow_mut();
        if cache.len() >= MAX_MONO_GLYPHS {
            cache.clear();
        }
        cache.insert(key, glyph.clone());
        glyph
    }

    fn with_panel_shadow(
        &self,
        body: Pixmap,
        radius: f32,
        enabled: bool,
        scale: f32,
    ) -> (Pixmap, u32) {
        if resolved_panel_shadow(enabled).is_none() {
            return (body, 0);
        }
        let key = (body.width(), body.height(), radius.to_bits(), scale.to_bits());
        let (mut result, inset) = {
            let mut cache = self.shadow_cache.borrow_mut();
            if let Some((cached_key, cached_pixmap, cached_inset)) = cache.as_ref() {
                if *cached_key == key {
                    (cached_pixmap.clone(), *cached_inset)
                } else {
                    let Some((built, inset)) = build_panel_shadow_backdrop(
                        body.width(),
                        body.height(),
                        radius,
                        enabled,
                        scale,
                    ) else {
                        return (body, 0);
                    };
                    *cache = Some((key, built.clone(), inset));
                    (built, inset)
                }
            } else {
                let Some((built, inset)) =
                    build_panel_shadow_backdrop(body.width(), body.height(), radius, enabled, scale)
                else {
                    return (body, 0);
                };
                *cache = Some((key, built.clone(), inset));
                (built, inset)
            }
        };
        result.draw_pixmap(
            inset as i32,
            inset as i32,
            body.as_ref(),
            &PixmapPaint::default(),
            Transform::identity(),
            None,
        );
        (result, inset)
    }
}

fn text_block_lines(text: &str) -> impl Iterator<Item = &str> {
    text.split('\n')
        .map(|line| line.strip_suffix('\r').unwrap_or(line))
}

// Emoji sequences are not shaped here; isolated modifiers render as missing-glyph boxes.
fn is_zero_width_emoji_component(ch: char) -> bool {
    matches!(
        ch,
        '\u{fe0e}' | '\u{fe0f}' | '\u{200d}' | '\u{1f3fb}'..='\u{1f3ff}'
    )
}

fn scale_candidate_ui_metrics(theme: &mut ResolvedImeTheme, scale: f32) -> f32 {
    let scale = scale.clamp(0.5, 3.0);

    theme.font.size *= scale;
    theme.font.label_size *= scale;
    theme.font.comment_size *= scale;
    theme.font.preedit_size *= scale;

    theme.panel.border_width *= scale;
    theme.panel.corner_radius *= scale;
    theme.panel.padding_x *= scale;
    theme.panel.padding_y *= scale;
    theme.panel.padding_top *= scale;
    theme.panel.padding_right *= scale;
    theme.panel.padding_bottom *= scale;
    theme.panel.padding_left *= scale;
    theme.panel.gap *= scale;
    theme.panel.preedit_gap *= scale;
    theme.panel.min_width *= scale;
    theme.panel.max_height *= scale;
    theme.panel.screen_margin *= scale;

    theme.candidate.border_width *= scale;
    theme.candidate.corner_radius *= scale;
    theme.candidate.padding_x *= scale;
    theme.candidate.padding_y *= scale;
    theme.candidate.inline_gap *= scale;
    theme.candidate.min_height *= scale;

    theme.navigation.button_size *= scale;
    theme.navigation.corner_radius *= scale;

    theme.mode_hint.border_width *= scale;
    theme.mode_hint.corner_radius *= scale;
    theme.mode_hint.font_size *= scale;
    theme.mode_hint.width *= scale;
    theme.mode_hint.height *= scale;

    scale
}

fn windows_bundled_default_theme_path() -> Option<PathBuf> {
    for base in dll_related_dirs() {
        for candidate in [
            base.join("default-theme.yaml"),
            base.join("theme.yaml"),
            base.join("resources").join("default-theme.yaml"),
            base.join("resources").join("theme.yaml"),
            base.join("share").join("keytao").join("default-theme.yaml"),
        ] {
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    None
}

pub(crate) fn windows_theme_resolver() -> ThemeResolver {
    ThemeResolver::new(
        windows_bundled_default_theme_path().or_else(keytao_theme::default_bundled_theme_path),
        keytao_theme::default_user_theme_path(),
    )
}

#[inline]
fn lerp(a: u8, b: u8, t: f32) -> u8 {
    (a as f32 + (b as f32 - a as f32) * t).round() as u8
}

pub(crate) fn candidate_panel_model(
    state: &ImeState,
    embedded: bool,
    theme: &ResolvedImeTheme,
) -> CandidatePanelModel {
    theme.candidate_panel_model(
        state_to_panel_input(state, embedded),
        &UiCapabilities::full_custom(),
    )
}

fn state_to_panel_input(state: &ImeState, embedded: bool) -> CandidatePanelInput {
    let cloud_start = if state.prediction {
        Some(0)
    } else {
        state.cloud_start
    };
    let candidates: Vec<ThemeCandidate> = state
        .candidates
        .iter()
        .enumerate()
        .map(|(index, candidate)| {
            let is_cloud = cloud_start.is_some_and(|start| index >= start);
            let comment = candidate.comment.clone().or_else(|| {
                if !is_cloud {
                    None
                } else if candidate.replace.is_some() && Some(index) == cloud_start {
                    Some("Tab".into())
                } else {
                    None
                }
            });
            ThemeCandidate {
                text: candidate.text.clone(),
                comment,
                replace: candidate.replace.clone(),
                delete_chars: candidate.delete_chars,
                replace_tail: candidate.replace_tail.clone(),
            }
        })
        .collect();
    let loading_only = state.prediction_loading && cloud_start.is_none() && state.candidates.is_empty();
    CandidatePanelInput {
        preedit: if embedded {
            String::new()
        } else {
            preedit_with_caret(state)
        },
        candidates,
        highlighted_candidate_index: state.highlighted_candidate_index,
        page: if loading_only { 0 } else { state.page },
        is_last_page: loading_only || state.is_last_page,
        select_keys: state.select_keys.clone(),
    }
}

/// `ImeState::cursor` counts Unicode scalar values.
fn preedit_with_caret(state: &ImeState) -> String {
    if state.preedit.is_empty() {
        return String::new();
    }
    let mut text = state.preedit.clone();
    let byte = state
        .preedit
        .char_indices()
        .nth(state.cursor)
        .map_or(text.len(), |(index, _)| index);
    text.insert(byte, '|');
    text
}

fn bgra(color: RgbaColor) -> [u8; 4] {
    [color.blue, color.green, color.red, color.alpha]
}

fn build_panel_shadow_backdrop(
    body_width: u32,
    body_height: u32,
    radius: f32,
    enabled: bool,
    scale: f32,
) -> Option<(Pixmap, u32)> {
    let shadow = resolved_panel_shadow(enabled)?;
    let inset = (shadow.margin * scale).ceil() as u32;
    let mut result = Pixmap::new(body_width + inset * 2, body_height + inset * 2)?;
    let half_width = body_width as f32 * 0.5;
    let half_height = body_height as f32 * 0.5;
    let radius = radius.min(half_width).min(half_height);
    let sigma = shadow.blur_radius * scale * 0.5;
    let offset_y = shadow.offset_y * scale;
    let width = result.width() as usize;
    let height = result.height() as usize;
    let center_x = inset as f32 + half_width;
    let center_y = inset as f32 + half_height;
    let inner_x_start = ((inset as f32 + radius).ceil() as usize).min(width);
    let inner_x_end = ((inset as f32 + body_width as f32 - radius).floor() as usize)
        .max(inner_x_start)
        .min(width);
    let inner_y_start = ((inset as f32 + radius).ceil() as usize).min(height);
    let inner_y_end = ((inset as f32 + body_height as f32 - radius).floor() as usize)
        .max(inner_y_start)
        .min(height);
    let data = result.data_mut();
    for py in 0..height {
        let y = py as f32 + 0.5 - center_y;
        let body_y = y.abs() - half_height + radius;
        let dy = (y - offset_y).abs() - half_height + radius;
        let in_inner_y = py >= inner_y_start && py < inner_y_end;
        let row_offset = py * width * 4;
        for px in 0..width {
            if in_inner_y && px >= inner_x_start && px < inner_x_end {
                continue;
            }
            let dx = (px as f32 + 0.5 - center_x).abs() - half_width + radius;
            // The shadow is exterior chrome and must not tint a translucent panel.
            if dx.max(0.0).hypot(body_y.max(0.0)) + dx.max(body_y).min(0.0) <= radius {
                continue;
            }
            let distance = dx.max(0.0).hypot(dy.max(0.0)) + dx.max(dy).min(0.0) - radius;
            let coverage = if distance <= 0.0 {
                1.0
            } else {
                (-0.5 * (distance / sigma).powi(2)).exp()
            };
            let alpha = shadow.color.alpha as f32 * coverage / 255.0;
            let off = row_offset + px * 4;
            data[off] = (shadow.color.red as f32 * alpha).round() as u8;
            data[off + 1] = (shadow.color.green as f32 * alpha).round() as u8;
            data[off + 2] = (shadow.color.blue as f32 * alpha).round() as u8;
            data[off + 3] = (255.0_f32 * alpha).round() as u8;
        }
    }
    Some((result, inset))
}



#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::{
        is_zero_width_emoji_component, load_font, state_to_panel_input, FontSet, PanelRenderer,
    };
    use keytao_core::ImeState;
    use keytao_theme::{
        CandidatePanelInput, CommentPosition, PanelOrientation, ResolvedImeTheme, ThemeCandidate,
        UiCapabilities,
    };

    #[test]
    fn selected_indicator_paints_only_in_the_selected_gutter() {
        let renderer = PanelRenderer::new(Arc::new(FontSet {
            family: String::new(),
            fonts: Vec::new(),
        }));
        let mut theme = ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.candidate.padding_x = 12.0;
        let model = theme.candidate_panel_model(
            CandidatePanelInput {
                preedit: String::new(),
                candidates: (0..2)
                    .map(|_| ThemeCandidate {
                        text: "word".into(),
                        comment: None,
                        ..ThemeCandidate::default()
                    })
                    .collect(),
                highlighted_candidate_index: 1,
                page: 0,
                is_last_page: true,
                select_keys: None,
            },
            &UiCapabilities::full_custom(),
        );
        let baseline = renderer.render(&model, 2.0, theme.clone(), 1920.0, None);
        theme.candidate.selected_indicator_color = Some(keytao_theme::RgbaColor {
            red: 20,
            green: 140,
            blue: 135,
            alpha: 255,
        });
        let marked = renderer.render(&model, 2.0, theme, 1920.0, None);
        assert_eq!(marked.hit_areas, baseline.hit_areas);
        let selected = marked.hit_areas.candidates[1];
        let mut visible = false;
        for (index, (before, after)) in baseline
            .pixels
            .chunks_exact(4)
            .zip(marked.pixels.chunks_exact(4))
            .enumerate()
        {
            if before != after {
                let x = (index % marked.width as usize) as f32;
                let y = (index / marked.width as usize) as f32;
                assert!(selected.contains(x.into(), y.into()));
                assert!(x < selected.x + 24.0);
                visible |= after == [135, 140, 20, 255];
            }
        }
        assert!(visible);
    }

    #[test]
    fn below_comments_use_their_own_line_and_fit_the_candidate_hit_area() {
        let renderer = PanelRenderer::new(Arc::new(FontSet {
            family: String::new(),
            fonts: Vec::new(),
        }));
        for orientation in [PanelOrientation::Horizontal, PanelOrientation::Vertical] {
            let mut theme = ResolvedImeTheme::default();
            theme.panel.orientation = orientation;
            theme.panel.shadow = false;
            let mut model = theme.candidate_panel_model(
                CandidatePanelInput {
                    preedit: String::new(),
                    candidates: vec![
                        ThemeCandidate {
                            text: "word".into(),
                            comment: Some("reverse lookup".into()),
                            ..ThemeCandidate::default()
                        },
                        ThemeCandidate {
                            text: "word".into(),
                            comment: None,
                            ..ThemeCandidate::default()
                        },
                    ],
                    highlighted_candidate_index: 0,
                    page: 0,
                    is_last_page: true,
                    select_keys: None,
                },
                &UiCapabilities::full_custom(),
            );
            let inline = renderer.render(&model, 1.0, theme.clone(), 1920.0, None);
            theme.candidate.comment_position = CommentPosition::Below;
            let stacked = renderer.render(&model, 1.0, theme.clone(), 1920.0, None);
            let first = stacked.hit_areas.candidates[0];
            let second = stacked.hit_areas.candidates[1];
            assert!(first.width < inline.hit_areas.candidates[0].width);
            assert!(first.height > inline.hit_areas.candidates[0].height);
            assert_eq!(
                stacked.hit_areas.click_at(
                    (first.x + 1.0).into(),
                    (first.y + first.height - 1.0).into()
                ),
                Some(keytao_theme::panel_hit::PanelClick::Candidate(0))
            );
            if orientation == PanelOrientation::Vertical {
                assert_eq!(second.height, inline.hit_areas.candidates[1].height);
                assert!(second.y > inline.hit_areas.candidates[1].y);
            } else {
                assert_eq!(second.height, first.height);
            }
            model.candidates[0].comment = None;
            let unannotated = renderer.render(&model, 1.0, theme, 1920.0, None);
            assert_eq!(
                unannotated.hit_areas.candidates[0].height,
                inline.hit_areas.candidates[0].height
            );
        }
    }

    #[test]
    fn multiline_candidate_text_and_comments_preserve_lines_and_hit_areas() {
        let renderer = PanelRenderer::new(
            load_font(Some("Consolas, Menlo, DejaVu Sans Mono")).expect("load a test font"),
        );
        let report = "AA\r\n\r\n  BB\nCC";
        for orientation in [PanelOrientation::Horizontal, PanelOrientation::Vertical] {
            for comment_position in [
                None,
                Some(CommentPosition::Inline),
                Some(CommentPosition::Below),
            ] {
                let mut theme = ResolvedImeTheme::default();
                theme.panel.orientation = orientation;
                theme.panel.shadow = false;
                let green = keytao_theme::RgbaColor {
                    red: 0,
                    green: 255,
                    blue: 0,
                    alpha: 255,
                };
                if let Some(position) = comment_position {
                    theme.candidate.comment_position = position;
                    theme.candidate.selected_comment_color = green;
                } else {
                    theme.candidate.selected_foreground = green;
                }
                let render = |text: &str| {
                    let candidate = if comment_position.is_some() {
                        ThemeCandidate {
                            text: "word".into(),
                            comment: Some(text.into()),
                            ..ThemeCandidate::default()
                        }
                    } else {
                        ThemeCandidate {
                            text: text.into(),
                            comment: None,
                            ..ThemeCandidate::default()
                        }
                    };
                    let model = theme.candidate_panel_model(
                        CandidatePanelInput {
                            preedit: String::new(),
                            candidates: vec![candidate],
                            highlighted_candidate_index: 0,
                            page: 0,
                            is_last_page: true,
                            select_keys: None,
                        },
                        &UiCapabilities::full_custom(),
                    );
                    renderer.render(&model, 1.0, theme.clone(), 1920.0, None)
                };
                let panel = render(report);
                let single = render("  BB");
                let rect = panel.hit_areas.candidates[0];
                assert_eq!(rect.width, single.hit_areas.candidates[0].width);
                assert!(rect.height > single.hit_areas.candidates[0].height);
                assert_eq!(
                    panel
                        .hit_areas
                        .click_at((rect.x + 1.0).into(), (rect.y + rect.height - 1.0).into(),),
                    Some(super::PanelClick::Candidate(0))
                );
                let mut bands = Vec::new();
                let mut inside_band = false;
                for (y, row) in panel
                    .pixels
                    .chunks_exact(panel.width as usize * 4)
                    .enumerate()
                {
                    if let Some(x) = row.chunks_exact(4).position(|p| p[1] > p[0] && p[1] > p[2]) {
                        if !inside_band {
                            bands.push((x, y));
                        }
                        inside_band = true;
                    } else {
                        inside_band = false;
                    }
                }
                assert_eq!(bands.len(), 3);
                assert!(bands[1].0 > bands[0].0 && bands[1].0 > bands[2].0);
                assert!(bands[1].1 - bands[0].1 > bands[2].1 - bands[1].1);
                let lf = render(&report.replace("\r\n", "\n"));
                assert_eq!(panel.pixels, lf.pixels);
                assert_eq!(panel.hit_areas, lf.hit_areas);
            }
        }
    }

    #[test]
    fn long_candidates_and_comments_respect_panel_and_screen_widths() {
        let renderer = PanelRenderer::new(Arc::new(FontSet {
            family: String::new(),
            fonts: Vec::new(),
        }));
        for orientation in [PanelOrientation::Horizontal, PanelOrientation::Vertical] {
            let mut theme = ResolvedImeTheme::default();
            theme.panel.orientation = orientation;
            for candidate in [
                ThemeCandidate {
                    text: "long candidate ".repeat(6),
                    comment: None,
                    ..ThemeCandidate::default()
                },
                ThemeCandidate {
                    text: "word".into(),
                    comment: Some("reverse_lookup_code ".repeat(6)),
                    ..ThemeCandidate::default()
                },
            ] {
                let model = theme.candidate_panel_model(
                    CandidatePanelInput {
                        preedit: String::new(),
                        candidates: vec![candidate],
                        highlighted_candidate_index: 0,
                        page: 0,
                        is_last_page: true,
                        select_keys: None,
                    },
                    &UiCapabilities::full_custom(),
                );
                for scale in [1.0, 2.0] {
                    let panel = renderer.render(&model, scale, theme.clone(), 1920.0, None);
                    let body_width = panel.width - 2 * panel.shadow_inset;
                    assert!(body_width > 320);
                    assert!(
                        body_width as f32
                            <= keytao_theme::DEFAULT_CANDIDATE_PANEL_MAX_WIDTH * scale
                    );
                    assert_eq!(
                        panel.pixels.len(),
                        (panel.width * panel.height * 4) as usize
                    );
                    let offset = ((panel.height / 2 * panel.width + 321) * 4) as usize;
                    assert!(panel.pixels[offset + 3] > 0);
                    let constrained = renderer.render(&model, scale, theme.clone(), 480.0, None);
                    assert_eq!(constrained.width, 480);
                }
            }
        }
    }

    #[test]
    fn horizontal_overflow_keeps_selected_neighbors_and_paging_inside_the_panel() {
        use keytao_theme::panel_hit::PanelClick;

        let renderer = PanelRenderer::new(Arc::new(FontSet {
            family: String::new(),
            fonts: Vec::new(),
        }));
        let mut theme = ResolvedImeTheme::default();
        theme.panel.orientation = PanelOrientation::Horizontal;
        theme.panel.shadow = false;
        let model = theme.candidate_panel_model(
            CandidatePanelInput {
                preedit: String::new(),
                candidates: (0..6)
                    .map(|i| ThemeCandidate {
                        text: format!("{i} ").repeat(90),
                        comment: None,
                        ..ThemeCandidate::default()
                    })
                    .collect(),
                highlighted_candidate_index: 3,
                page: 1,
                is_last_page: false,
                select_keys: None,
            },
            &UiCapabilities::full_custom(),
        );
        let panel = renderer.render(&model, 1.0, theme, 400.0, None);
        assert_eq!(renderer.ellipsize("候选词条", 20.0, 30.0), "候选…");
        let areas = &panel.hit_areas;
        assert_eq!(areas.candidates.len(), 6);
        for (index, rect) in areas.candidates.iter().enumerate() {
            assert!(rect.x + rect.width <= panel.width as f32);
            if rect.width > 0.0 {
                assert_eq!(
                    areas.click_at(
                        f64::from(rect.x + rect.width * 0.5),
                        f64::from(rect.y + rect.height * 0.5),
                    ),
                    Some(PanelClick::Candidate(index)),
                );
            }
        }
        for rect in &areas.candidates[2..=4] {
            assert!(rect.width > areas.candidates[0].width);
        }
        for rect in [areas.previous_page.unwrap(), areas.next_page.unwrap()] {
            assert!(rect.x + rect.width <= panel.width as f32);
        }
    }

    #[test]
    fn candidate_hit_areas_scale_with_font_size_and_dpi_in_both_orientations() {
        let renderer = PanelRenderer::new(Arc::new(FontSet {
            family: String::new(),
            fonts: Vec::new(),
        }));
        let default_theme = ResolvedImeTheme::default();
        for orientation in [PanelOrientation::Horizontal, PanelOrientation::Vertical] {
            let mut theme = default_theme.clone();
            theme.panel.shadow = false;
            theme.panel.orientation = orientation;
            let model = theme.candidate_panel_model(
                CandidatePanelInput {
                    preedit: "ni".into(),
                    candidates: vec![
                        ThemeCandidate {
                            text: "one".into(),
                            comment: Some("first".into()),
                            ..ThemeCandidate::default()
                        },
                        ThemeCandidate {
                            text: "two".into(),
                            comment: Some("second".into()),
                            ..ThemeCandidate::default()
                        },
                    ],
                    highlighted_candidate_index: 0,
                    page: 1,
                    is_last_page: false,
                    select_keys: None,
                },
                &UiCapabilities::full_custom(),
            );
            // Hit areas snap to whole pixels. The default metrics are exact at 2x, so the
            // ratio below does not multiply a rounding error in the baseline.
            let baseline_scale = 2.0;
            let baseline = renderer.render(&model, baseline_scale, theme.clone(), 1920.0, None);
            for font_size in [10.0, 20.0, 36.0] {
                for dpi_scale in [1.0, 2.0] {
                    theme.font.size = font_size;
                    let rendered = renderer.render(&model, dpi_scale, theme.clone(), 1920.0, None);
                    let ratio = font_size / default_theme.font.size * dpi_scale / baseline_scale;
                    let original = baseline
                        .hit_areas
                        .candidates
                        .iter()
                        .chain(baseline.hit_areas.previous_page.iter())
                        .chain(baseline.hit_areas.next_page.iter());
                    let resized = rendered
                        .hit_areas
                        .candidates
                        .iter()
                        .chain(rendered.hit_areas.previous_page.iter())
                        .chain(rendered.hit_areas.next_page.iter());
                    for (original, resized) in original.zip(resized) {
                        for (expected, actual) in [
                            (original.x, resized.x),
                            (original.y, resized.y),
                            (original.width, resized.width),
                            (original.height, resized.height),
                        ] {
                            assert!((actual as f32 - expected as f32 * ratio).abs() <= 1.0);
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn appearance_file_updates_reach_panel_pixels_without_engine_transport() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("theme.yaml");
        let resolver = keytao_theme::ThemeResolver::with_system_scheme(
            None,
            Some(path.clone()),
            Some(keytao_theme::EffectiveColorScheme::Light),
        );
        let renderer = PanelRenderer::new(Arc::new(FontSet {
            family: String::new(),
            fonts: Vec::new(),
        }));
        let render = || {
            let mut theme = resolver.current();
            theme.panel.shadow = false;
            let model = theme.candidate_panel_model(
                CandidatePanelInput {
                    preedit: String::new(),
                    candidates: Vec::new(),
                    highlighted_candidate_index: 0,
                    page: 0,
                    is_last_page: true,
                    select_keys: None,
                },
                &UiCapabilities::full_custom(),
            );
            renderer.render(&model, 1.0, theme, 1920.0, None)
        };
        let rounded = render();
        keytao_theme::write_ime_ui_settings_to_path(
            &path,
            keytao_theme::UiColorScheme::Light,
            PanelOrientation::Horizontal,
            Some("#4A8DF6".into()),
            ResolvedImeTheme::default().font.size,
            Some(0.0),
            "#2468AC".into(),
        )
        .unwrap();
        let square = render();
        assert_eq!(
            (rounded.width, rounded.height),
            (square.width, square.height)
        );
        let pixel = |panel: &super::RenderedPanel, x: u32, y: u32| {
            let offset = ((y * panel.width + x) * 4) as usize;
            <[u8; 4]>::try_from(&panel.pixels[offset..offset + 4]).unwrap()
        };
        // An empty panel is only as wide as its padding, which caps the corner radius.
        assert_eq!(pixel(&rounded, 1, 1)[3], 0);
        assert!(pixel(&square, 1, 1)[3] > 0);
        let background = pixel(&square, square.width / 2, 3);
        assert_eq!(background[3], 0xF2);
        for (actual, channel) in background[..3].iter().zip([0xACu16, 0x68, 0x24]) {
            let expected = (channel * 0xF2 + 127) / 255;
            assert!((*actual as i32 - expected as i32).abs() <= 1);
        }
    }

    #[test]
    fn mode_hint_uses_resolved_font_and_box_fields() {
        let renderer = PanelRenderer::new(Arc::new(FontSet {
            family: String::new(),
            fonts: Vec::new(),
        }));
        let mut theme = ResolvedImeTheme::default();
        theme.mode_hint.shadow = false;
        let default = renderer.render_mode_hint(false, 1.0, theme.clone(), None);
        assert_eq!(
            (default.width, default.height),
            (theme.mode_hint.width as u32, theme.mode_hint.height as u32)
        );
        theme.mode_hint.english_text = "English".into();
        theme.mode_hint.font_size = 26.0;
        theme.mode_hint.width = 96.0;
        theme.mode_hint.height = 60.0;
        for font_size in [10.0, 20.0, 36.0] {
            for dpi_scale in [1.0, 2.0] {
                theme.font.size = font_size;
                for ascii_mode in [false, true] {
                    let rendered = renderer.render_mode_hint(ascii_mode, dpi_scale, theme.clone(), None);
                    let (width, height) = (rendered.width, rendered.height);
                    let font_size = theme.mode_hint.font_size * dpi_scale;
                    let label = theme.mode_hint_model(ascii_mode).text;
                    let text_width = label.chars().count() as f32 * font_size * 0.5;
                    assert_eq!(
                        width,
                        (theme.mode_hint.width * dpi_scale)
                            .max(text_width + font_size / 3.0)
                            .ceil() as u32
                    );
                    assert_eq!(
                        height,
                        (theme.mode_hint.height * dpi_scale)
                            .max(font_size + font_size / 3.0)
                            .ceil() as u32
                    );
                }
            }
        }
    }

    #[test]
    fn candidate_panel_does_not_duplicate_inline_preedit() {
        let mut state = ImeState::empty();
        state.preedit = "f".to_owned();

        assert!(state_to_panel_input(&state, true).preedit.is_empty());
    }

    #[test]
    fn panel_shows_preedit_when_not_embedded() {
        let mut state = ImeState::empty();
        state.preedit = "ni".to_owned();
        state.cursor = 1;

        assert_eq!(state_to_panel_input(&state, false).preedit, "n|i");
    }

    #[test]
    fn preedit_caret_lands_at_end_when_cursor_past_len() {
        let mut state = ImeState::empty();
        state.preedit = "ni".to_owned();
        state.cursor = 10;

        assert_eq!(state_to_panel_input(&state, false).preedit, "ni|");
    }

    #[test]
    fn loading_only_state_leaves_preedit_empty_when_not_embedded() {
        let mut state = ImeState::empty();
        state.prediction_loading = true;

        let input = state_to_panel_input(&state, false);
        assert!(input.preedit.is_empty());
        assert!(input.candidates.is_empty());
        assert!(input.is_last_page);
    }

    #[test]
    fn preedit_caret_mutes_only_its_glyph_without_moving_letters() {
        let renderer = PanelRenderer::new(load_font(None).expect("load Windows candidate fonts"));
        for (background, foreground) in [
            ([248, 250, 255, 255], [74, 141, 246, 255]),
            ([23, 26, 32, 255], [182, 227, 255, 255]),
        ] {
            for (text, caret_index) in [
                ("|ab", 0),
                ("a||b", 1),
                ("a||b", 2),
                ("ab|", 2),
                ("中|文", 1),
                ("a😀|b", 2),
            ] {
                let mut original = tiny_skia::Pixmap::new(200, 40).unwrap();
                original.fill(tiny_skia::Color::from_rgba8(
                    background[0],
                    background[1],
                    background[2],
                    background[3],
                ));
                let mut muted = original.clone();
                let mut mask = original.clone();
                let caret_color = keytao_theme::preedit_caret_color(keytao_theme::RgbaColor {
                    red: foreground[0],
                    green: foreground[1],
                    blue: foreground[2],
                    alpha: foreground[3],
                });
                renderer.draw_text(&mut original, text, 4.0, 30.0, foreground, 24.0);
                renderer.draw_text_with_caret(
                    &mut muted,
                    text,
                    4.0,
                    30.0,
                    foreground,
                    24.0,
                    Some((
                        caret_index,
                        [
                            caret_color.red,
                            caret_color.green,
                            caret_color.blue,
                            caret_color.alpha,
                        ],
                    )),
                );
                let prefix: String = text.chars().take(caret_index).collect();
                renderer.draw_text(
                    &mut mask,
                    "|",
                    4.0 + renderer.text_width(&prefix, 24.0),
                    30.0,
                    foreground,
                    24.0,
                );
                let mut changed = 0;
                for ((original, muted), mask) in original
                    .data()
                    .chunks_exact(4)
                    .zip(muted.data().chunks_exact(4))
                    .zip(mask.data().chunks_exact(4))
                {
                    assert_eq!(original[3], muted[3]);
                    if mask == background {
                        assert_eq!(original, muted, "letters moved or changed color: {text}");
                    } else {
                        changed += usize::from(original != muted);
                        for channel in 0..3 {
                            let expected = super::lerp(
                                background[channel],
                                original[channel],
                                caret_color.alpha as f32 / 255.0,
                            );
                            assert!((muted[channel] as i16 - expected as i16).abs() <= 1);
                        }
                    }
                }
                assert!(changed > 0, "caret was not muted: {text}");
            }
        }
    }

    #[test]
    fn windows_system_fonts_cover_common_emoji_and_symbols() {
        let fonts = load_font(None).expect("load Windows candidate fonts");
        let renderer = PanelRenderer::new(fonts);

        for ch in ['🚫', '😀', '⚠', '♥'] {
            let (metrics, bitmap) = renderer
                .rasterize_char(ch, 24.0)
                .unwrap_or_else(|| panic!("missing visible glyph for {ch}"));
            assert!(metrics.width > 0 && metrics.height > 0);
            assert!(bitmap.iter().any(|alpha| *alpha != 0));
        }
    }

    #[test]
    fn theme_family_selects_its_collection_face_and_shares_default_fallbacks() {
        let defaults = load_font(None).expect("load Windows candidate fonts");
        let database = super::font_database();
        let mut checked = 0;
        for family in ["SimSun", "宋体", "NSimSun", "新宋体", "SimHei", "黑体"] {
            let Some(id) = database.query(&fontdb::Query {
                families: &[fontdb::Family::Name(family)],
                ..Default::default()
            }) else {
                continue;
            };
            let (source, index) = database.face_source(id).expect("selected face source");
            let fontdb::Source::File(path) = source else {
                panic!("system face without a file: {family}");
            };
            assert!(super::is_system_font(&path), "{}", path.display());
            let expected = super::read_font(&path)
                .and_then(|data| super::OutlineFont::new(data, index))
                .expect("load selected Windows face");
            assert!(super::has_visible_sample(&expected, &['中', '候']));
            let requested = format!("Missing KeyTao Font, {family}");
            let selected = load_font(Some(&requested)).expect("load theme font family");
            assert_eq!(selected.family, requested);
            assert_eq!(selected.fonts.len(), defaults.fonts.len() + 1);
            assert_eq!(
                selected.fonts[0].rasterize('中', 24.0),
                expected.rasterize('中', 24.0)
            );
            for (selected, default) in selected.fonts[1..].iter().zip(&defaults.fonts) {
                assert!(Arc::ptr_eq(selected, default));
            }
            checked += 1;
        }
        assert!(checked > 0, "no Windows CJK test family installed");
        let missing = load_font(Some("Missing KeyTao Font")).expect("fallback to default fonts");
        assert_eq!(missing.fonts.len(), defaults.fonts.len());
        for (missing, default) in missing.fonts.iter().zip(&defaults.fonts) {
            assert!(Arc::ptr_eq(missing, default));
        }
    }

    #[test]
    fn unshaped_emoji_components_do_not_consume_layout_width() {
        for ch in [
            '\u{fe0e}',
            '\u{fe0f}',
            '\u{200d}',
            '\u{1f3fb}',
            '\u{1f3fc}',
            '\u{1f3fd}',
            '\u{1f3fe}',
            '\u{1f3ff}',
        ] {
            assert!(is_zero_width_emoji_component(ch));
        }
        assert!(!is_zero_width_emoji_component('👍'));
    }
}
