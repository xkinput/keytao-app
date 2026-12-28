//! Candidate panel renderer.
//!
//! Renders the shared keytao-theme model to a raw BGRA pixel buffer suitable
//! for both X11 XCB image upload and Wayland wl_shm.

use std::{
    borrow::Cow,
    cell::{RefCell, RefMut},
    collections::{HashMap, HashSet},
    path::Path as StdPath,
    process::Command,
    sync::mpsc::Receiver,
    thread,
    time::{Duration, Instant},
};

use freetype::{bitmap::PixelMode, face::LoadFlag, ffi, Face, Library};
use keytao_core::ImeState;
use keytao_theme::{
    preedit_caret_color, resolved_panel_shadow, scaled_candidate_panel, CandidatePanelInput,
    CommentPosition, FontWeight, PanelOrientation, PanelShadow, RgbaColor, ThemeCandidate,
    ThemeResolver, UiCapabilities,
};
use tiny_skia::*;

#[path = "../../keytao-theme/src/ai_sparkle.rs"]
mod ai_sparkle;
#[path = "../../keytao-theme/src/panel_background.rs"]
mod panel_background;
use panel_background::{
    draw_finished_rect, draw_rounded_rect, shadow_backdrop, Finish, PanelBackground,
};

use crate::panel_hit::{
    fit_candidate_widths, layout, PanelClick, PanelGeometry, PanelHitAreas, PanelRect,
};
use x11rb::{
    connection::Connection as _,
    protocol::{
        randr::ConnectionExt as _,
        xproto::{
            ColormapAlloc, ConfigureWindowAux, ConnectionExt as _, CreateWindowAux, EventMask,
            ImageFormat, Screen, VisualClass, WindowClass,
        },
    },
    rust_connection::RustConnection,
};

const FONT_PROBE_SIZE: f32 = 22.0;
const COLOR_GLYPH_HEIGHT_FACTOR: f32 = 1.05;
const COLOR_GLYPH_WIDTH_FACTOR: f32 = 1.35;
const MAX_COLLECTION_FACES: isize = 32;
const MAX_CACHED_GLYPHS: usize = 512;
const MAX_GLYPH_EXTENT_FACTOR: f32 = 8.0;

fn imported_font_size_allowed(len: u64) -> bool {
    len > 0 && len <= keytao_theme::font_resolution::metadata::MAX_FONT_FILE_BYTES
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct FailedImportStamp {
    file: Option<(u64, Option<std::time::SystemTime>)>,
    dir: Option<std::time::SystemTime>,
}

fn imported_font_stamp(path: &str) -> FailedImportStamp {
    let path = StdPath::new(path);
    let file = std::fs::metadata(path)
        .ok()
        .map(|meta| (meta.len(), meta.modified().ok()));
    let dir = path
        .parent()
        .and_then(|parent| std::fs::metadata(parent).ok())
        .and_then(|meta| meta.modified().ok());
    FailedImportStamp { file, dir }
}
const MIN_GLYPH_EXTENT_PX: f32 = 64.0;
const MAX_COLOR_BITMAP_DIM: usize = 512;
const MAX_GLYPH_BITMAP_BYTES: usize = 4 * 1024 * 1024;
const MAX_PIXMAP_WIDTH: u32 = 4096;
const MAX_PIXMAP_HEIGHT: u32 = 2160;

fn clamp_pixmap_size(width: f32, height: f32, max_width: f32, max_height: f32) -> (u32, u32) {
    let max_w = if max_width.is_finite() && max_width >= 1.0 {
        (max_width.floor() as u32).clamp(1, MAX_PIXMAP_WIDTH)
    } else {
        MAX_PIXMAP_WIDTH
    };
    let max_h = if max_height.is_finite() && max_height >= 1.0 {
        (max_height.floor() as u32).clamp(1, MAX_PIXMAP_HEIGHT)
    } else {
        MAX_PIXMAP_HEIGHT
    };
    let w = if width.is_finite() && width > 0.0 {
        (width.ceil() as u32).clamp(1, max_w)
    } else {
        1
    };
    let h = if height.is_finite() && height > 0.0 {
        (height.ceil() as u32).clamp(1, max_h)
    } else {
        1
    };
    (w, h)
}

fn allocate_panel_pixmap(
    width: f32,
    height: f32,
    max_width: f32,
    max_height: f32,
) -> Option<Pixmap> {
    let (width, height) = clamp_pixmap_size(width, height, max_width, max_height);
    Pixmap::new(width, height)
}
const TEXT_FONT_ENV: &str = "KEYTAO_IME_FONT";
const SYMBOL_FONT_ENV: &str = "KEYTAO_IME_SYMBOL_FONT";
const TEXT_FALLBACK_PATTERNS: &[&str] = &[
    "sans-serif:lang=zh",
    "system-ui:lang=zh",
    "ui-sans-serif:lang=zh",
    "Sarasa Gothic SC:lang=zh",
    "Source Han Sans SC:lang=zh",
    "Noto Sans CJK SC:lang=zh",
    "LXGW WenKai:lang=zh",
];
const SYMBOL_FALLBACK_PATTERNS: &[&str] =
    &["Noto Color Emoji", "emoji", "Noto Sans Symbols 2", "symbol"];
const TAG_WGHT: u32 = 0x7767_6874; // 'wght'
const TAG_WDTH: u32 = 0x7764_7468; // 'wdth'
const FT_STYLE_FLAG_ITALIC: ffi::FT_Long = 1;
const FT_STYLE_FLAG_BOLD: ffi::FT_Long = 2;

#[derive(Clone, Debug)]
pub struct FontSource {
    path: String,
    index: isize,
    allow_weight_lookup: bool,
}

fn font_weight_css(weight: FontWeight) -> u16 {
    match weight {
        FontWeight::UltraLight => 100,
        FontWeight::Thin => 200,
        FontWeight::Light => 300,
        FontWeight::Regular => 400,
        FontWeight::Medium => 500,
        FontWeight::SemiBold => 600,
        FontWeight::Bold => 700,
        FontWeight::Heavy => 800,
        FontWeight::Black => 900,
    }
}

fn font_weight_fc_name(weight: FontWeight) -> &'static str {
    match weight {
        FontWeight::UltraLight => "thin",
        FontWeight::Thin => "extralight",
        FontWeight::Light => "light",
        FontWeight::Regular => "regular",
        FontWeight::Medium => "medium",
        FontWeight::SemiBold => "semibold",
        FontWeight::Bold => "bold",
        FontWeight::Heavy => "extrabold",
        FontWeight::Black => "black",
    }
}

fn fc_weight_to_css(fc: i32) -> u16 {
    const STOPS: &[(i32, i32)] = &[
        (0, 100),
        (40, 200),
        (50, 300),
        (55, 350),
        (75, 380),
        (80, 400),
        (100, 500),
        (180, 600),
        (200, 700),
        (205, 800),
        (210, 900),
        (215, 1000),
    ];
    if fc <= STOPS[0].0 {
        return STOPS[0].1 as u16;
    }
    for pair in STOPS.windows(2) {
        let (x0, y0) = pair[0];
        let (x1, y1) = pair[1];
        if fc <= x1 {
            let num = (fc - x0) * (y1 - y0);
            let den = x1 - x0;
            return (y0 + (num + den / 2) / den) as u16;
        }
    }
    1000
}

fn should_embolden(wanted: FontWeight, found_css_weight: u16) -> bool {
    let wanted_css = font_weight_css(wanted);
    wanted_css >= 600 && found_css_weight.saturating_add(150) <= wanted_css
}

fn face_os2_weight(face: &Face) -> Option<u16> {
    let raw = face.raw() as *const _ as ffi::FT_Face;
    let os2 = unsafe { ffi::FT_Get_Sfnt_Table(raw, ffi::FT_SFNT_OS2) as *const ffi::TT_OS2 };
    if os2.is_null() {
        return None;
    }
    let weight = unsafe { (*os2).usWeightClass };
    (1..=1000).contains(&weight).then_some(weight)
}

fn face_os2_width(face: &Face) -> u16 {
    let raw = face.raw() as *const _ as ffi::FT_Face;
    let os2 = unsafe { ffi::FT_Get_Sfnt_Table(raw, ffi::FT_SFNT_OS2) as *const ffi::TT_OS2 };
    if os2.is_null() {
        return 5;
    }
    let width = unsafe { (*os2).usWidthClass };
    if (1..=9).contains(&width) {
        width
    } else {
        5
    }
}

fn face_is_italic(face: &Face) -> bool {
    (face.raw().style_flags & FT_STYLE_FLAG_ITALIC) != 0
}

fn face_is_bold(face: &Face) -> bool {
    (face.raw().style_flags & FT_STYLE_FLAG_BOLD) != 0
}

fn apply_variable_weight(library: &Library, face: &Face, wanted: FontWeight) -> Option<u16> {
    let raw_face = face.raw() as *const _ as ffi::FT_Face;
    let mut mm_var: *mut ffi::FT_MM_Var = std::ptr::null_mut();
    let err = unsafe { ffi::FT_Get_MM_Var(raw_face, &mut mm_var) };
    if err != 0 || mm_var.is_null() {
        return None;
    }
    let result = unsafe {
        let num_axis = (*mm_var).num_axis as usize;
        let axes = std::slice::from_raw_parts((*mm_var).axis, num_axis);
        let mut coords: Vec<ffi::FT_Fixed> = axes.iter().map(|a| a.def).collect();
        let mut applied_weight = None;
        let target_fixed = (i64::from(font_weight_css(wanted)) << 16) as ffi::FT_Fixed;
        for (i, axis) in axes.iter().enumerate() {
            if axis.tag == TAG_WGHT as ffi::FT_ULong {
                let clamped = target_fixed.clamp(axis.minimum, axis.maximum);
                coords[i] = clamped;
                applied_weight =
                    Some(((clamped as i64 + (1 << 15)) >> 16).clamp(1, 1000) as u16);
            } else if axis.tag == TAG_WDTH as ffi::FT_ULong {
                coords[i] = axis.def;
            }
        }
        if applied_weight.is_some()
            && ffi::FT_Set_Var_Design_Coordinates(raw_face, num_axis as u32, coords.as_mut_ptr())
                != 0
        {
            applied_weight = None;
        }
        ffi::FT_Done_MM_Var(library.raw(), mm_var);
        applied_weight
    };
    result
}

fn load_face_for_weight(
    library: &Library,
    path: &str,
    index: isize,
    wanted: FontWeight,
    fc_weight: Option<i32>,
) -> Option<LoadedFace> {
    let face = library.new_face(path, index).ok()?;
    let var_weight = apply_variable_weight(library, &face, wanted);
    let found_weight = var_weight
        .or_else(|| face_os2_weight(&face))
        .or_else(|| fc_weight.map(fc_weight_to_css))
        .unwrap_or_else(|| if face_is_bold(&face) { 700 } else { 400 });
    Some(LoadedFace {
        face,
        embolden: should_embolden(wanted, found_weight),
    })
}

fn font_is_usable(face: &Face) -> bool {
    for sample in ['中', '候'] {
        if face.get_char_index(sample as usize).unwrap_or_default() == 0 {
            continue;
        }
        if face
            .set_pixel_sizes(0, FONT_PROBE_SIZE.ceil() as u32)
            .and_then(|_| {
                face.load_char(sample as usize, LoadFlag::RENDER | LoadFlag::TARGET_NORMAL)
            })
            .is_err()
        {
            continue;
        }

        let bitmap = face.glyph().bitmap();
        if bitmap.width() > 0 && bitmap.rows() > 0 && bitmap.buffer().iter().any(|px| *px != 0) {
            return true;
        }
    }
    false
}

fn font_has_any(face: &Face, samples: &[char]) -> bool {
    samples
        .iter()
        .any(|sample| face.get_char_index(*sample as usize).unwrap_or_default() != 0)
}

fn load_imported_face_for_weight(
    library: &Library,
    path: &str,
    preferred_family: Option<&str>,
    index: u32,
    wanted: FontWeight,
) -> Option<LoadedFace> {
    let face_index = isize::try_from(index).ok()?;
    let meta = std::fs::metadata(path).ok()?;
    if !meta.is_file() || !imported_font_size_allowed(meta.len()) {
        tracing::warn!("rejected imported font file: {path}");
        return None;
    }
    let primary = match library.new_face(path, face_index) {
        Ok(face) => face,
        Err(error) => {
            tracing::warn!("failed to load imported font {path} (index {index}): {error}");
            return None;
        }
    };

    let num_faces = isize::from(primary.num_faces()).clamp(1, MAX_COLLECTION_FACES);
    let chosen_index = if num_faces > 1 {
        let target_family = preferred_family
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .map(str::to_owned)
            .or_else(|| primary.family_name());
        let primary_family = primary.family_name();
        let wanted_css = font_weight_css(wanted);

        let mut candidates = Vec::new();
        for idx in 0..num_faces {
            let Ok(face) = library.new_face(path, idx) else {
                continue;
            };
            let matches_target = target_family.as_deref().is_some_and(|wanted_name| {
                face.family_name()
                    .as_deref()
                    .is_some_and(|name| name.eq_ignore_ascii_case(wanted_name))
            });
            let matches_primary = primary_family.as_deref().is_some_and(|primary_name| {
                face.family_name()
                    .as_deref()
                    .is_some_and(|name| name.eq_ignore_ascii_case(primary_name))
            });
            if matches_target || (target_family.is_none() && matches_primary) || idx == face_index {
                let weight = face_os2_weight(&face)
                    .unwrap_or_else(|| if face_is_bold(&face) { 700 } else { 400 });
                let width = face_os2_width(&face);
                candidates.push((idx, matches_target, face_is_italic(&face), width, weight));
            }
        }
        let has_target_match = candidates.iter().any(|c| c.1);
        if has_target_match {
            candidates.retain(|c| c.1);
        } else if let Some(primary_name) = primary_family.as_deref() {
            let same_primary: Vec<_> = candidates
                .iter()
                .copied()
                .filter(|&(idx, ..)| {
                    library
                        .new_face(path, idx)
                        .ok()
                        .and_then(|f| f.family_name())
                        .as_deref()
                        .is_some_and(|name| name.eq_ignore_ascii_case(primary_name))
                })
                .collect();
            if !same_primary.is_empty() {
                candidates = same_primary;
            }
        }
        let has_upright = candidates.iter().any(|c| !c.2);
        if has_upright {
            candidates.retain(|c| !c.2);
        }
        candidates
            .into_iter()
            .min_by_key(|&(idx, _, _, width, weight)| {
                (
                    width.abs_diff(5),
                    weight.abs_diff(wanted_css),
                    usize::from(idx != face_index),
                )
            })
            .map_or(face_index, |(idx, ..)| idx)
    } else {
        face_index
    };

    let face = if chosen_index == face_index {
        primary
    } else {
        library.new_face(path, chosen_index).ok().unwrap_or(primary)
    };
    let var_weight = apply_variable_weight(library, &face, wanted);
    let found_weight = var_weight
        .or_else(|| face_os2_weight(&face))
        .unwrap_or_else(|| if face_is_bold(&face) { 700 } else { 400 });
    Some(LoadedFace {
        face,
        embolden: should_embolden(wanted, found_weight),
    })
}

fn load_font_source_with_samples(
    path: &str,
    preferred_index: Option<isize>,
    samples: &[char],
) -> Option<FontSource> {
    let library = Library::init().ok()?;
    let mut indices = Vec::new();
    if let Some(index) = preferred_index {
        indices.push(index);
    }
    indices.extend(0..MAX_COLLECTION_FACES);
    indices.sort_unstable();
    indices.dedup();

    for index in indices {
        let Ok(face) = library.new_face(path, index) else {
            continue;
        };
        if font_has_any(&face, samples) {
            tracing::debug!("loaded font: {path} (collection index {index})");
            return Some(FontSource {
                path: path.to_string(),
                index,
                allow_weight_lookup: false,
            });
        }
    }

    tracing::debug!("rejected font without requested glyphs: {path}");
    None
}

fn load_font_source(path: &str, preferred_index: Option<isize>) -> Option<FontSource> {
    let source = load_font_source_with_samples(path, preferred_index, &['中', '候'])?;
    let library = Library::init().ok()?;
    let face = library.new_face(&source.path, source.index).ok()?;
    if font_is_usable(&face) {
        Some(source)
    } else {
        tracing::debug!("rejected font with empty glyph rasters: {path}");
        None
    }
}

fn fc_match(pattern: &str) -> Option<(String, Option<isize>, Option<i32>)> {
    let out = std::process::Command::new("fc-match")
        .args(["--format=%{file}\n%{index}\n%{weight}", pattern])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let output = String::from_utf8(out.stdout).ok()?;
    let mut lines = output.lines();
    let path = lines.next().unwrap_or_default().trim();
    if path.is_empty() {
        return None;
    }
    let index = lines
        .next()
        .and_then(|line| line.trim().parse::<isize>().ok());
    let weight = lines
        .next()
        .and_then(|line| line.trim().parse::<i32>().ok());
    Some((path.to_string(), index, weight))
}

fn fontconfig_pattern(value: &str, lang: Option<&str>, weight: Option<FontWeight>) -> String {
    let mut pattern = if value.contains(':') || lang.is_none() {
        value.to_string()
    } else {
        format!("{value}:lang={}", lang.unwrap())
    };
    if let Some(weight) = weight {
        if !pattern.contains(":weight=") && !pattern.contains("weight=") {
            pattern.push_str(":weight=");
            pattern.push_str(font_weight_fc_name(weight));
        }
    }
    pattern
}

fn load_text_font_from_value(
    value: &str,
    weight: Option<FontWeight>,
) -> Option<(FontSource, Option<i32>)> {
    let value = value.trim();
    if value.is_empty() {
        return None;
    }
    if StdPath::new(value).exists() {
        return load_font_source(value, None).map(|source| (source, None));
    }
    let pattern = fontconfig_pattern(value, Some("zh"), weight);
    let (path, index, fc_weight) = fc_match(&pattern)?;
    let mut source = load_font_source(&path, index)?;
    source.allow_weight_lookup = true;
    Some((source, fc_weight))
}

fn load_symbol_font_from_value(value: &str, samples: &[char]) -> Option<FontSource> {
    let value = value.trim();
    if value.is_empty() {
        return None;
    }
    if StdPath::new(value).exists() {
        return load_font_source_with_samples(value, None, samples);
    }
    let pattern = fontconfig_pattern(value, None, None);
    let (path, index, _) = fc_match(&pattern)?;
    load_font_source_with_samples(&path, index, samples)
}

fn font_values(value: &str) -> impl Iterator<Item = &str> {
    value
        .split([',', ';'])
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

// ── Font loader ───────────────────────────────────────────────────────────────

fn load_font_with_weight(weight: FontWeight) -> Option<(FontSource, Option<i32>)> {
    if let Ok(value) = std::env::var(TEXT_FONT_ENV) {
        for value in font_values(&value) {
            if let Some(font) = load_text_font_from_value(value, Some(weight)) {
                return Some(font);
            }
        }
        tracing::warn!("{TEXT_FONT_ENV} did not resolve to any usable CJK font");
    }

    for pattern in TEXT_FALLBACK_PATTERNS {
        let weighted = fontconfig_pattern(pattern, None, Some(weight));
        let Some((path, index, fc_weight)) = fc_match(&weighted) else {
            continue;
        };
        if let Some(mut font) = load_font_source(&path, index) {
            font.allow_weight_lookup = true;
            return Some((font, fc_weight));
        }
    }

    const PATHS: &[&str] = &[
        "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
        "/usr/share/fonts/noto/NotoSansCJK-Regular.ttc",
        "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
        "/usr/share/fonts/truetype/noto/NotoSansCJKsc-Regular.otf",
        "/usr/share/fonts/wqy-zenhei/wqy-zenhei.ttc",
        "/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc",
    ];
    for p in PATHS {
        if let Some(font) = load_font_source(p, None) {
            return Some((font, None));
        }
    }
    tracing::warn!("no CJK font found; candidate text may be incomplete");
    None
}

/// Load the first available CJK-capable font, trying common paths then fc-match.
pub fn load_font() -> Option<FontSource> {
    load_font_with_weight(FontWeight::Regular).map(|(source, _)| source)
}

fn load_symbol_fonts() -> Vec<FontSource> {
    let mut sources = Vec::new();
    let mut seen = HashSet::new();
    let samples = ['🚫', '⚠', '✓', '✕', '〔', '〕', '☯'];

    if let Ok(value) = std::env::var(SYMBOL_FONT_ENV) {
        for value in font_values(&value) {
            let Some(source) = load_symbol_font_from_value(value, &samples) else {
                continue;
            };
            if seen.insert((source.path.clone(), source.index)) {
                sources.push(source);
            }
        }
        if sources.is_empty() {
            tracing::warn!("{SYMBOL_FONT_ENV} did not resolve to any usable symbol font");
        }
    }

    const PATHS: &[&str] = &[
        "/usr/share/fonts/noto/NotoColorEmoji.ttf",
        "/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf",
        "/usr/share/fonts/google-noto-emoji/NotoColorEmoji.ttf",
        "/usr/share/fonts/noto-emoji/NotoColorEmoji.ttf",
        "/usr/share/fonts/noto/NotoSansSymbols2-Regular.otf",
        "/usr/share/fonts/truetype/noto/NotoSansSymbols2-Regular.otf",
        "/usr/share/fonts/noto/NotoSansSymbols2-Regular.ttf",
        "/usr/share/fonts/truetype/noto/NotoSansSymbols2-Regular.ttf",
        "/usr/share/fonts/noto/NotoEmoji-Regular.ttf",
        "/usr/share/fonts/truetype/noto/NotoEmoji-Regular.ttf",
    ];

    for path in PATHS {
        if let Some(source) = load_font_source_with_samples(path, None, &samples) {
            let key = (source.path.clone(), source.index);
            if seen.insert(key) {
                sources.push(source);
            }
        }
    }

    for pattern in SYMBOL_FALLBACK_PATTERNS {
        let Some((path, preferred_index, _)) = fc_match(pattern) else {
            continue;
        };
        if let Some(source) = load_font_source_with_samples(&path, preferred_index, &samples) {
            let key = (source.path.clone(), source.index);
            if seen.insert(key) {
                sources.push(source);
            }
        }
    }

    sources
}

fn clamp_panel_scale(scale: f32) -> f32 {
    if scale.is_finite() {
        scale.clamp(0.75, 4.0)
    } else {
        1.0
    }
}

fn parse_scale_value(value: &str) -> Option<f32> {
    let value = value.trim();
    if value.is_empty() {
        return None;
    }
    value.parse::<f32>().ok().map(clamp_panel_scale)
}

fn xft_dpi_scale() -> Option<f32> {
    let out = Command::new("xrdb").arg("-query").output().ok()?;
    if !out.status.success() {
        return None;
    }
    let stdout = String::from_utf8(out.stdout).ok()?;
    for line in stdout.lines() {
        let Some(value) = line.strip_prefix("Xft.dpi:") else {
            continue;
        };
        let dpi = value.trim().parse::<f32>().ok()?;
        if dpi > 0.0 {
            return Some(clamp_panel_scale(dpi / 96.0));
        }
    }
    None
}

fn detect_explicit_panel_scale() -> Option<f32> {
    for key in [
        "KEYTAO_IME_PANEL_SCALE",
        "GDK_SCALE",
        "QT_SCALE_FACTOR",
        "QT_SCREEN_SCALE_FACTORS",
    ] {
        if let Ok(value) = std::env::var(key) {
            let first = value.split([';', ':']).next().unwrap_or_default();
            let scale_text = first.rsplit('=').next().unwrap_or(first);
            if let Some(scale) = parse_scale_value(scale_text) {
                return Some(scale);
            }
        }
    }
    None
}

fn detect_x11_panel_scale() -> f32 {
    detect_explicit_panel_scale()
        .or_else(xft_dpi_scale)
        .unwrap_or(1.0)
}

// ── Renderer ──────────────────────────────────────────────────────────────────

struct LoadedFace {
    face: Face,
    embolden: bool,
}

struct WeightFaces {
    theme_face: Option<LoadedFace>,
    default_face: Option<LoadedFace>,
}

pub struct PanelRenderer {
    base_source: FontSource,
    symbol_faces: Vec<Face>,
    background: PanelBackground,
    weight_faces: RefCell<HashMap<u16, WeightFaces>>,
    glyph_cache: RefCell<HashMap<(char, u32, u16), Option<GlyphLayout>>>,
    font_family: String,
    font_file: Option<String>,
    font_index: u32,
    theme_weight: FontWeight,
    failed_import_stamp: Option<FailedImportStamp>,
    library: Library,
    scale: f32,
    theme_resolver: ThemeResolver,
    supports_alpha: bool,
}

pub struct WaylandPanel {
    pub pixels: Vec<u8>,
    pub raster_width: u32,
    pub width: u32,
    pub height: u32,
    pub logical_width: u32,
    pub logical_height: u32,
    pub hit_areas: PanelHitAreas,
}

struct GlyphLayout {
    bitmap: Vec<u8>,
    bitmap_width: usize,
    bitmap_rows: usize,
    pitch: i32,
    pixel_mode: Option<PixelMode>,
    left: f32,
    top: f32,
    scale: f32,
    width: usize,
    rows: usize,
    advance: f32,
}

#[derive(Clone, Copy)]
struct StackedCandidate {
    word_x: f32,
    word_baseline: f32,
    comment_baseline: f32,
    height: f32,
}

pub type OverlaySender = std::sync::Arc<std::sync::mpsc::Sender<OverlayPanelMessage>>;

/// Cursor rectangle anchor in X11 root coordinates.
///
/// `(x, y)` is the top-left of the caret and `height` is the caret/line height
/// in pixels (`0` when the client only supplies a single baseline point).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CursorAnchor {
    pub x: i32,
    pub y: i32,
    pub height: i32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct MonitorRect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PanelPointerState {
    pub hovered: Option<PanelClick>,
    pub pressed: Option<PanelClick>,
}

impl PanelPointerState {
    pub fn active_pressed(self) -> Option<PanelClick> {
        self.pressed.filter(|pressed| self.hovered == Some(*pressed))
    }

    pub fn visual_pair(self) -> (Option<PanelClick>, Option<PanelClick>) {
        (self.hovered, self.active_pressed())
    }

    pub fn set_hover(&mut self, next: Option<PanelClick>) -> bool {
        let before = self.visual_pair();
        self.hovered = next;
        self.visual_pair() != before
    }

    pub fn leave(&mut self) -> bool {
        let before = self.visual_pair();
        self.hovered = None;
        self.pressed = None;
        self.visual_pair() != before
    }

    pub fn press(&mut self, target: Option<PanelClick>) -> bool {
        let before = self.visual_pair();
        self.hovered = target;
        self.pressed = target;
        self.visual_pair() != before
    }

    pub fn release(&mut self, target: Option<PanelClick>) -> (Option<PanelClick>, bool) {
        let before = self.visual_pair();
        self.hovered = target;
        let confirmed = self
            .pressed
            .take()
            .filter(|pressed| target == Some(*pressed));
        let changed = self.visual_pair() != before;
        (confirmed, changed)
    }

    pub fn clear(&mut self) {
        self.hovered = None;
        self.pressed = None;
    }
}

pub enum OverlayPanelMessage {
    Show {
        state: ImeState,
        session: crate::engine::ImeSession,
        menu: crate::engine::WordMenuSlot,
        anchor: CursorAnchor,
    },
    Move {
        anchor: CursorAnchor,
    },
    PointerMotion {
        x: i16,
        y: i16,
    },
    PointerLeave,
    ButtonPress {
        button: u8,
        x: i16,
        y: i16,
    },
    Button {
        button: u8,
        x: i16,
        y: i16,
    },
    ModeHint {
        ascii_mode: bool,
        anchor: CursorAnchor,
    },
    SwitchHint {
        text: String,
        anchor: CursorAnchor,
    },
    DeploymentHint {
        text: &'static str,
        anchor: CursorAnchor,
    },
    Hide,
}

pub struct X11OverlayPanel {
    conn: std::sync::Arc<RustConnection>,
    root: u32,
    panel_win: u32,
    gc: u32,
    depth: u8,
    screen_width: i32,
    screen_height: i32,
    visible: bool,
    last_window_size: (u32, u32),
    last_inset: i32,
    last_centered: bool,
    renderer: PanelRenderer,
    hit_areas: PanelHitAreas,
    pointer: PanelPointerState,
}

pub(crate) fn x11_shadow_supported(depth: u8, compositor_owner: u32) -> bool {
    depth == 32 && compositor_owner != 0
}

pub(crate) fn effective_caret_height(reported_height: i32, scale: f32) -> i32 {
    if reported_height > 0 {
        reported_height
    } else {
        (20.0 * clamp_panel_scale(scale)).round().max(1.0) as i32
    }
}

pub(crate) fn select_monitor_rect(
    monitors: &[MonitorRect],
    point: (i32, i32),
    fallback: MonitorRect,
) -> MonitorRect {
    if let Some(monitor) = monitors.iter().copied().find(|m| {
        m.width > 0
            && m.height > 0
            && point.0 >= m.x
            && point.0 < m.x + m.width
            && point.1 >= m.y
            && point.1 < m.y + m.height
    }) {
        return monitor;
    }
    monitors
        .iter()
        .copied()
        .filter(|m| m.width > 0 && m.height > 0)
        .min_by_key(|m| {
            let cx = point.0.clamp(m.x, m.x + m.width - 1);
            let cy = point.1.clamp(m.y, m.y + m.height - 1);
            let dx = i64::from(point.0 - cx);
            let dy = i64::from(point.1 - cy);
            dx * dx + dy * dy
        })
        .unwrap_or(fallback)
}

pub(crate) fn x11_monitor_rect_for_point<C: x11rb::connection::Connection>(
    conn: &C,
    root: u32,
    point: (i32, i32),
    fallback_screen: (i32, i32),
) -> MonitorRect {
    let fallback = MonitorRect {
        x: 0,
        y: 0,
        width: fallback_screen.0,
        height: fallback_screen.1,
    };
    let Ok(cookie) = conn.randr_get_monitors(root, true) else {
        return fallback;
    };
    let Ok(reply) = cookie.reply() else {
        return fallback;
    };
    let monitors: Vec<MonitorRect> = reply
        .monitors
        .iter()
        .map(|m| MonitorRect {
            x: i32::from(m.x),
            y: i32::from(m.y),
            width: i32::from(m.width),
            height: i32::from(m.height),
        })
        .collect();
    select_monitor_rect(&monitors, point, fallback)
}

pub(crate) fn x11_panel_position_for_caret(
    caret_origin: (i32, i32),
    caret_height: i32,
    size: (u32, u32),
    inset: i32,
    monitor: MonitorRect,
    margin: i32,
    caret_gap: i32,
) -> (i32, i32) {
    let min_x = monitor.x + margin;
    let max_x = (monitor.x + monitor.width - size.0 as i32 - margin).max(min_x);
    let min_y = monitor.y;
    let mon_bottom = monitor.y + monitor.height;
    let max_y = (mon_bottom - size.1 as i32).max(min_y);
    let caret_top = caret_origin.1;
    let caret_bottom = caret_origin.1 + caret_height.max(0);
    let mut y = caret_bottom + caret_gap - inset;
    if y + size.1 as i32 > mon_bottom {
        y = caret_top - caret_gap - size.1 as i32 + inset;
    }
    (
        (caret_origin.0 - inset).clamp(min_x, max_x),
        y.clamp(min_y, max_y),
    )
}

#[cfg(test)]
pub(crate) fn x11_panel_position(
    anchor: (i32, i32),
    size: (u32, u32),
    inset: i32,
    screen: (i32, i32),
    margin: i32,
    caret_gap: i32,
) -> (i32, i32) {
    x11_panel_position_for_caret(
        anchor,
        0,
        size,
        inset,
        MonitorRect {
            x: 0,
            y: 0,
            width: screen.0,
            height: screen.1,
        },
        margin,
        caret_gap,
    )
}

pub(crate) fn x11_panel_visual<C: x11rb::connection::Connection>(
    conn: &C,
    screen: &Screen,
    screen_num: usize,
) -> (u8, u32, u32, bool) {
    let fallback = (
        screen.root_depth,
        screen.root_visual,
        screen.default_colormap,
        false,
    );
    let compositor_owner = conn
        .intern_atom(true, format!("_NET_WM_CM_S{screen_num}").as_bytes())
        .ok()
        .and_then(|cookie| cookie.reply().ok())
        .filter(|reply| reply.atom != 0)
        .and_then(|reply| conn.get_selection_owner(reply.atom).ok())
        .and_then(|cookie| cookie.reply().ok())
        .map_or(0, |reply| reply.owner);
    if !x11_shadow_supported(32, compositor_owner) {
        return fallback;
    }
    let Some(visual) = screen
        .allowed_depths
        .iter()
        .filter(|depth| depth.depth == 32)
        .flat_map(|depth| &depth.visuals)
        .find(|visual| {
            visual.class == VisualClass::TRUE_COLOR
                && visual.red_mask == 0x00FF0000
                && visual.green_mask == 0x0000FF00
                && visual.blue_mask == 0x000000FF
        })
    else {
        return fallback;
    };
    let Ok(colormap) = conn.generate_id() else {
        return fallback;
    };
    let Ok(cookie) =
        conn.create_colormap(ColormapAlloc::NONE, colormap, screen.root, visual.visual_id)
    else {
        return fallback;
    };
    if cookie.check().is_err() {
        return fallback;
    }
    (32, visual.visual_id, colormap, true)
}

impl X11OverlayPanel {
    pub fn new() -> Option<Self> {
        let (conn, screen_num) = RustConnection::connect(None).ok()?;
        let setup = conn.setup();
        let screen = setup.roots.get(screen_num)?;
        let root = screen.root;
        let (depth, visual, colormap, supports_alpha) = x11_panel_visual(&conn, screen, screen_num);
        let screen_width = screen.width_in_pixels as i32;
        let screen_height = screen.height_in_pixels as i32;

        let panel_win = conn.generate_id().ok()?;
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
                    EventMask::BUTTON_PRESS
                        | EventMask::BUTTON_RELEASE
                        | EventMask::POINTER_MOTION
                        | EventMask::LEAVE_WINDOW
                        | EventMask::STRUCTURE_NOTIFY,
                ),
        )
        .ok()?;

        let gc = conn.generate_id().ok()?;
        conn.create_gc(gc, panel_win, &Default::default()).ok()?;

        let renderer =
            load_font().and_then(|source| PanelRenderer::new_x11(source, supports_alpha))?;

        Some(Self {
            conn: std::sync::Arc::new(conn),
            root,
            panel_win,
            gc,
            depth,
            screen_width,
            screen_height,
            visible: false,
            last_window_size: (0, 0),
            last_inset: 0,
            last_centered: false,
            hit_areas: PanelHitAreas::default(),
            pointer: PanelPointerState::default(),
            renderer,
        })
    }

    fn caret_gap(&self) -> i32 {
        self.renderer.s(4.0).round().max(1.0) as i32
    }

    fn monitor_for_anchor(&self, anchor: CursorAnchor) -> MonitorRect {
        x11_monitor_rect_for_point(
            self.conn.as_ref(),
            self.root,
            (anchor.x, anchor.y),
            (self.screen_width, self.screen_height),
        )
    }

    fn window_origin(&self, anchor: CursorAnchor, size: (u32, u32), inset: i32, centered: bool) -> (i32, i32) {
        let monitor = self.monitor_for_anchor(anchor);
        let anchor_x = if centered {
            anchor.x - (size.0 as i32 - inset * 2) / 2
        } else {
            anchor.x
        };
        let caret_height = effective_caret_height(anchor.height, self.renderer.scale);
        x11_panel_position_for_caret(
            (anchor_x, anchor.y),
            caret_height,
            size,
            inset,
            monitor,
            self.renderer.screen_margin(),
            self.caret_gap(),
        )
    }

    pub fn show(&mut self, state: &ImeState, anchor: CursorAnchor) {
        let theme = self.renderer.theme_resolver.current();
        if !crate::engine::panel_has_composition(state, &theme.ui) {
            self.hide();
            return;
        }
        let monitor = self.monitor_for_anchor(anchor);
        let (pixels, w, h, hit_areas) = self.renderer.render_themed_with_pointer(
            state,
            monitor.width as f32,
            &theme,
            !theme.ui.effective_embedded_composition(),
            true,
            self.pointer,
        );
        self.hit_areas = hit_areas;
        let inset = self.renderer.candidate_shadow_inset();
        let (x, y) = self.window_origin(anchor, (w, h), inset, false);
        self.last_window_size = (w, h);
        self.last_inset = inset;
        self.last_centered = false;
        self.conn
            .configure_window(
                self.panel_win,
                &ConfigureWindowAux::new().x(x).y(y).width(w).height(h),
            )
            .ok();

        if !self.visible {
            self.conn.map_window(self.panel_win).ok();
            self.visible = true;
        }

        self.conn
            .put_image(
                ImageFormat::Z_PIXMAP,
                self.panel_win,
                self.gc,
                w as u16,
                h as u16,
                0,
                0,
                0,
                self.depth,
                &pixels,
            )
            .ok();
        self.conn.flush().ok();
    }

    pub fn show_mode_hint(&mut self, ascii_mode: bool, anchor: CursorAnchor) -> Option<Instant> {
        let (pixels, w, h) = self.renderer.render_mode_hint(ascii_mode);
        self.show_hint_pixels(&pixels, w, h, anchor);
        Some(Instant::now() + self.renderer.mode_hint_duration())
    }

    pub fn show_deployment_hint(&mut self, text: &str, anchor: CursorAnchor) {
        let (pixels, w, h) = self.renderer.render_text_hint(text);
        self.show_hint_pixels(&pixels, w, h, anchor);
    }

    pub fn reposition(&mut self, anchor: CursorAnchor) {
        if !self.visible || self.last_window_size.0 == 0 || self.last_window_size.1 == 0 {
            return;
        }
        let (x, y) = self.window_origin(
            anchor,
            self.last_window_size,
            self.last_inset,
            self.last_centered,
        );
        self.conn
            .configure_window(self.panel_win, &ConfigureWindowAux::new().x(x).y(y))
            .ok();
        self.conn.flush().ok();
    }

    fn show_hint_pixels(&mut self, pixels: &[u8], w: u32, h: u32, anchor: CursorAnchor) {
        self.hit_areas = PanelHitAreas::default();
        self.pointer.clear();
        let inset = self.renderer.hint_shadow_inset();
        let (x, y) = self.window_origin(anchor, (w, h), inset, true);
        self.last_window_size = (w, h);
        self.last_inset = inset;
        self.last_centered = true;
        self.conn
            .configure_window(
                self.panel_win,
                &ConfigureWindowAux::new().x(x).y(y).width(w).height(h),
            )
            .ok();

        if !self.visible {
            self.conn.map_window(self.panel_win).ok();
            self.visible = true;
        }

        self.conn
            .put_image(
                ImageFormat::Z_PIXMAP,
                self.panel_win,
                self.gc,
                w as u16,
                h as u16,
                0,
                0,
                0,
                self.depth,
                pixels,
            )
            .ok();
        self.conn.flush().ok();
    }

    pub fn hide(&mut self) {
        self.hit_areas = PanelHitAreas::default();
        self.pointer.clear();
        self.last_window_size = (0, 0);
        if self.visible {
            self.conn.unmap_window(self.panel_win).ok();
            self.conn.flush().ok();
            self.visible = false;
        }
    }
}

impl Drop for X11OverlayPanel {
    fn drop(&mut self) {
        self.conn.destroy_window(self.panel_win).ok();
        self.conn.free_gc(self.gc).ok();
        self.conn.flush().ok();
    }
}

pub fn spawn_x11_overlay_panel(rx: Receiver<OverlayPanelMessage>, tx: &OverlaySender) -> bool {
    let tx = std::sync::Arc::downgrade(tx);
    let (ready_tx, ready_rx) = std::sync::mpsc::sync_channel(1);
    thread::spawn(move || {
        let mut panel = X11OverlayPanel::new();
        let _ = ready_tx.send(panel.is_some());
        if panel.is_none() {
            tracing::warn!("X11 overlay panel unavailable; falling back to system lookup UI");
        }
        if let Some(panel) = panel.as_ref() {
            let conn = panel.conn.clone();
            thread::spawn(move || {
                while let Ok(event) = conn.wait_for_event() {
                    match event {
                        x11rb::protocol::Event::DestroyNotify(_) => break,
                        x11rb::protocol::Event::MotionNotify(event) => {
                            let Some(tx) = tx.upgrade() else { break };
                            let _ = tx.send(OverlayPanelMessage::PointerMotion {
                                x: event.event_x,
                                y: event.event_y,
                            });
                        }
                        x11rb::protocol::Event::LeaveNotify(_) => {
                            let Some(tx) = tx.upgrade() else { break };
                            let _ = tx.send(OverlayPanelMessage::PointerLeave);
                        }
                        x11rb::protocol::Event::ButtonPress(event) => {
                            let Some(tx) = tx.upgrade() else { break };
                            let _ = tx.send(OverlayPanelMessage::ButtonPress {
                                button: event.detail,
                                x: event.event_x,
                                y: event.event_y,
                            });
                        }
                        x11rb::protocol::Event::ButtonRelease(event) => {
                            let Some(tx) = tx.upgrade() else { break };
                            let _ = tx.send(OverlayPanelMessage::Button {
                                button: event.detail,
                                x: event.event_x,
                                y: event.event_y,
                            });
                        }
                        _ => {}
                    }
                }
            });
        }
        let mut mode_hint_until: Option<Instant> = None;
        let mut composition: Option<(
            ImeState,
            crate::engine::ImeSession,
            crate::engine::WordMenuSlot,
            CursorAnchor,
        )> = None;
        loop {
            let msg = match mode_hint_until {
                Some(deadline) => {
                    let now = Instant::now();
                    if now >= deadline {
                        if let Some(panel) = panel.as_mut() {
                            if let Some((state, _, _, anchor)) = composition.as_ref() {
                                panel.show(state, *anchor);
                            } else {
                                panel.hide();
                            }
                        }
                        mode_hint_until = None;
                        continue;
                    }
                    rx.recv_timeout(deadline.saturating_duration_since(now))
                        .ok()
                }
                None => rx.recv().ok(),
            };
            let Some(msg) = msg else {
                if mode_hint_until.is_some() {
                    continue;
                }
                break;
            };
            if let Some(panel) = panel.as_mut() {
                if !matches!(
                    msg,
                    OverlayPanelMessage::Button { .. }
                        | OverlayPanelMessage::ButtonPress { .. }
                        | OverlayPanelMessage::PointerMotion { .. }
                        | OverlayPanelMessage::PointerLeave
                        | OverlayPanelMessage::Move { .. }
                ) {
                    if let Some((_, _, slot, _)) = composition.as_ref() {
                        slot.lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .take();
                    }
                }
                match msg {
                    OverlayPanelMessage::PointerMotion { x, y } => {
                        let Some((state, _, slot, anchor)) = composition.as_ref() else {
                            continue;
                        };
                        let hit = panel.hit_areas.click_at(x.into(), y.into());
                        if panel.pointer.set_hover(hit) {
                            let menu_display = slot
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner)
                                .as_ref()
                                .map(|active| active.display());
                            panel.show(menu_display.as_ref().unwrap_or(state), *anchor);
                        }
                    }
                    OverlayPanelMessage::PointerLeave => {
                        let Some((state, _, slot, anchor)) = composition.as_ref() else {
                            continue;
                        };
                        if panel.pointer.leave() {
                            let menu_display = slot
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner)
                                .as_ref()
                                .map(|active| active.display());
                            panel.show(menu_display.as_ref().unwrap_or(state), *anchor);
                        }
                    }
                    OverlayPanelMessage::ButtonPress { button, x, y } => {
                        if button != 1 {
                            continue;
                        }
                        let Some((state, _, slot, anchor)) = composition.as_ref() else {
                            continue;
                        };
                        let hit = panel.hit_areas.click_at(x.into(), y.into());
                        if panel.pointer.press(hit) {
                            let menu_display = slot
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner)
                                .as_ref()
                                .map(|active| active.display());
                            panel.show(menu_display.as_ref().unwrap_or(state), *anchor);
                        }
                    }
                    OverlayPanelMessage::Button { button, x, y } => {
                        let Some((state, session, slot, anchor)) = composition.as_ref() else {
                            continue;
                        };
                        let mut menu = slot
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        let hit = panel.hit_areas.click_at(x.into(), y.into());
                        if let Some(active) = menu.take() {
                            panel.pointer.clear();
                            if let (1, Some(crate::panel_hit::PanelClick::Candidate(index))) =
                                (button, hit)
                            {
                                active.choose(index);
                            }
                            panel.show(state, *anchor);
                        } else if let (3, Some(crate::panel_hit::PanelClick::Candidate(index))) =
                            (button, hit)
                        {
                            panel.pointer.clear();
                            if let Some(active) = state.candidates.get(index).and_then(|word| {
                                crate::engine::WordMenu::capture(session, index, &word.text)
                            }) {
                                panel.show(&active.display(), *anchor);
                                *menu = Some(active);
                            }
                        } else if button == 1 {
                            let (_, changed) = panel.pointer.release(hit);
                            if changed {
                                panel.show(state, *anchor);
                            }
                        }
                    }
                    OverlayPanelMessage::Show {
                        state,
                        session,
                        menu,
                        anchor,
                    } => {
                        mode_hint_until = None;
                        panel.pointer.clear();
                        panel.show(&state, anchor);
                        composition = Some((state, session, menu, anchor));
                    }
                    OverlayPanelMessage::Move { anchor } => {
                        if let Some((_, _, _, stored_anchor)) = composition.as_mut() {
                            *stored_anchor = anchor;
                        }
                        panel.reposition(anchor);
                    }
                    OverlayPanelMessage::ModeHint { ascii_mode, anchor } => {
                        composition = None;
                        mode_hint_until = panel.show_mode_hint(ascii_mode, anchor);
                    }
                    OverlayPanelMessage::SwitchHint { text, anchor } => {
                        panel.show_deployment_hint(&text, anchor);
                        mode_hint_until = Some(Instant::now() + panel.renderer.mode_hint_duration());
                    }
                    OverlayPanelMessage::DeploymentHint { text, anchor } => {
                        mode_hint_until = None;
                        composition = None;
                        panel.show_deployment_hint(text, anchor);
                    }
                    OverlayPanelMessage::Hide => {
                        mode_hint_until = None;
                        composition = None;
                        panel.hide();
                    }
                }
            }
        }
    });
    ready_rx.recv().unwrap_or(false)
}

impl PanelRenderer {
    pub fn new(source: FontSource) -> Option<Self> {
        Self::with_scale(source, 1.0)
    }

    pub fn new_x11(source: FontSource, supports_alpha: bool) -> Option<Self> {
        let mut renderer = Self::with_scale(source, detect_x11_panel_scale())?;
        renderer.supports_alpha = supports_alpha;
        Some(renderer)
    }

    fn with_scale(source: FontSource, scale: f32) -> Option<Self> {
        let library = Library::init().ok()?;
        // Verify the base font source can be opened before accepting it.
        library.new_face(&source.path, source.index).ok()?;
        let mut symbol_faces = Vec::new();
        for fallback in load_symbol_fonts() {
            if let Ok(face) = library.new_face(&fallback.path, fallback.index) {
                symbol_faces.push(face);
            }
        }
        Some(Self {
            base_source: source,
            symbol_faces,
            background: PanelBackground::default(),
            weight_faces: RefCell::default(),
            glyph_cache: RefCell::default(),
            font_family: String::new(),
            font_file: None,
            font_index: 0,
            theme_weight: FontWeight::Regular,
            failed_import_stamp: None,
            library,
            scale: clamp_panel_scale(scale),
            theme_resolver: ThemeResolver::from_default_locations(),
            supports_alpha: true,
        })
    }

    pub fn hide_candidate_panel(&self) -> bool {
        self.theme_resolver.current().ui.hide_candidate_panel
    }

    pub fn candidate_panel_layout(&self) -> keytao_core::key_policy::CandidatePanelLayout {
        crate::engine::candidate_panel_layout(&self.theme_resolver.current())
    }

    pub fn screen_margin(&self) -> i32 {
        self.s(self.theme_resolver.current().panel.screen_margin)
            .ceil() as i32
    }

    pub fn candidate_shadow_inset(&self) -> i32 {
        let theme = self.theme_resolver.current();
        self.shadow_inset(&theme, theme.panel.shadow)
    }

    pub fn hint_shadow_inset(&self) -> i32 {
        let theme = self.theme_resolver.current();
        self.shadow_inset(&theme, theme.mode_hint.shadow)
    }

    fn shadow_inset(&self, theme: &keytao_theme::ResolvedImeTheme, enabled: bool) -> i32 {
        self.shadow(theme, enabled)
            .map_or(0, |shadow| self.s(shadow.margin).ceil() as i32)
    }

    fn shadow(&self, theme: &keytao_theme::ResolvedImeTheme, enabled: bool) -> Option<PanelShadow> {
        resolved_panel_shadow(enabled && self.supports_alpha, &theme.panel.shadow_layers)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn render_wayland(
        &mut self,
        state: Option<&ImeState>,
        ascii_mode: bool,
        scale: f32,
        screen_width: f32,
        text_hint: Option<&str>,
        theme: &keytao_theme::ResolvedImeTheme,
        pointer: PanelPointerState,
    ) -> WaylandPanel {
        if self.scale != scale {
            self.scale = scale;
            self.glyph_cache.get_mut().clear();
        }
        // Wayland input-panel / input-popup surfaces have no window-geometry
        // offset protocol: compositors anchor surface (0, 0) directly to the
        // text-input cursor rectangle. Exterior shadow padding would shift the
        // visible panel 24 logical px away from the caret on every side.
        let (pixels, width, height, mut hit_areas) = if let Some(text) = text_hint {
            let (pixels, width, height) = self.render_text_hint_with_shadow(text, theme, false);
            (pixels, width, height, PanelHitAreas::default())
        } else if let Some(state) = state {
            self.render_themed_with_pointer(
                state,
                screen_width * scale,
                theme,
                !theme.ui.effective_embedded_composition(),
                false,
                pointer,
            )
        } else {
            let model = theme.mode_hint_model(ascii_mode);
            let (pixels, width, height) =
                self.render_text_hint_with_shadow(&model.text, theme, false);
            (pixels, width, height, PanelHitAreas::default())
        };
        let logical_width = (width as f64 / scale as f64).ceil().max(1.0) as u32;
        let logical_height = (height as f64 / scale as f64).ceil().max(1.0) as u32;
        let buffer_width = crate::panel_scale::logical_to_physical(logical_width, scale);
        let buffer_height = crate::panel_scale::logical_to_physical(logical_height, scale);
        let x_scale = logical_width as f32 / buffer_width as f32;
        let y_scale = logical_height as f32 / buffer_height as f32;
        for rect in hit_areas
            .candidates
            .iter_mut()
            .chain(hit_areas.previous_page.iter_mut())
            .chain(hit_areas.next_page.iter_mut())
        {
            rect.x *= x_scale;
            rect.y *= y_scale;
            rect.width *= x_scale;
            rect.height *= y_scale;
        }
        WaylandPanel {
            pixels,
            raster_width: width,
            width: buffer_width,
            height: buffer_height,
            logical_width,
            logical_height,
            hit_areas,
        }
    }

    /// Render panel to a BGRA byte buffer.  Returns (bytes, width, height).
    #[cfg(test)]
    pub fn render(&mut self, state: &ImeState, screen_width: f32) -> (Vec<u8>, u32, u32) {
        let (pixels, width, height, _) = self.render_with_hit_areas(state, screen_width);
        (pixels, width, height)
    }

    /// Like `render`, plus where each candidate and paging button was drawn.
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn render_with_hit_areas(
        &mut self,
        state: &ImeState,
        screen_width: f32,
    ) -> (Vec<u8>, u32, u32, PanelHitAreas) {
        self.render_with_pointer(state, screen_width, PanelPointerState::default())
    }

    /// Like `render_with_hit_areas`, drawing hover and pressed feedback.
    pub fn render_with_pointer(
        &mut self,
        state: &ImeState,
        screen_width: f32,
        pointer: PanelPointerState,
    ) -> (Vec<u8>, u32, u32, PanelHitAreas) {
        self.render_themed_with_pointer(
            state,
            screen_width,
            &self.theme_resolver.current(),
            true,
            true,
            pointer,
        )
    }

    #[cfg(test)]
    fn render_themed(
        &mut self,
        state: &ImeState,
        screen_width: f32,
        theme: &keytao_theme::ResolvedImeTheme,
        include_preedit: bool,
    ) -> (Vec<u8>, u32, u32, PanelHitAreas) {
        self.render_themed_with_shadow(state, screen_width, theme, include_preedit, true)
    }

    #[cfg(test)]
    fn render_themed_with_shadow(
        &mut self,
        state: &ImeState,
        screen_width: f32,
        theme: &keytao_theme::ResolvedImeTheme,
        include_preedit: bool,
        allow_shadow: bool,
    ) -> (Vec<u8>, u32, u32, PanelHitAreas) {
        self.render_themed_with_pointer(
            state,
            screen_width,
            theme,
            include_preedit,
            allow_shadow,
            PanelPointerState::default(),
        )
    }

    fn render_themed_with_pointer(
        &mut self,
        state: &ImeState,
        screen_width: f32,
        theme: &keytao_theme::ResolvedImeTheme,
        include_preedit: bool,
        allow_shadow: bool,
        pointer: PanelPointerState,
    ) -> (Vec<u8>, u32, u32, PanelHitAreas) {
        let theme = scaled_candidate_panel(theme);
        self.update_theme_font_with_weight(
            theme.font.effective_family.as_deref(),
            theme.font.effective_file.as_deref(),
            theme.font.effective_index,
            theme.font.weight,
        );
        let mut input = state_to_panel_input(state);
        let preedit_caret = if !include_preedit || input.preedit.is_empty() {
            input.preedit.clear();
            None
        } else if theme.ui.hide_candidate_panel {
            None
        } else {
            let (with_caret, caret_index) = preedit_with_caret(state);
            input.preedit = with_caret;
            Some(caret_index)
        };
        let model = theme.candidate_panel_model(input, &UiCapabilities::full_custom());
        let (hovered, pressed) = pointer.visual_pair();
        let font_size = self.s(theme.font.size);
        let label_size = self.s(theme.font.label_size);
        let comment_size = self.s(theme.font.comment_size);
        let preedit_size = self.s(theme.font.preedit_size);
        let panel_pad_left = self.s(theme.panel.padding_left);
        let panel_pad_right = self.s(theme.panel.padding_right);
        let panel_pad_top = self.s(theme.panel.padding_top);
        let panel_pad_bottom = self.s(theme.panel.padding_bottom);
        let panel_gap = self.s(theme.panel.gap);
        let option_pad_x = self.s(theme.candidate.padding_x);
        let option_pad_y = self.s(theme.candidate.padding_y);
        let inline_gap = self.s(theme.candidate.inline_gap);
        let below = theme.candidate.comment_position == CommentPosition::Below;
        let align_stacked_row = below
            && model.orientation == PanelOrientation::Horizontal
            && model
                .candidates
                .iter()
                .any(|candidate| candidate.comment.is_some());
        let min_option_height = self.s(theme.candidate.min_height);
        let single_line_height = font_size.max(label_size);
        let single_line_height = if below {
            single_line_height
        } else {
            single_line_height.max(comment_size)
        };
        let single_option_height = min_option_height.max(single_line_height + option_pad_y * 2.0);
        let ai_loading = state.prediction_loading;
        let has_ai_results = (state.prediction && !state.candidates.is_empty())
            || state
                .cloud_start
                .is_some_and(|start| start < state.candidates.len());
        let show_ai_badge = ai_loading || has_ai_results;
        let show_ai_tab_requested = !ai_loading && has_ai_results && !model.candidates.is_empty();
        let ai_phase = ai_loading.then(ai_sparkle::ai_sparkle_phase);
        let ai_color = ai_sparkle::ai_accent_color(&theme);
        if ai_loading && model.candidates.is_empty() && model.preedit.is_none() {
            let pill_h_f = single_option_height + panel_pad_top + panel_pad_bottom;
            let pill_w_f = pill_h_f.ceil().max(1.0) + self.s(8.0);
            let Some(mut pm) = allocate_panel_pixmap(
                pill_w_f,
                pill_h_f,
                screen_width,
                MAX_PIXMAP_HEIGHT as f32,
            ) else {
                tracing::warn!("loading pill: failed to allocate pixmap {pill_w_f}x{pill_h_f}");
                return (Vec::new(), 0, 0, PanelHitAreas::default());
            };
            let (pill_w, pill_h) = (pm.width(), pm.height());
            if !self.supports_alpha {
                let color = theme.panel.background;
                pm.fill(Color::from_rgba8(color.red, color.green, color.blue, 255));
            }
            self.background.draw(
                &mut pm,
                theme.panel.background_image.as_deref(),
                pill_h as f32 * 0.5,
                theme.panel.background,
                theme.panel.border_color,
                self.s(theme.panel.border_width),
                None,
                theme.panel.material,
                Finish::panel(&theme, self.s(1.0)),
            );
            let icon_size = self.s(18.0).min(single_option_height * 0.72);
            ai_sparkle::draw_ai_sparkle(
                &mut pm,
                pill_w as f32 * 0.5,
                pill_h as f32 * 0.5,
                icon_size,
                ai_color,
                ai_phase,
            );
            let (pm, _) = with_panel_shadow(
                pm,
                pill_h as f32 * 0.5,
                self.shadow(&theme, allow_shadow && theme.panel.shadow),
                self.scale,
            );
            let (buffer_width, buffer_height) = (pm.width(), pm.height());
            let mut out = pm.take();
            for px in out.chunks_exact_mut(4) {
                px.swap(0, 2);
            }
            return (out, buffer_width, buffer_height, PanelHitAreas::default());
        }
        let ai_divider_w = self.scale.max(1.0);
        let ai_divider_gap = panel_gap.max(self.s(4.0));
        let ai_divider_slot = if show_ai_badge && !model.candidates.is_empty() {
            ai_divider_gap + ai_divider_w + ai_divider_gap
        } else {
            0.0
        };
        let ai_leading = show_ai_badge
            && state.prediction
            && model.orientation == PanelOrientation::Horizontal;
        let nav_font_size = font_size * 1.3;
        let nav_count = usize::from(model.navigation.can_go_previous)
            + usize::from(model.navigation.can_go_next);
        let nav_button = if nav_count > 0 {
            let (_, nav_top, _, nav_bottom) =
                self.text_bounds_weighted("‹", nav_font_size, FontWeight::Regular);
            let arrow_height = (nav_bottom - nav_top).max(nav_font_size).ceil();
            self.s(theme.navigation.button_size).max(arrow_height)
        } else {
            self.s(theme.navigation.button_size)
        };
        let has_preedit = model.preedit.is_some();
        let vertical_ai_header =
            show_ai_badge && model.orientation == PanelOrientation::Vertical && !has_preedit;
        let nav_in_header =
            model.orientation == PanelOrientation::Vertical && has_preedit && nav_count > 0;
        let preedit_padding = self.s(theme.panel.preedit_padding_x.unwrap_or(0.0));
        let (natural_widths, mut stacked): (Vec<_>, Vec<_>) = model
            .candidates
            .iter()
            .map(|candidate| {
                let wrong_width = candidate
                    .replace
                    .as_deref()
                    .filter(|text| !text.is_empty())
                    .map_or(0.0, |wrong| {
                        self.text_width(wrong, font_size) + inline_gap * 0.6
                    });
                let comment = candidate.comment.as_deref().filter(|_| below);
                if comment.is_some() || align_stacked_row {
                    let (_, label_top, label_right, label_bottom) =
                        self.text_bounds(&candidate.label, label_size);
                    let (word_left, word_top, word_right, word_bottom) =
                        self.text_bounds(&candidate.text, font_size);
                    let (comment_left, comment_top, comment_right, comment_bottom) = comment
                        .map(|text| self.text_bounds(text, comment_size))
                        .unwrap_or_default();
                    let word_x = label_right + inline_gap - word_left.min(comment_left);
                    let word_baseline = -label_top.min(word_top);
                    let word_bottom = word_baseline + label_bottom.max(word_bottom);
                    let comment_baseline = word_bottom + inline_gap * 0.5 - comment_top;
                    let height = if comment.is_some() {
                        comment_baseline + comment_bottom
                    } else {
                        word_bottom
                    };
                    let width = word_x
                        + (wrong_width + word_right).max(comment_right)
                        + option_pad_x * 2.0;
                    return (
                        width,
                        Some(StackedCandidate {
                            word_x,
                            word_baseline,
                            comment_baseline,
                            height,
                        }),
                    );
                }
                let width = option_pad_x * 2.0
                    + self.text_width(&candidate.label, label_size)
                    + inline_gap
                    + wrong_width
                    + self.text_width(&candidate.text, font_size)
                    + candidate.comment.as_ref().map_or(0.0, |comment| {
                        inline_gap + self.text_width(comment, comment_size)
                    });
                (width, None)
            })
            .unzip();
        if align_stacked_row {
            let row_baseline = stacked
                .iter()
                .flatten()
                .map(|option| option.word_baseline)
                .fold(0.0, f32::max);
            for option in stacked.iter_mut().flatten() {
                let offset = row_baseline - option.word_baseline;
                option.word_baseline = row_baseline;
                option.comment_baseline += offset;
                option.height += offset;
            }
        }
        let option_heights = below.then(|| {
            stacked
                .iter()
                .map(|option| {
                    option.map_or(single_option_height, |option| {
                        min_option_height.max(option.height + option_pad_y * 2.0)
                    })
                })
                .collect::<Vec<_>>()
        });
        let option_height = option_heights
            .as_deref()
            .unwrap_or_default()
            .iter()
            .copied()
            .fold(single_option_height, f32::max);
        let nav_width = if nav_count == 0 {
            0.0
        } else {
            nav_count as f32 * nav_button + nav_count.saturating_sub(1) as f32 * panel_gap
        };
        let shadow_inset = if allow_shadow {
            self.shadow_inset(&theme, theme.panel.shadow) as f32
        } else {
            0.0
        };
        let screen_max_width = (screen_width
            - self.s(theme.panel.screen_margin).ceil() * 2.0
            - shadow_inset * 2.0)
            .floor()
            .max(1.0);
        let width_limit = theme
            .ui
            .candidate_panel_max_width
            .unwrap_or(keytao_theme::DEFAULT_CANDIDATE_PANEL_MAX_WIDTH);
        let max_width = screen_max_width.min(self.s(width_limit).floor().max(1.0));
        let row_width = (max_width - panel_pad_left - panel_pad_right).max(0.0);
        let preedit_width = model
            .preedit
            .as_ref()
            .map(|preedit| self.text_width(preedit, preedit_size) + 2.0 * preedit_padding)
            .unwrap_or(0.0);
        let candidate_count = model.candidates.len();
        let selected = state
            .highlighted_candidate_index
            .min(candidate_count.saturating_sub(1));
        let ai_icon_size = self.s(18.0).min(option_height * 0.72);
        let ai_sparkle_only_slot = self.s(24.0);
        let ai_tab_font_size = label_size.max(self.s(9.0));
        let (tab_left, tab_top, tab_right, tab_bottom) = self.text_bounds("Tab", ai_tab_font_size);
        let tab_ink_w = (tab_right - tab_left).max(self.text_width("Tab", ai_tab_font_size));
        let tab_ink_h = (tab_bottom - tab_top).max(ai_tab_font_size * 0.72);
        let ai_tab_w = (tab_ink_w + self.s(10.0)).ceil();
        let ai_tab_h = ((tab_ink_h + self.s(6.0)).max(ai_tab_font_size * 1.2 + self.s(4.0)))
            .ceil()
            .min(option_height);
        let ai_tab_gap = self.s(6.0);
        let ai_slot_inset = self.s(3.0);
        let ai_slot_with_tab = ai_slot_inset + ai_icon_size + ai_tab_gap + ai_tab_w + ai_slot_inset;
        let compute_minimum_widths = || {
            let ellipsis_width = self.text_bounds(self.ellipsis(), font_size).2;
            model
                .candidates
                .iter()
                .enumerate()
                .map(|(index, candidate)| {
                    let word_x = stacked[index].map_or_else(
                        || self.text_width(&candidate.label, label_size) + inline_gap,
                        |option| option.word_x,
                    );
                    let leading_width = if index.abs_diff(selected) <= 1 {
                        candidate.text.chars().next().map_or(0.0, |ch| {
                            self.layout_glyph(ch, font_size, self.theme_weight)
                                .map_or(font_size * 0.5, |glyph| glyph.advance)
                        })
                    } else {
                        0.0
                    };
                    option_pad_x * 2.0 + word_x + leading_width + ellipsis_width
                })
                .collect::<Vec<_>>()
        };
        let mut minimum_widths_cache: Option<Vec<f32>> = None;
        let show_ai_tab = if show_ai_tab_requested {
            if model.orientation == PanelOrientation::Horizontal {
                let gaps = candidate_count.saturating_sub(1) + if nav_count > 0 { 2 } else { 0 };
                let available_with_tab = row_width
                    - nav_width
                    - (ai_slot_with_tab + ai_divider_slot)
                    - gaps as f32 * panel_gap;
                if natural_widths.iter().sum::<f32>() <= available_with_tab {
                    true
                } else {
                    let mins = minimum_widths_cache.get_or_insert_with(compute_minimum_widths);
                    let min_keep = mins[selected].min(natural_widths[selected]);
                    available_with_tab >= min_keep
                }
            } else {
                let reserved = if has_preedit {
                    preedit_width
                        + panel_gap
                        + if nav_in_header {
                            panel_gap + nav_width
                        } else {
                            0.0
                        }
                } else {
                    0.0
                };
                reserved + ai_slot_with_tab <= row_width
            }
        } else {
            false
        };
        let ai_badge_slot = if !show_ai_badge {
            0.0
        } else if show_ai_tab {
            ai_slot_with_tab
        } else {
            ai_sparkle_only_slot
        };
        let ai_badge_height = if !show_ai_badge {
            0.0
        } else if show_ai_tab {
            ai_sparkle_only_slot.max(ai_tab_h)
        } else {
            ai_sparkle_only_slot
        };
        let ai_horizontal_extra =
            if show_ai_badge && model.orientation == PanelOrientation::Horizontal {
                ai_badge_slot + ai_divider_slot
            } else {
                0.0
            };
        let header_row_height = if has_preedit {
            let line = preedit_size.max(self.s(theme.panel.preedit_min_height.unwrap_or(0.0)));
            let base = if nav_in_header {
                line.max(nav_button)
            } else {
                line
            };
            if show_ai_badge && model.orientation == PanelOrientation::Vertical {
                base.max(ai_badge_height)
            } else {
                base
            }
        } else if vertical_ai_header {
            ai_badge_height
        } else {
            0.0
        };
        let has_body = !model.candidates.is_empty() || (!nav_in_header && nav_count > 0);
        let preedit_height = if has_preedit || vertical_ai_header {
            header_row_height
                + if has_body {
                    self.s(theme.panel.preedit_gap)
                } else {
                    0.0
                }
        } else {
            0.0
        };
        let option_widths = if model.orientation == PanelOrientation::Horizontal {
            let gaps = candidate_count.saturating_sub(1) + if nav_count > 0 { 2 } else { 0 };
            let available =
                (row_width - nav_width - ai_horizontal_extra - gaps as f32 * panel_gap).max(0.0);
            if natural_widths.iter().sum::<f32>() <= available {
                natural_widths.clone()
            } else {
                let minimum_widths =
                    minimum_widths_cache.unwrap_or_else(compute_minimum_widths);
                fit_candidate_widths(&natural_widths, &minimum_widths, selected, available)
            }
        } else {
            let mut widths: Vec<_> = natural_widths
                .iter()
                .map(|width| width.min(row_width))
                .collect();
            if theme.candidate.vertical_full_width {
                let max_option_width = widths.iter().copied().fold(0.0, f32::max);
                widths.fill(max_option_width);
            }
            widths
        };
        let visible_count = option_widths.iter().filter(|&&width| width > 0.0).count();
        let last_visible = option_widths.iter().rposition(|&width| width > 0.0);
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
            let candidate_height = option_heights.as_deref().map_or_else(
                || model.candidates.len() as f32 * option_height,
                |heights| heights.iter().sum(),
            ) + model.candidates.len().saturating_sub(1) as f32 * panel_gap;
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
            let candidate_width = option_widths.iter().sum::<f32>()
                + visible_count.saturating_sub(1) as f32 * panel_gap;
            let nav_extra = if nav_count > 0 {
                panel_gap * if visible_count == 0 { 1.0 } else { 2.0 } + nav_width
            } else {
                0.0
            };
            (
                candidate_width + ai_horizontal_extra + nav_extra,
                preedit_height
                    + option_height.max(if nav_count > 0 { nav_button } else { 0.0 }),
            )
        };
        let width_f = self
            .s(theme.panel.min_width)
            .max(content_width.max(header_width) + panel_pad_left + panel_pad_right);
        let height_f = (content_height + panel_pad_top + panel_pad_bottom)
            .min(self.s(theme.panel.max_height));

        let Some(mut pm) =
            allocate_panel_pixmap(width_f, height_f, max_width, MAX_PIXMAP_HEIGHT as f32)
        else {
            tracing::warn!("candidate panel: failed to allocate pixmap {width_f}x{height_f}");
            return (Vec::new(), 0, 0, PanelHitAreas::default());
        };
        let (width, height) = (pm.width(), pm.height());
        if !self.supports_alpha {
            // A root-depth X11 visual treats premultiplied RGB as opaque.
            let color = theme.panel.background;
            pm.fill(Color::from_rgba8(color.red, color.green, color.blue, 255));
        }
        self.background.draw(
            &mut pm,
            theme.panel.background_image.as_deref(),
            self.s(theme.panel.corner_radius),
            theme.panel.background,
            theme.panel.border_color,
            self.s(theme.panel.border_width),
            None,
            theme.panel.material,
            Finish::panel(&theme, self.s(1.0)),
        );

        let mut y = panel_pad_top;
        if let Some(preedit) = model.preedit.as_ref() {
            let preedit_top = y + (header_row_height - preedit_size) * 0.5;
            let baseline = self.centered_line_baseline(y, header_row_height, preedit_size);
            if theme.ui.hide_candidate_panel {
                draw_rounded_rect(
                    &mut pm,
                    panel_pad_left + preedit_padding,
                    preedit_top,
                    self.text_width(preedit, preedit_size),
                    preedit_size,
                    0.0,
                    theme.candidate.selected_background,
                    theme.candidate.selected_background,
                    0.0,
                );
            }
            let preedit_color = if theme.ui.hide_candidate_panel {
                theme.candidate.selected_foreground
            } else {
                theme.candidate.foreground
            };
            self.draw_text_with_caret(
                &mut pm,
                preedit,
                panel_pad_left + preedit_padding,
                baseline,
                bgra(preedit_color),
                preedit_size,
                self.theme_weight,
                preedit_caret.map(|index| (index, bgra(preedit_caret_color(preedit_color)))),
            );
            y += preedit_height;
        } else if vertical_ai_header {
            y += preedit_height;
        }

        let header_right_x = panel_pad_left
            + content_width
                .max(header_width)
                .max((self.s(theme.panel.min_width) - panel_pad_left - panel_pad_right).max(0.0))
                .min(row_width);
        let candidates_pad_x = if ai_leading {
            panel_pad_left + ai_badge_slot + ai_divider_slot
        } else {
            panel_pad_left
        };
        let mut areas = layout(&PanelGeometry {
            vertical: model.orientation == PanelOrientation::Vertical,
            pad_x: candidates_pad_x,
            top: y,
            gap: panel_gap,
            option_widths: &option_widths,
            option_heights: option_heights.as_deref(),
            option_height,
            nav_button,
            can_go_previous: model.navigation.can_go_previous,
            can_go_next: model.navigation.can_go_next,
            header_nav: nav_in_header
                .then_some((header_right_x, panel_pad_top + header_row_height * 0.5)),
        });
        if show_ai_badge && model.orientation == PanelOrientation::Horizontal && !ai_leading {
            for rect in areas
                .previous_page
                .iter_mut()
                .chain(areas.next_page.iter_mut())
            {
                rect.x += ai_horizontal_extra;
            }
        }
        let draw_divider = |pm: &mut Pixmap, x: f32, cy: f32| {
            let h = (option_height * 0.56).max(self.s(12.0));
            let color = RgbaColor {
                red: theme.candidate.foreground.red,
                green: theme.candidate.foreground.green,
                blue: theme.candidate.foreground.blue,
                alpha: 38,
            };
            draw_rounded_rect(pm, x, cy - h * 0.5, ai_divider_w, h, 0.0, color, color, 0.0);
        };
        if show_ai_badge {
            let draw_ai_badge = |pm: &mut Pixmap, slot_x: f32, cy: f32| {
                if show_ai_tab {
                    let content_x = slot_x + ai_slot_inset;
                    ai_sparkle::draw_ai_sparkle(
                        pm,
                        content_x + ai_icon_size * 0.5,
                        cy,
                        ai_icon_size,
                        ai_color,
                        ai_phase,
                    );
                    let fg = theme.candidate.foreground;
                    let key_x = content_x + ai_icon_size + ai_tab_gap;
                    let key_y = cy - ai_tab_h * 0.5;
                    let tab_bg = RgbaColor {
                        red: fg.red,
                        green: fg.green,
                        blue: fg.blue,
                        alpha: ((fg.alpha as f32) * 0.08).round() as u8,
                    };
                    let tab_border = RgbaColor {
                        red: fg.red,
                        green: fg.green,
                        blue: fg.blue,
                        alpha: ((fg.alpha as f32) * 0.18).round() as u8,
                    };
                    draw_rounded_rect(
                        pm,
                        key_x,
                        key_y,
                        ai_tab_w,
                        ai_tab_h,
                        self.s(5.0),
                        tab_bg,
                        tab_border,
                        self.s(0.5).max(1.0),
                    );
                    let text_x = key_x + (ai_tab_w - (tab_right - tab_left)) * 0.5 - tab_left;
                    let text_baseline = cy - (tab_top + tab_bottom) * 0.5;
                    self.draw_text(
                        pm,
                        "Tab",
                        text_x,
                        text_baseline,
                        bgra(ai_color),
                        ai_tab_font_size,
                    );
                } else {
                    ai_sparkle::draw_ai_sparkle(
                        pm,
                        slot_x + ai_badge_slot * 0.5,
                        cy,
                        ai_icon_size,
                        ai_color,
                        ai_phase,
                    );
                }
            };
            if model.orientation == PanelOrientation::Vertical {
                let cy = panel_pad_top + header_row_height * 0.5;
                let slot_x = if vertical_ai_header {
                    panel_pad_left
                } else if nav_in_header {
                    header_right_x - nav_width - panel_gap - ai_badge_slot
                } else {
                    header_right_x - ai_badge_slot
                };
                draw_ai_badge(&mut pm, slot_x, cy);
            } else if ai_leading {
                let cy = y + option_height * 0.5;
                draw_ai_badge(&mut pm, panel_pad_left, cy);
                if !model.candidates.is_empty() {
                    draw_divider(&mut pm, panel_pad_left + ai_badge_slot + ai_divider_gap, cy);
                }
            } else {
                let cy = y + option_height * 0.5;
                let tail_x = last_visible
                    .map(|idx| areas.candidates[idx].x + areas.candidates[idx].width)
                    .unwrap_or(panel_pad_left);
                if !model.candidates.is_empty() {
                    draw_divider(&mut pm, tail_x + ai_divider_gap, cy);
                }
                draw_ai_badge(&mut pm, tail_x + ai_divider_slot, cy);
            }
        }
        for (index, (candidate, rect)) in model
            .candidates
            .iter()
            .zip(areas.candidates.iter())
            .enumerate()
        {
            if rect.width <= 0.0 {
                continue;
            }
            self.draw_candidate_option(
                &mut pm,
                candidate,
                *rect,
                stacked[index],
                label_size,
                font_size,
                comment_size,
                &theme,
                align_stacked_row,
                rect.width < natural_widths[index],
                hovered == Some(PanelClick::Candidate(candidate.index)),
                pressed == Some(PanelClick::Candidate(candidate.index)),
            );
            if theme.candidate.separator_visible && last_visible.is_some_and(|last| index < last) {
                let (x, y, width, height) = if model.orientation == PanelOrientation::Vertical {
                    (
                        rect.x,
                        rect.y + rect.height + panel_gap * 0.5,
                        rect.width,
                        self.scale,
                    )
                } else {
                    (
                        rect.x + rect.width + panel_gap * 0.5,
                        rect.y,
                        self.scale,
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
            (areas.previous_page, "‹", PanelClick::PreviousPage),
            (areas.next_page, "›", PanelClick::NextPage),
        ] {
            if let Some(rect) = rect {
                self.draw_navigation_button(
                    &mut pm,
                    rect,
                    glyph,
                    nav_font_size,
                    &theme,
                    hovered == Some(target) || pressed == Some(target),
                );
            }
        }
        let (pm, inset) = with_panel_shadow(
            pm,
            self.s(theme.panel.corner_radius),
            self.shadow(&theme, allow_shadow && theme.panel.shadow),
            self.scale,
        );
        let (buffer_width, buffer_height) = (pm.width(), pm.height());
        for rect in areas
            .candidates
            .iter_mut()
            .chain(areas.previous_page.iter_mut())
            .chain(areas.next_page.iter_mut())
        {
            rect.width = rect.width.min((width as f32 - rect.x).max(0.0));
            rect.height = rect.height.min((height as f32 - rect.y).max(0.0));
            rect.x += inset;
            rect.y += inset;
        }

        // Convert RGBA (tiny-skia) → BGRA (platform native)
        let mut out = pm.take();
        for px in out.chunks_exact_mut(4) {
            px.swap(0, 2); // R↔B
        }

        (out, buffer_width, buffer_height, areas)
    }

    pub fn render_mode_hint(&mut self, ascii_mode: bool) -> (Vec<u8>, u32, u32) {
        let theme = self.theme_resolver.current();
        let model = theme.mode_hint_model(ascii_mode);
        self.render_text_hint_themed(&model.text, &theme)
    }

    pub fn render_text_hint(&mut self, label: &str) -> (Vec<u8>, u32, u32) {
        let theme = self.theme_resolver.current();
        self.render_text_hint_themed(label, &theme)
    }

    fn render_text_hint_themed(
        &mut self,
        label: &str,
        theme: &keytao_theme::ResolvedImeTheme,
    ) -> (Vec<u8>, u32, u32) {
        self.render_text_hint_with_shadow(label, theme, true)
    }

    fn render_text_hint_with_shadow(
        &mut self,
        label: &str,
        theme: &keytao_theme::ResolvedImeTheme,
        allow_shadow: bool,
    ) -> (Vec<u8>, u32, u32) {
        self.update_theme_font_with_weight(
            theme.font.effective_family.as_deref(),
            theme.font.effective_file.as_deref(),
            theme.font.effective_index,
            theme.font.weight,
        );
        let hint_size = self.s(theme.mode_hint.font_size);
        let padding = hint_size / 6.0;
        let (left, top, right, bottom) = self.text_bounds(&label, hint_size);
        let text_width = right - left;
        let text_height = bottom - top;
        let width_f = self.s(theme.mode_hint.width).max(text_width + padding * 2.0);
        let height_f = self
            .s(theme.mode_hint.height)
            .max(text_height + padding * 2.0);
        let Some(mut pm) = allocate_panel_pixmap(
            width_f,
            height_f,
            MAX_PIXMAP_WIDTH as f32,
            MAX_PIXMAP_HEIGHT as f32,
        ) else {
            tracing::warn!("text hint: failed to allocate pixmap {width_f}x{height_f}");
            return (Vec::new(), 0, 0);
        };
        let (width, hint_height) = (pm.width(), pm.height());
        if !self.supports_alpha {
            let color = theme.mode_hint.background;
            pm.fill(Color::from_rgba8(color.red, color.green, color.blue, 255));
        }
        self.background.draw(
            &mut pm,
            theme.panel.background_image.as_deref(),
            self.s(theme.mode_hint.corner_radius)
                .min(hint_height as f32 * 0.5),
            theme.mode_hint.background,
            theme.mode_hint.border_color,
            self.s(theme.mode_hint.border_width),
            Some(self.s(1.0)),
            theme.panel.material,
            Finish::mode_hint(theme, self.s(1.0)),
        );

        let x = (width as f32 - text_width) * 0.5 - left;
        let baseline = (hint_height as f32 - text_height) * 0.5 - top;
        let outline = theme.mode_hint_outline_color();
        let offset = (hint_size * 0.04).max(1.0);
        for (dx, dy) in [(0.0, -offset), (-offset, 0.0), (offset, 0.0), (0.0, offset)] {
            self.draw_text(&mut pm, label, x + dx, baseline + dy, bgra(outline), hint_size);
        }
        self.draw_text(
            &mut pm,
            &label,
            x,
            baseline,
            bgra(theme.mode_hint.foreground),
            hint_size,
        );

        let (pm, _) = with_panel_shadow(
            pm,
            self.s(theme.mode_hint.corner_radius),
            self.shadow(theme, allow_shadow && theme.mode_hint.shadow),
            self.scale,
        );
        let (width, hint_height) = (pm.width(), pm.height());
        let mut out = pm.take();
        for px in out.chunks_exact_mut(4) {
            px.swap(0, 2);
        }

        (out, width, hint_height)
    }

    pub fn mode_hint_duration(&self) -> Duration {
        let theme = self.theme_resolver.current();
        Duration::from_secs_f32(theme.mode_hint.duration)
    }

    #[allow(clippy::too_many_arguments)]
    fn draw_candidate_option(
        &self,
        pm: &mut Pixmap,
        candidate: &keytao_theme::CandidateOptionModel,
        rect: PanelRect,
        stacked: Option<StackedCandidate>,
        label_size: f32,
        font_size: f32,
        comment_size: f32,
        theme: &keytao_theme::ResolvedImeTheme,
        align_stacked_row: bool,
        constrained: bool,
        hovered: bool,
        pressed: bool,
    ) {
        let PanelRect {
            x,
            y,
            width,
            height,
        } = rect;
        let candidate_theme = &theme.candidate;
        let background = if pressed {
            candidate_theme.pressed_background
        } else if candidate.selected {
            candidate_theme.selected_background
        } else if hovered {
            candidate_theme.hover_background
        } else {
            candidate_theme.background
        };
        let border = if candidate.selected {
            candidate_theme.selected_border_color
        } else {
            candidate_theme.border_color
        };
        let finish = if candidate.selected && !pressed {
            Finish::selection(theme)
        } else {
            Finish::default()
        };
        draw_finished_rect(
            pm,
            x,
            y,
            width,
            height,
            self.s(candidate_theme.corner_radius),
            background,
            border,
            self.s(candidate_theme.border_width),
            finish,
        );

        let option_pad_x = self.s(candidate_theme.padding_x);
        if let Some(color) = candidate_theme
            .selected_indicator_color
            .filter(|color| candidate.selected && color.alpha > 0)
        {
            let indicator_width = self.s(3.0).min(option_pad_x / 3.0).min(width / 3.0);
            let indicator_height = self.s(20.0).min(height * 0.55);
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
        let inline_gap = self.s(candidate_theme.inline_gap);
        let label_x = x + option_pad_x;
        let (text_x, baseline, comment_baseline) = if let Some(stacked) = stacked {
            let top = y + if align_stacked_row {
                self.s(candidate_theme.padding_y)
            } else {
                (height - stacked.height) * 0.5
            };
            (
                label_x + stacked.word_x,
                top + stacked.word_baseline,
                top + stacked.comment_baseline,
            )
        } else {
            let baseline = self.centered_line_baseline(y, height, font_size);
            (
                label_x + self.text_width(&candidate.label, label_size) + inline_gap,
                baseline,
                baseline,
            )
        };
        let label_color = if candidate.selected {
            candidate_theme.selected_label_color
        } else {
            candidate_theme.label_color
        };
        let text_color = if pressed {
            candidate_theme.pressed_foreground
        } else if candidate.selected {
            candidate_theme.selected_foreground
        } else {
            candidate_theme.foreground
        };
        let comment_color = if candidate.selected {
            candidate_theme.selected_comment_color
        } else {
            candidate_theme.comment_color
        };
        let right = x + width - option_pad_x;
        let label = if constrained {
            self.fit_line(&candidate.label, label_size, right - label_x)
        } else {
            Cow::Borrowed(candidate.label.as_str())
        };
        let mut word_draw_x = text_x;
        self.draw_text(pm, &label, label_x, baseline, bgra(label_color), label_size);
        if let Some(wrong) = candidate.replace.as_deref().filter(|s| !s.is_empty()) {
            let wrong_text = if constrained {
                self.fit_line(wrong, font_size, right - word_draw_x)
            } else {
                Cow::Borrowed(wrong)
            };
            let wrong_w = self.text_width(&wrong_text, font_size);
            let strike_color = RgbaColor {
                red: 221,
                green: 85,
                blue: 85,
                alpha: 220,
            };
            self.draw_text(
                pm,
                &wrong_text,
                word_draw_x,
                baseline,
                bgra(strike_color),
                font_size,
            );
            let strike_h = self.s(1.5).max(1.0);
            let strike_y = baseline - font_size * 0.34;
            draw_rounded_rect(
                pm,
                word_draw_x,
                strike_y,
                wrong_w,
                strike_h,
                0.0,
                strike_color,
                strike_color,
                0.0,
            );
            word_draw_x += wrong_w + inline_gap * 0.6;
        }
        let text = if constrained {
            self.fit_line(&candidate.text, font_size, right - word_draw_x)
        } else {
            Cow::Borrowed(candidate.text.as_str())
        };
        self.draw_text(pm, &text, word_draw_x, baseline, bgra(text_color), font_size);
        if let Some(comment) = candidate.comment.as_ref() {
            let comment_x = if stacked.is_some() {
                text_x
            } else {
                if text != candidate.text {
                    return;
                }
                word_draw_x + self.text_width(&text, font_size) + inline_gap
            };
            let comment = if constrained {
                self.fit_line(comment, comment_size, right - comment_x)
            } else {
                Cow::Borrowed(comment.as_str())
            };
            self.draw_text(
                pm,
                &comment,
                comment_x,
                comment_baseline,
                bgra(comment_color),
                comment_size,
            );
        }
    }

    fn draw_navigation_button(
        &self,
        pm: &mut Pixmap,
        rect: PanelRect,
        glyph: &str,
        font_size: f32,
        theme: &keytao_theme::ResolvedImeTheme,
        hovered: bool,
    ) {
        if hovered {
            draw_rounded_rect(
                pm,
                rect.x,
                rect.y,
                rect.width,
                rect.height,
                self.s(theme.navigation.corner_radius),
                theme.navigation.hover_background,
                theme.navigation.hover_background,
                0.0,
            );
        }
        let (left, top, right, bottom) =
            self.text_bounds_weighted(glyph, font_size, FontWeight::Regular);
        let x = rect.x + (rect.width - (right - left)) * 0.5 - left;
        let baseline = (rect.y + (rect.height - (bottom - top)) * 0.5 - top).round();
        self.draw_text_weighted(
            pm,
            glyph,
            x,
            baseline,
            bgra(theme.navigation.foreground),
            font_size,
            FontWeight::Regular,
        );
    }

    fn centered_line_baseline(&self, y: f32, height: f32, size: f32) -> f32 {
        self.centered_line_baseline_weighted(y, height, size, self.theme_weight)
    }

    fn centered_line_baseline_weighted(
        &self,
        y: f32,
        height: f32,
        size: f32,
        weight: FontWeight,
    ) -> f32 {
        for sample in ['中', '候', 'H'] {
            if let Some(layout) = self.layout_glyph(sample, size, weight) {
                if layout.width > 0 && layout.rows > 0 {
                    let top = -layout.top;
                    let bottom = top + layout.rows as f32;
                    return (y + (height - (bottom - top)) * 0.5 - top).round();
                }
            }
        }
        (y + height * 0.5 + size * 0.38).round()
    }

    fn ellipsis(&self) -> &'static str {
        self.ellipsis_weighted(self.theme_weight)
    }

    fn ellipsis_weighted(&self, weight: FontWeight) -> &'static str {
        if self.has_glyph_for_char('…', weight) {
            "…"
        } else {
            "..."
        }
    }

    fn fit_line<'a>(&self, text: &'a str, size: f32, width: f32) -> Cow<'a, str> {
        self.fit_line_weighted(text, size, width, self.theme_weight)
    }

    fn fit_line_weighted<'a>(
        &self,
        text: &'a str,
        size: f32,
        width: f32,
        weight: FontWeight,
    ) -> Cow<'a, str> {
        if width <= 0.0 {
            return Cow::Borrowed("");
        }
        let ellipsis = self.ellipsis_weighted(weight);
        let ellipsis_width = self.text_bounds_weighted(ellipsis, size, weight).2;
        let mut pen = 0.0;
        let mut prefix = 0;
        for (index, ch) in text.char_indices() {
            if !is_zero_width_selector(ch) {
                let (advance, right) = self
                    .layout_glyph(ch, size, weight)
                    .map_or((size * 0.5, size * 0.5), |layout| {
                        let right = layout.left + layout.width as f32;
                        (layout.advance, right.max(layout.advance))
                    });
                if pen + right > width {
                    if ellipsis_width > width {
                        return Cow::Borrowed("");
                    }
                    let mut fitted = String::with_capacity(prefix + ellipsis.len());
                    fitted.push_str(&text[..prefix]);
                    fitted.push_str(ellipsis);
                    return Cow::Owned(fitted);
                }
                pen += advance;
            }
            if pen + ellipsis_width <= width {
                prefix = index + ch.len_utf8();
            }
        }
        Cow::Borrowed(text)
    }

    fn s(&self, value: f32) -> f32 {
        value * self.scale
    }

    #[cfg(test)]
    fn update_theme_font(&mut self, family: Option<&str>, file: Option<&str>, index: u32) {
        self.update_theme_font_with_weight(family, file, index, self.theme_weight);
    }

    fn update_theme_font_with_weight(
        &mut self,
        family: Option<&str>,
        file: Option<&str>,
        index: u32,
        weight: FontWeight,
    ) {
        let family = family.unwrap_or("").trim();
        let file = file.map(str::trim).filter(|path| !path.is_empty());
        let index = if file.is_some() { index } else { 0 };
        self.theme_weight = weight;
        if self.font_family == family
            && self.font_file.as_deref() == file
            && self.font_index == index
        {
            let Some(failed_stamp) = self.failed_import_stamp.as_ref() else {
                return;
            };
            // Retry a failed imported file only after the file or its directory changes.
            if file.is_some_and(|path| imported_font_stamp(path) == *failed_stamp) {
                return;
            }
        }
        self.weight_faces.borrow_mut().clear();
        self.failed_import_stamp = None;
        self.font_family = family.to_owned();
        self.font_file = file.map(str::to_owned);
        self.font_index = index;
        self.glyph_cache.get_mut().clear();
        if let Some(path) = file {
            // Stamp first: a file replaced during the load must count as changed.
            let stamp = imported_font_stamp(path);
            let loaded = load_imported_face_for_weight(
                &self.library,
                path,
                (!family.is_empty()).then_some(family),
                index,
                weight,
            );
            if loaded.is_none() {
                self.failed_import_stamp = Some(stamp);
            } else {
                let default_face = self.load_default_face_for_weight(weight);
                self.weight_faces.borrow_mut().insert(
                    font_weight_css(weight),
                    WeightFaces {
                        theme_face: loaded,
                        default_face,
                    },
                );
            }
        }
    }

    fn load_default_face_for_weight(&self, weight: FontWeight) -> Option<LoadedFace> {
        if self.base_source.allow_weight_lookup {
            if let Some((source, fc_weight)) = load_font_with_weight(weight) {
                if let Some(loaded) = load_face_for_weight(
                    &self.library,
                    &source.path,
                    source.index,
                    weight,
                    fc_weight,
                ) {
                    return Some(loaded);
                }
            }
        }
        load_face_for_weight(
            &self.library,
            &self.base_source.path,
            self.base_source.index,
            weight,
            None,
        )
    }

    fn load_theme_face_for_weight(&self, weight: FontWeight) -> Option<LoadedFace> {
        if let Some(path) = self.font_file.as_deref() {
            if self.failed_import_stamp.is_some() {
                return None;
            }
            return load_imported_face_for_weight(
                &self.library,
                path,
                (!self.font_family.is_empty()).then_some(self.font_family.as_str()),
                self.font_index,
                weight,
            );
        }
        if self.font_family.is_empty() {
            return None;
        }
        let pattern = fontconfig_pattern(&self.font_family, Some("zh"), Some(weight));
        let (path, index, fc_weight) = fc_match(&pattern)?;
        load_face_for_weight(
            &self.library,
            &path,
            index.unwrap_or(0),
            weight,
            fc_weight,
        )
    }

    fn ensure_weight_faces(&self, weight: FontWeight) {
        let key = font_weight_css(weight);
        if self.weight_faces.borrow().contains_key(&key) {
            return;
        }
        let theme_face = self.load_theme_face_for_weight(weight);
        let default_face = self.load_default_face_for_weight(weight);
        self.weight_faces.borrow_mut().insert(
            key,
            WeightFaces {
                theme_face,
                default_face,
            },
        );
    }

    fn layout_glyph(
        &self,
        ch: char,
        size: f32,
        weight: FontWeight,
    ) -> Option<RefMut<'_, GlyphLayout>> {
        let key = (ch, size.to_bits(), font_weight_css(weight));
        let mut cache = self.glyph_cache.borrow_mut();
        if cache.len() == MAX_CACHED_GLYPHS && !cache.contains_key(&key) {
            cache.clear();
        }
        RefMut::filter_map(cache, |cache| {
            cache
                .entry(key)
                .or_insert_with(|| self.rasterize_glyph(ch, size, weight))
                .as_mut()
        })
        .ok()
    }

    fn rasterize_glyph(&self, ch: char, size: f32, weight: FontWeight) -> Option<GlyphLayout> {
        self.ensure_weight_faces(weight);
        let faces = self.weight_faces.borrow();
        let entry = faces.get(&font_weight_css(weight))?;
        let prefer_color = is_default_emoji_presentation(ch);

        let try_loaded = |loaded: &LoadedFace| -> Option<GlyphLayout> {
            if loaded.face.get_char_index(ch as usize).unwrap_or_default() != 0 {
                Self::rasterize_from_face(&loaded.face, ch, size, loaded.embolden)
            } else {
                None
            }
        };
        let try_symbol = |face: &Face| -> Option<GlyphLayout> {
            if face.get_char_index(ch as usize).unwrap_or_default() != 0 {
                Self::rasterize_from_face(face, ch, size, false)
            } else {
                None
            }
        };

        if prefer_color {
            if let Some(theme) = entry.theme_face.as_ref().filter(|f| f.face.has_color()) {
                if let Some(layout) = try_loaded(theme) {
                    return Some(layout);
                }
            }
            if let Some(default) = entry.default_face.as_ref().filter(|f| f.face.has_color()) {
                if let Some(layout) = try_loaded(default) {
                    return Some(layout);
                }
            }
            for face in self.symbol_faces.iter().filter(|f| f.has_color()) {
                if let Some(layout) = try_symbol(face) {
                    return Some(layout);
                }
            }
        }
        if let Some(theme) = entry.theme_face.as_ref() {
            if let Some(layout) = try_loaded(theme) {
                return Some(layout);
            }
        }
        if let Some(default) = entry.default_face.as_ref() {
            if let Some(layout) = try_loaded(default) {
                return Some(layout);
            }
        }
        for face in &self.symbol_faces {
            if let Some(layout) = try_symbol(face) {
                return Some(layout);
            }
        }
        None
    }

    fn rasterize_from_face(
        face: &Face,
        ch: char,
        size: f32,
        embolden: bool,
    ) -> Option<GlyphLayout> {
        if !size.is_finite() || size <= 0.0 {
            return None;
        }
        let max_extent = (size * MAX_GLYPH_EXTENT_FACTOR).max(MIN_GLYPH_EXTENT_PX);
        let color_face = face.has_color();
        let load_flags = if color_face {
            LoadFlag::RENDER | LoadFlag::COLOR
        } else {
            LoadFlag::TARGET_NORMAL
        };
        if face.set_pixel_sizes(0, size.ceil() as u32).is_err() {
            let _ = face.select_size(0);
        }
        face.load_char(ch as usize, load_flags).ok()?;
        if !color_face {
            let glyph = face.glyph();
            let raw_advance = glyph.advance().x as f32 / 64.0;
            let metrics = glyph.metrics();
            let outline_w = metrics.width as f32 / 64.0;
            let outline_h = metrics.height as f32 / 64.0;
            let bearing_x = metrics.horiBearingX as f32 / 64.0;
            let bearing_y = metrics.horiBearingY as f32 / 64.0;
            if !raw_advance.is_finite()
                || raw_advance < 0.0
                || raw_advance > max_extent
                || !outline_w.is_finite()
                || !outline_h.is_finite()
                || outline_w < 0.0
                || outline_h < 0.0
                || outline_w > max_extent
                || outline_h > max_extent
                || !bearing_x.is_finite()
                || !bearing_y.is_finite()
                || bearing_x.abs() > max_extent
                || bearing_y.abs() > max_extent
            {
                return None;
            }
            let slot = glyph.raw() as *const _ as ffi::FT_GlyphSlot;
            unsafe {
                if embolden {
                    ffi::FT_GlyphSlot_Embolden(slot);
                }
                if ffi::FT_Render_Glyph(slot, ffi::FT_RENDER_MODE_NORMAL) != 0 {
                    return None;
                }
            }
        }

        let glyph = face.glyph();
        let bitmap = glyph.bitmap();
        let bitmap_width = bitmap.width().max(0) as usize;
        let bitmap_rows = bitmap.rows().max(0) as usize;
        let buffer = bitmap.buffer();
        if buffer.len() > MAX_GLYPH_BITMAP_BYTES {
            return None;
        }
        let visible = bitmap_width > 0 && bitmap_rows > 0 && !buffer.is_empty();
        let pixel_mode = bitmap.pixel_mode().ok();
        let color = pixel_mode == Some(PixelMode::Bgra);
        if color {
            if bitmap_width > MAX_COLOR_BITMAP_DIM || bitmap_rows > MAX_COLOR_BITMAP_DIM {
                return None;
            }
        } else if bitmap_width as f32 > max_extent || bitmap_rows as f32 > max_extent {
            return None;
        }
        let scale = if visible && color {
            (size * COLOR_GLYPH_HEIGHT_FACTOR / bitmap_rows as f32)
                .min(size * COLOR_GLYPH_WIDTH_FACTOR / bitmap_width as f32)
                .min(1.0)
        } else {
            1.0
        };
        let (width, rows) = if visible {
            (
                ((bitmap_width as f32 * scale).ceil() as usize).max(1),
                ((bitmap_rows as f32 * scale).ceil() as usize).max(1),
            )
        } else {
            (0, 0)
        };
        let left = glyph.bitmap_left() as f32 * scale;
        let top = glyph.bitmap_top() as f32 * scale;
        let advance = if visible && color {
            width as f32 + size * 0.1
        } else {
            (glyph.advance().x as f32 / 64.0).max(size * 0.35)
        };
        if !left.is_finite()
            || !top.is_finite()
            || !advance.is_finite()
            || advance < 0.0
            || advance > max_extent
            || left.abs() > max_extent
            || top.abs() > max_extent
            || width as f32 > max_extent
            || rows as f32 > max_extent
        {
            return None;
        }
        Some(GlyphLayout {
            bitmap: buffer.to_vec(),
            bitmap_width,
            bitmap_rows,
            pitch: bitmap.pitch(),
            pixel_mode,
            left,
            top,
            scale,
            width,
            rows,
            advance,
        })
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
        self.draw_text_weighted(pm, text, x, baseline, color, size, self.theme_weight);
    }

    #[allow(clippy::too_many_arguments)]
    fn draw_text_weighted(
        &self,
        pm: &mut Pixmap,
        text: &str,
        x: f32,
        baseline: f32,
        color: [u8; 4],
        size: f32,
        weight: FontWeight,
    ) {
        self.draw_text_with_caret(pm, text, x, baseline, color, size, weight, None);
    }

    #[allow(clippy::too_many_arguments)]
    fn draw_text_with_caret(
        &self,
        pm: &mut Pixmap,
        text: &str,
        mut x: f32,
        baseline: f32,
        color: [u8; 4],
        size: f32,
        weight: FontWeight,
        caret: Option<(usize, [u8; 4])>,
    ) {
        for (char_index, ch) in text.chars().enumerate() {
            if is_zero_width_selector(ch) {
                continue;
            }
            let draw_color = match caret {
                Some((caret_index, caret_color)) if caret_index == char_index => caret_color,
                _ => color,
            };
            let Some(layout) = self.layout_glyph(ch, size, weight) else {
                x += size * 0.5;
                continue;
            };
            let pitch = layout.pitch.unsigned_abs() as usize;
            let buffer = &layout.bitmap;
            let gx = (x + layout.left) as i32;
            let gy = (baseline - layout.top) as i32;

            for row in 0..layout.rows {
                let scaled_row = (row as f32 / layout.scale).floor() as usize;
                let source_row = if layout.pitch >= 0 {
                    scaled_row.min(layout.bitmap_rows - 1)
                } else {
                    layout.bitmap_rows - scaled_row.min(layout.bitmap_rows - 1) - 1
                };
                for col in 0..layout.width {
                    let source_col = (col as f32 / layout.scale).floor() as usize;
                    let source_col = source_col.min(layout.bitmap_width - 1);
                    let (r, g, b, alpha) = match layout.pixel_mode {
                        Some(PixelMode::Bgra) => {
                            let offset = source_row * pitch + source_col * 4;
                            if offset + 3 >= buffer.len() {
                                continue;
                            }
                            (
                                buffer[offset + 2],
                                buffer[offset + 1],
                                buffer[offset],
                                buffer[offset + 3],
                            )
                        }
                        _ => {
                            let offset = source_row * pitch + source_col;
                            if offset >= buffer.len() {
                                continue;
                            }
                            let alpha = buffer[offset];
                            (draw_color[2], draw_color[1], draw_color[0], alpha)
                        }
                    };
                    if alpha == 0 {
                        continue;
                    }
                    let px = gx + col as i32;
                    let py = gy + row as i32;
                    if px < 0 || py < 0 || px >= pm.width() as i32 || py >= pm.height() as i32 {
                        continue;
                    }
                    if layout.pixel_mode == Some(PixelMode::Bgra) {
                        blend_premultiplied_pixel(
                            pm,
                            px,
                            py,
                            r,
                            g,
                            b,
                            alpha,
                            draw_color[3] as f32 / 255.0,
                        );
                    } else {
                        blend_pixel(
                            pm,
                            px,
                            py,
                            r,
                            g,
                            b,
                            alpha as f32 / 255.0 * draw_color[3] as f32 / 255.0,
                        );
                    }
                }
            }
            x += layout.advance;
        }
    }

    fn text_width(&self, text: &str, size: f32) -> f32 {
        self.text_width_weighted(text, size, self.theme_weight)
    }

    fn text_width_weighted(&self, text: &str, size: f32, weight: FontWeight) -> f32 {
        text.chars()
            .filter(|ch| !is_zero_width_selector(*ch))
            .map(|ch| {
                self.layout_glyph(ch, size, weight)
                    .map_or(size * 0.5, |layout| layout.advance)
            })
            .sum()
    }

    fn text_bounds(&self, text: &str, size: f32) -> (f32, f32, f32, f32) {
        self.text_bounds_weighted(text, size, self.theme_weight)
    }

    fn text_bounds_weighted(
        &self,
        text: &str,
        size: f32,
        weight: FontWeight,
    ) -> (f32, f32, f32, f32) {
        let mut x: f32 = 0.0;
        let mut left: f32 = 0.0;
        let mut right: f32 = 0.0;
        let mut top = f32::INFINITY;
        let mut bottom = f32::NEG_INFINITY;
        for ch in text.chars().filter(|ch| !is_zero_width_selector(*ch)) {
            let Some(layout) = self.layout_glyph(ch, size, weight) else {
                x += size * 0.5;
                continue;
            };
            if layout.width > 0 && layout.rows > 0 {
                let glyph_left = x + layout.left;
                let glyph_top = -layout.top;
                left = left.min(glyph_left);
                right = right.max(glyph_left + layout.width as f32);
                top = top.min(glyph_top);
                bottom = bottom.max(glyph_top + layout.rows as f32);
            }
            x += layout.advance;
        }
        if !top.is_finite() {
            top = -size;
            bottom = 0.0;
        }
        (left, top, right.max(x), bottom)
    }

    fn has_glyph_for_char(&self, ch: char, weight: FontWeight) -> bool {
        self.ensure_weight_faces(weight);
        let faces = self.weight_faces.borrow();
        let entry = faces.get(&font_weight_css(weight));
        entry.is_some_and(|e| {
            e.theme_face
                .as_ref()
                .is_some_and(|f| f.face.get_char_index(ch as usize).unwrap_or_default() != 0)
                || e.default_face
                    .as_ref()
                    .is_some_and(|f| f.face.get_char_index(ch as usize).unwrap_or_default() != 0)
        }) || self
            .symbol_faces
            .iter()
            .any(|face| face.get_char_index(ch as usize).unwrap_or_default() != 0)
    }

    #[cfg(test)]
    fn has_theme_face(&self) -> bool {
        self.weight_faces
            .borrow()
            .get(&font_weight_css(self.theme_weight))
            .is_some_and(|entry| entry.theme_face.is_some())
    }

    #[cfg(test)]
    fn glyph_uses_theme_face(&self, ch: char) -> bool {
        self.ensure_weight_faces(self.theme_weight);
        self.weight_faces
            .borrow()
            .get(&font_weight_css(self.theme_weight))
            .and_then(|entry| entry.theme_face.as_ref())
            .is_some_and(|f| f.face.get_char_index(ch as usize).unwrap_or_default() != 0)
    }
}

/// `ImeState::cursor` counts Unicode scalar values.
fn preedit_with_caret(state: &ImeState) -> (String, usize) {
    if state.preedit.is_empty() {
        return (String::new(), 0);
    }
    let caret = state.cursor.min(state.preedit.chars().count());
    let mut text = state.preedit.clone();
    let byte = state
        .preedit
        .char_indices()
        .nth(caret)
        .map_or(text.len(), |(index, _)| index);
    text.insert(byte, '|');
    (text, caret)
}

fn is_zero_width_selector(ch: char) -> bool {
    matches!(
        ch,
        '\u{fe0e}' | '\u{fe0f}' | '\u{200d}' | '\u{1f3fb}'..='\u{1f3ff}'
    )
}

fn is_default_emoji_presentation(ch: char) -> bool {
    matches!(
        ch as u32,
        0x231A..=0x231B
            | 0x23E9..=0x23EC
            | 0x23F0
            | 0x23F3
            | 0x25FD..=0x25FE
            | 0x2614..=0x2615
            | 0x2648..=0x2653
            | 0x267F
            | 0x2693
            | 0x26A1
            | 0x26AA..=0x26AB
            | 0x26BD..=0x26BE
            | 0x26C4..=0x26C5
            | 0x26CE
            | 0x26D4
            | 0x26EA
            | 0x26F2..=0x26F3
            | 0x26F5
            | 0x26FA
            | 0x26FD
            | 0x2705
            | 0x270A..=0x270B
            | 0x2728
            | 0x274C
            | 0x274E
            | 0x2753..=0x2755
            | 0x2757
            | 0x2795..=0x2797
            | 0x27B0
            | 0x27BF
            | 0x2B1B..=0x2B1C
            | 0x2B50
            | 0x2B55
            | 0x1F004
            | 0x1F0CF
            | 0x1F18E
            | 0x1F191..=0x1F19A
            | 0x1F201
            | 0x1F21A
            | 0x1F22F
            | 0x1F232..=0x1F236
            | 0x1F238..=0x1F23A
            | 0x1F250..=0x1F251
            | 0x1F300..=0x1F9FF
            | 0x1FA70..=0x1FAFF
    )
}

pub(crate) fn state_to_panel_input(state: &ImeState) -> CandidatePanelInput {
    state_to_panel_input_with_tab_comment(state, false)
}

pub(crate) fn state_to_desktop_panel_input(state: &ImeState) -> CandidatePanelInput {
    state_to_panel_input_with_tab_comment(state, true)
}

fn state_to_panel_input_with_tab_comment(
    state: &ImeState,
    include_tab_comment: bool,
) -> CandidatePanelInput {
    let cloud_start = if state.prediction {
        Some(0)
    } else {
        state.cloud_start
    };
    let tab_index = (include_tab_comment && !state.prediction_loading)
        .then_some(cloud_start)
        .flatten();
    CandidatePanelInput {
        preedit: state.preedit.clone(),
        candidates: state
            .candidates
            .iter()
            .enumerate()
            .map(|(index, candidate)| {
                let comment = candidate
                    .comment
                    .clone()
                    .or_else(|| (Some(index) == tab_index).then(|| "Tab".into()));
                ThemeCandidate {
                    text: candidate.text.clone(),
                    comment,
                    replace: candidate.replace.clone(),
                    delete_chars: candidate.delete_chars,
                    replace_tail: candidate.replace_tail.clone(),
                }
            })
            .collect(),
        highlighted_candidate_index: state.highlighted_candidate_index,
        page: state.page,
        is_last_page: state.is_last_page,
        select_keys: state.select_keys.clone(),
    }
}

fn bgra(color: RgbaColor) -> [u8; 4] {
    [color.blue, color.green, color.red, color.alpha]
}

fn with_panel_shadow(
    body: Pixmap,
    radius: f32,
    shadow: Option<PanelShadow>,
    scale: f32,
) -> (Pixmap, f32) {
    let Some((mut result, inset)) = shadow.and_then(|shadow| {
        shadow_backdrop(body.width(), body.height(), radius, &shadow, scale)
    }) else {
        return (body, 0.0);
    };
    result.draw_pixmap(
        inset as i32,
        inset as i32,
        body.as_ref(),
        &PixmapPaint::default(),
        Transform::identity(),
        None,
    );
    (result, inset as f32)
}

fn blend_pixel(pm: &mut Pixmap, px: i32, py: i32, r: u8, g: u8, b: u8, alpha: f32) {
    if alpha <= 0.0 || px < 0 || py < 0 || px >= pm.width() as i32 || py >= pm.height() as i32 {
        return;
    }
    let off = (py as usize * pm.width() as usize + px as usize) * 4;
    let d = pm.data_mut();
    let a = alpha.min(1.0);
    d[off] = lerp(d[off], r, a);
    d[off + 1] = lerp(d[off + 1], g, a);
    d[off + 2] = lerp(d[off + 2], b, a);
    d[off + 3] = (255.0 * a + d[off + 3] as f32 * (1.0 - a)).round() as u8;
}

fn blend_premultiplied_pixel(
    pm: &mut Pixmap,
    px: i32,
    py: i32,
    r: u8,
    g: u8,
    b: u8,
    alpha: u8,
    opacity: f32,
) {
    if alpha == 0
        || opacity <= 0.0
        || px < 0
        || py < 0
        || px >= pm.width() as i32
        || py >= pm.height() as i32
    {
        return;
    }
    let off = (py as usize * pm.width() as usize + px as usize) * 4;
    let d = pm.data_mut();
    let op = opacity.clamp(0.0, 1.0);
    let sr = r as f32 * op;
    let sg = g as f32 * op;
    let sb = b as f32 * op;
    let sa = alpha as f32 * op;
    let inv_sa = 1.0 - (sa / 255.0);
    d[off] = (sr + d[off] as f32 * inv_sa).round().clamp(0.0, 255.0) as u8;
    d[off + 1] = (sg + d[off + 1] as f32 * inv_sa)
        .round()
        .clamp(0.0, 255.0) as u8;
    d[off + 2] = (sb + d[off + 2] as f32 * inv_sa)
        .round()
        .clamp(0.0, 255.0) as u8;
    d[off + 3] = (sa + d[off + 3] as f32 * inv_sa)
        .round()
        .clamp(0.0, 255.0) as u8;
}


#[inline]
fn lerp(bg: u8, fg: u8, a: f32) -> u8 {
    (bg as f32 * (1.0 - a) + fg as f32 * a) as u8
}

#[cfg(test)]
mod x11_shadow_tests {
    use super::{
        effective_caret_height, select_monitor_rect, x11_panel_position,
        x11_panel_position_for_caret, x11_shadow_supported, MonitorRect,
    };

    #[test]
    fn shadows_require_compositor_and_argb_visual() {
        assert!(x11_shadow_supported(32, 42));
        assert!(!x11_shadow_supported(32, 0));
        assert!(!x11_shadow_supported(24, 42));
        assert!(!x11_shadow_supported(24, 0));
    }

    #[test]
    fn shadow_inset_keeps_body_at_caret_at_every_scale() {
        for scale in [1.0_f32, 1.25, 2.0] {
            let inset = (24.0 * scale).ceil() as i32;
            let size = (200 + inset as u32 * 2, 100 + inset as u32 * 2);
            let origin = x11_panel_position((300, 250), size, inset, (1920, 1080), 8, 4);
            assert_eq!((origin.0 + inset, origin.1 + inset), (300, 254));
        }
    }

    #[test]
    fn shadow_panel_flips_body_above_caret_and_clamps_full_window() {
        let origin = x11_panel_position((300, 1040), (248, 148), 24, (1920, 1080), 8, 4);
        assert_eq!(origin, (276, 912));
        assert_eq!(origin.1 + 24 + 100, 1040 - 4);
        assert_eq!(
            x11_panel_position((1910, 1060), (248, 148), 24, (1920, 1080), 8, 4),
            (1664, 932),
        );
        assert_eq!(
            x11_panel_position((0, 0), (248, 148), 24, (1920, 1080), 8, 4),
            (8, 0),
        );
    }

    #[test]
    fn panels_without_shadow_keep_anchor_and_centered_hints() {
        assert_eq!(
            x11_panel_position((300, 250), (200, 100), 0, (1920, 1080), 8, 4),
            (300, 254),
        );
        let inset = 24;
        let width = 128;
        let body_left = 300 - (width - inset * 2) / 2;
        assert_eq!(
            x11_panel_position(
                (body_left, 250),
                (width as u32, 100),
                inset,
                (1920, 1080),
                8,
                0
            ),
            (300 - width / 2, 226),
        );
    }

    #[test]
    fn caret_height_places_panel_below_bottom_and_flips_above_top() {
        let monitor = MonitorRect {
            x: 0,
            y: 0,
            width: 1920,
            height: 1080,
        };
        // Normal placement: panel body sits caret_gap below (y + caret_height).
        let below = x11_panel_position_for_caret((300, 200), 36, (248, 148), 24, monitor, 8, 4);
        assert_eq!((below.0 + 24, below.1 + 24), (300, 200 + 36 + 4));

        // Near bottom of monitor: flips above caret top (y), never covering the text line.
        let above = x11_panel_position_for_caret((300, 1010), 36, (248, 148), 24, monitor, 8, 4);
        let visible_bottom = above.1 + 24 + 100;
        assert_eq!(visible_bottom, 1010 - 4);
    }

    #[test]
    fn multi_monitor_selection_clamps_to_active_monitor() {
        let left = MonitorRect {
            x: 0,
            y: 0,
            width: 1920,
            height: 1080,
        };
        let right = MonitorRect {
            x: 1920,
            y: 0,
            width: 2560,
            height: 1440,
        };
        let fallback = MonitorRect {
            x: 0,
            y: 0,
            width: 4480,
            height: 1440,
        };

        // Caret near bottom of shorter left monitor must flip within 1080, not spill into dead space.
        let active = select_monitor_rect(&[left, right], (1850, 1020), fallback);
        assert_eq!(active, left);
        let origin = x11_panel_position_for_caret((1850, 1020), 24, (248, 148), 24, active, 8, 4);
        assert_eq!(origin.0 + 248 + 8, 1920);
        assert_eq!(origin.1 + 24 + 100, 1020 - 4);

        // Caret on right monitor clamps to right monitor coordinates.
        let active_right = select_monitor_rect(&[left, right], (2000, 1380), fallback);
        assert_eq!(active_right, right);
        let origin_right =
            x11_panel_position_for_caret((2000, 1380), 24, (248, 148), 24, active_right, 8, 4);
        assert!(origin_right.0 >= right.x + 8);
        assert_eq!(origin_right.1 + 24 + 100, 1380 - 4);
    }

    #[test]
    fn effective_caret_height_preserves_reported_and_falls_back_on_zero() {
        assert_eq!(effective_caret_height(32, 2.0), 32);
        assert_eq!(effective_caret_height(0, 1.0), 20);
        assert_eq!(effective_caret_height(-4, 2.0), 40);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use keytao_core::Candidate;

    #[test]
    fn candidate_text_renders_visible_pixels() {
        let Some(source) = load_font() else {
            eprintln!("skipping panel render test: no CJK font found");
            return;
        };
        let Some(mut renderer) = PanelRenderer::new(source) else {
            eprintln!("skipping panel render test: font source could not be reopened");
            return;
        };

        let mut state = ImeState::empty();
        state.candidates = vec![Candidate {
            text: "候选".repeat(20),
            comment: None,
            ..Candidate::default()
        }];

        let (pixels, width, _) = renderer.render(&state, 1920.0);
        assert!(
            width > 320,
            "long candidate was capped at the legacy theme width"
        );
        let (_, constrained_width, _) = renderer.render(&state, 480.0);
        assert_eq!(constrained_width, 480 - renderer.screen_margin() as u32 * 2);
        let visible_colors = pixels
            .chunks_exact(4)
            .filter(|pixel| pixel[3] > 0)
            .map(|pixel| [pixel[0], pixel[1], pixel[2], pixel[3]])
            .collect::<HashSet<_>>()
            .len();

        assert!(
            visible_colors > 2,
            "candidate panel text rendered no visible pixels"
        );
    }

    #[test]
    fn long_horizontal_candidates_keep_neighbors_and_paging_clickable() {
        let Some(mut renderer) = load_font().and_then(PanelRenderer::new) else {
            eprintln!("skipping candidate overflow test: no CJK font found");
            return;
        };
        let mut state = ImeState::empty();
        state.candidates = (0..5)
            .map(|_| Candidate {
                text: "超长候选文字".repeat(20),
                comment: None,
                ..Candidate::default()
            })
            .collect();
        state.highlighted_candidate_index = 3;
        state.is_last_page = false;
        let mut theme = keytao_theme::ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.panel.orientation = PanelOrientation::Horizontal;
        let (_, width, _, areas) = renderer.render_themed(&state, 480.0, &theme, true);
        for index in 2..=4 {
            let rect = areas.candidates[index];
            assert!(rect.width > areas.candidates[0].width);
            assert!(rect.x + rect.width <= width as f32);
            assert_eq!(
                areas.click_at(
                    f64::from(rect.x + rect.width * 0.5),
                    f64::from(rect.y + rect.height * 0.5),
                ),
                Some(crate::panel_hit::PanelClick::Candidate(index)),
            );
        }
        let next = areas.next_page.unwrap();
        assert!(next.width > 0.0 && next.x + next.width <= width as f32);
        assert_eq!(
            areas.click_at(f64::from(next.x + 1.0), f64::from(next.y + 1.0)),
            Some(crate::panel_hit::PanelClick::NextPage),
        );

        let text = renderer.fit_line(&state.candidates[3].text, theme.font.size, 100.0);
        assert!(text.ends_with(renderer.ellipsis()));
        assert!(renderer.text_bounds(&text, theme.font.size).2 <= 100.0);
    }

    #[test]
    fn candidate_comment_expands_panel_width() {
        let Some(source) = load_font() else {
            eprintln!("skipping comment render test: no CJK font found");
            return;
        };
        let Some(mut renderer) = PanelRenderer::new(source) else {
            eprintln!("skipping comment render test: font source could not be reopened");
            return;
        };

        let mut base = ImeState::empty();
        base.candidates = vec![Candidate {
            text: "这".to_string(),
            comment: None,
            ..Candidate::default()
        }];

        let mut with_comment = base.clone();
        with_comment.candidates[0].comment = Some("abcdefghijklmnopqrstuvwxyz".repeat(3));

        let (_, base_width, _) = renderer.render(&base, 1920.0);
        let (_, comment_width, _) = renderer.render(&with_comment, 1920.0);

        assert!(
            comment_width > base_width,
            "candidate comment did not affect rendered panel width"
        );
        assert!(
            comment_width > 320,
            "long comment was capped at the legacy theme width"
        );
    }

    #[test]
    fn candidate_below_uses_glyph_bounds_and_clickable_rows() {
        let Some(mut renderer) = load_font().and_then(PanelRenderer::new) else {
            eprintln!("skipping stacked candidate render test: no CJK font found");
            return;
        };
        let mut state = ImeState::empty();
        state.candidates = vec![
            Candidate {
                text: "候选文字".into(),
                comment: Some("注释拼音 gpq".into()),
                ..Candidate::default()
            },
            Candidate {
                text: "候选文字".into(),
                comment: None,
                ..Candidate::default()
            },
        ];
        let color = |red, green, blue| RgbaColor {
            red,
            green,
            blue,
            alpha: 255,
        };
        let mut theme = keytao_theme::ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.candidate.selected_label_color = color(255, 0, 0);
        theme.candidate.selected_foreground = color(0, 255, 0);
        theme.candidate.selected_comment_color = color(0, 0, 255);
        theme.candidate.foreground = color(255, 0, 255);
        for orientation in [PanelOrientation::Vertical, PanelOrientation::Horizontal] {
            theme.panel.orientation = orientation;
            theme.candidate.comment_position = CommentPosition::Inline;
            let (_, _, _, inline) = renderer.render_themed(&state, 1920.0, &theme, true);
            theme.candidate.comment_position = CommentPosition::Below;
            let (pixels, width, _, stacked) = renderer.render_themed(&state, 1920.0, &theme, true);
            let first = stacked.candidates[0];
            assert!(first.width < inline.candidates[0].width);
            assert!(first.height > inline.candidates[0].height);
            if orientation == PanelOrientation::Vertical {
                assert_eq!(stacked.candidates[1].height, inline.candidates[1].height);
            }

            let glyph_positions = |color| {
                pixels
                    .chunks_exact(4)
                    .enumerate()
                    .filter(|(_, pixel)| *pixel == bgra(color))
                    .map(|(i, _)| (i % width as usize, i / width as usize))
                    .collect::<Vec<_>>()
            };
            let label = glyph_positions(theme.candidate.selected_label_color);
            let word = glyph_positions(theme.candidate.selected_foreground);
            let comment = glyph_positions(theme.candidate.selected_comment_color);
            if orientation == PanelOrientation::Horizontal {
                let unannotated = glyph_positions(theme.candidate.foreground);
                assert!(!unannotated.is_empty());
                assert_eq!(
                    word.iter().map(|(_, y)| y).min(),
                    unannotated.iter().map(|(_, y)| y).min()
                );
            }
            assert!(
                label.iter().map(|(x, _)| x).max().unwrap()
                    < word.iter().map(|(x, _)| x).min().unwrap()
            );
            assert!(
                word.iter().map(|(_, y)| y).max().unwrap()
                    < comment.iter().map(|(_, y)| y).min().unwrap()
            );
            let (x, y) = comment[0];
            assert_eq!(
                stacked.click_at(x as f64, y as f64),
                Some(crate::panel_hit::PanelClick::Candidate(0))
            );
        }
        let (_, width, _, constrained) = renderer.render_themed(&state, 70.0, &theme, true);
        let first = constrained.candidates[0];
        assert!(first.x + first.width <= width as f32);
    }

    #[test]
    fn emoji_hint_has_fallback_font() {
        let Some(source) = load_font() else {
            eprintln!("skipping emoji fallback test: no CJK font found");
            return;
        };
        let Some(renderer) = PanelRenderer::new(source) else {
            eprintln!("skipping emoji fallback test: font source could not be reopened");
            return;
        };

        assert!(
            renderer.has_glyph_for_char('🚫', FontWeight::Regular),
            "emoji hint has no fallback font"
        );
    }

    #[test]
    fn mode_hint_renders_visible_pixels() {
        let Some(source) = load_font() else {
            eprintln!("skipping mode hint render test: no CJK font found");
            return;
        };
        let Some(mut renderer) = PanelRenderer::new(source) else {
            eprintln!("skipping mode hint render test: font source could not be reopened");
            return;
        };

        let (pixels, _, _) = renderer.render_mode_hint(false);
        let visible_text_pixels = pixels.chunks_exact(4).filter(|pixel| pixel[3] != 0).count();

        assert!(
            visible_text_pixels > 0,
            "mode hint rendered no visible pixels"
        );
    }

    #[test]
    fn measured_text_bounds_contain_rendered_glyphs() {
        let Some(source) = load_font() else {
            eprintln!("skipping text bounds test: no CJK font found");
            return;
        };
        let Some(renderer) = PanelRenderer::with_scale(source, 1.0) else {
            eprintln!("skipping text bounds test: font source could not be reopened");
            return;
        };

        let text = "j中英";
        let sizes = [10.0, 20.0, 36.0];
        let bounds = sizes.map(|size| renderer.text_bounds(text, size));
        let cached_glyphs = renderer.glyph_cache.borrow().len();
        assert_eq!(cached_glyphs, sizes.len() * text.chars().count());
        for (size, (left, top, right, bottom)) in sizes.into_iter().zip(bounds) {
            let mut pm = Pixmap::new(256, 128).unwrap();
            let x = 32.0;
            let baseline = 64.0;
            renderer.draw_text(&mut pm, text, x, baseline, [0, 0, 0, 255], size);
            let mut visible = false;
            for (index, pixel) in pm.data().chunks_exact(4).enumerate() {
                if pixel[3] == 0 {
                    continue;
                }
                visible = true;
                let px = (index % pm.width() as usize) as f32;
                let py = (index / pm.width() as usize) as f32;
                assert!(px >= x + left && px < x + right);
                assert!(py >= baseline + top && py < baseline + bottom);
            }
            assert!(visible, "text bounds check rendered no visible glyphs");
        }
        assert_eq!(renderer.glyph_cache.borrow().len(), cached_glyphs);
    }

    #[test]
    fn explicit_panel_scale_expands_candidate_panel() {
        let Some(source) = load_font() else {
            eprintln!("skipping panel scale test: no CJK font found");
            return;
        };
        let Some(mut normal) = PanelRenderer::with_scale(source.clone(), 1.0) else {
            eprintln!("skipping panel scale test: font source could not be reopened");
            return;
        };
        let Some(mut scaled) = PanelRenderer::with_scale(source, 2.0) else {
            eprintln!("skipping panel scale test: font source could not be reopened");
            return;
        };

        let mut state = ImeState::empty();
        state.preedit = "fan".to_string();
        state.candidates = vec![Candidate {
            text: "这".to_string(),
            comment: Some("~a".to_string()),
            ..Candidate::default()
        }];

        let (_, normal_width, normal_height) = normal.render(&state, 1920.0);
        let (_, scaled_width, scaled_height) = scaled.render(&state, 3840.0);

        assert!(scaled_width > normal_width);
        assert!(scaled_height > normal_height);
    }

    #[test]
    fn inline_candidate_and_navigation_glyphs_are_vertically_centered() {
        let Some(source) = load_font() else {
            eprintln!("skipping vertical alignment test: no CJK font found");
            return;
        };
        let color = |red, green, blue| RgbaColor {
            red,
            green,
            blue,
            alpha: 255,
        };
        let mut state = ImeState::empty();
        state.candidates = vec![
            Candidate {
                text: "这".into(),
                comment: None,
                ..Candidate::default()
            },
            Candidate {
                text: "只能".into(),
                comment: Some("~a".into()),
                ..Candidate::default()
            },
        ];
        state.is_last_page = false;

        for scale in [1.0_f32, 2.0] {
            let Some(mut renderer) = PanelRenderer::with_scale(source.clone(), scale) else {
                eprintln!("skipping vertical alignment test: font source could not be reopened");
                return;
            };
            for font_size in [14.0_f32, 17.0, 22.0] {
                let mut theme = keytao_theme::ResolvedImeTheme::default();
                theme.panel.shadow = false;
                theme.panel.orientation = PanelOrientation::Horizontal;
                theme.candidate.comment_position = CommentPosition::Inline;
                theme.candidate.min_height = 28.0;
                theme.candidate.padding_y = 4.0;
                theme.font.size = font_size;
                theme.panel.background = color(20, 24, 30);
                theme.candidate.selected_background = color(40, 60, 80);
                theme.candidate.selected_foreground = color(0, 255, 0);
                theme.navigation.foreground = color(255, 0, 255);

                let (pixels, width, _, areas) =
                    renderer.render_themed(&state, 1920.0 * scale, &theme, false);
                let rect = areas.candidates[0];
                let nav_rect = areas.next_page.expect("next page button should be visible");

                let y_span = |target: RgbaColor, bounds: PanelRect| {
                    let min_x = bounds.x.floor() as usize;
                    let max_x = (bounds.x + bounds.width).ceil() as usize;
                    let min_y = bounds.y.floor() as usize;
                    let max_y = (bounds.y + bounds.height).ceil() as usize;
                    let mut top = usize::MAX;
                    let mut bottom = 0usize;
                    for py in min_y..max_y {
                        for px in min_x..max_x {
                            let off = (py * width as usize + px) * 4;
                            let p = &pixels[off..off + 4];
                            // Identify glyphs blended toward the bright channel-distinct foreground.
                            let matches = if target.green == 255 {
                                p[1] > 180 && p[2] < 100
                            } else {
                                p[2] > 160 && p[0] > 160 && p[1] < 100
                            };
                            if matches {
                                top = top.min(py);
                                bottom = bottom.max(py);
                            }
                        }
                    }
                    assert!(
                        top <= bottom,
                        "expected visible glyph pixels at scale={scale} font_size={font_size}"
                    );
                    (top as f32, bottom as f32)
                };

                let (word_top, word_bottom) = y_span(theme.candidate.selected_foreground, rect);
                let word_top_gap = word_top - rect.y;
                let word_bottom_gap = (rect.y + rect.height - 1.0) - word_bottom;
                assert!(
                    (word_top_gap - word_bottom_gap).abs() <= 2.5 * scale,
                    "candidate glyph off-center at scale={scale} font_size={font_size}: top_gap={word_top_gap}, bottom_gap={word_bottom_gap}"
                );

                let (nav_top, nav_bottom) = y_span(theme.navigation.foreground, nav_rect);
                let nav_top_gap = nav_top - rect.y;
                let nav_bottom_gap = (rect.y + rect.height - 1.0) - nav_bottom;
                assert!(
                    (nav_top_gap - nav_bottom_gap).abs() <= 2.0 * scale,
                    "navigation glyph off-center at scale={scale} font_size={font_size}: top_gap={nav_top_gap}, bottom_gap={nav_bottom_gap}"
                );
            }
        }
    }

    #[test]
    fn ai_sparkle_renders_for_loading_and_ai_results_without_fake_candidate() {
        let Some(mut renderer) = load_font().and_then(|src| PanelRenderer::with_scale(src, 1.0))
        else {
            eprintln!("skipping AI sparkle test: no CJK font found");
            return;
        };
        let color = |red, green, blue| RgbaColor {
            red,
            green,
            blue,
            alpha: 255,
        };
        let mut theme = keytao_theme::ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.panel.background = color(20, 24, 30);
        theme.candidate.selected_border_color = color(0, 220, 255);

        let count_accent = |pixels: &[u8]| {
            pixels
                .chunks_exact(4)
                .filter(|px| px[0] > 100 && px[1] > 90 && px[2] < 60 && px[3] > 0)
                .count()
        };

        // 1) Post-commit loading-only compact pill (no candidates, no text)
        let mut loading_only = ImeState::empty();
        loading_only.prediction_loading = true;
        let (pill_px, pill_w, pill_h, pill_areas) =
            renderer.render_themed(&loading_only, 1920.0, &theme, false);
        assert!(pill_w > 0 && pill_h > 0 && pill_w < 80, "expected compact pill, got {pill_w}x{pill_h}");
        assert!(pill_areas.candidates.is_empty());
        assert!(count_accent(&pill_px) > 10, "expected visible AI sparkle pixels in loading pill");

        // 2) Composing + loading: no fake candidate added, panel expands for AI badge
        let mut base = ImeState::empty();
        base.candidates = vec![Candidate {
            text: "不错".into(),
            ..Candidate::default()
        }];
        let (_, base_w, _, base_areas) = renderer.render_themed(&base, 1920.0, &theme, false);
        let mut composing_loading = base.clone();
        composing_loading.prediction_loading = true;
        let (comp_px, comp_w, _, comp_areas) =
            renderer.render_themed(&composing_loading, 1920.0, &theme, false);
        assert_eq!(comp_areas.candidates.len(), base_areas.candidates.len());
        assert!(comp_w > base_w, "expected AI sparkle slot to widen horizontal row");
        assert!(count_accent(&comp_px) > 10);

        // 3) Post-commit AI results: leading static AI sparkle + Tab keycap before candidate 0,
        // without injecting a "Tab" candidate comment into the custom panel input.
        let mut ai_post = ImeState::empty();
        ai_post.prediction = true;
        ai_post.candidates = vec![Candidate {
            text: "开会吧".into(),
            ..Candidate::default()
        }];
        assert_eq!(state_to_panel_input(&ai_post).candidates[0].comment, None);
        assert_eq!(
            super::state_to_desktop_panel_input(&ai_post).candidates[0]
                .comment
                .as_deref(),
            Some("Tab")
        );
        let mut ai_correction = ImeState::empty();
        ai_correction.prediction = true;
        ai_correction.candidates = vec![Candidate {
            text: "格式".into(),
            replace: Some("格试".into()),
            ..Candidate::default()
        }];
        assert_eq!(
            state_to_panel_input(&ai_correction).candidates[0].comment,
            None
        );
        assert_eq!(
            super::state_to_desktop_panel_input(&ai_correction).candidates[0]
                .comment
                .as_deref(),
            Some("Tab")
        );
        let (post_px, post_w, _, post_areas) =
            renderer.render_themed(&ai_post, 1920.0, &theme, false);
        let mut ai_post_loading = ai_post.clone();
        ai_post_loading.prediction_loading = true;
        let (_, post_load_w, _, post_load_areas) =
            renderer.render_themed(&ai_post_loading, 1920.0, &theme, false);
        assert!(post_w > post_load_w, "expected Tab keycap to widen leading AI badge slot");
        assert!(post_areas.candidates[0].x > post_load_areas.candidates[0].x);
        assert!(count_accent(&post_px) > 10);

        // 4) Composing + AI results: trailing sparkle + Tab keycap shifts page buttons.
        let mut composing_ai = base.clone();
        composing_ai.is_last_page = false;
        composing_ai.cloud_start = Some(1);
        composing_ai.candidates.push(Candidate {
            text: "真不错".into(),
            ..Candidate::default()
        });
        let mut composing_ai_loading = composing_ai.clone();
        composing_ai_loading.prediction_loading = true;
        let (_, trail_load_w, _, trail_load_areas) =
            renderer.render_themed(&composing_ai_loading, 1920.0, &theme, false);
        let (_, trail_ready_w, _, trail_ready_areas) =
            renderer.render_themed(&composing_ai, 1920.0, &theme, false);
        assert!(trail_ready_w > trail_load_w);
        assert!(
            trail_ready_areas.next_page.unwrap().x > trail_load_areas.next_page.unwrap().x
        );

        // 5) Narrow panel omits Tab keycap while keeping the suggestions.
        let narrow_screen = (post_load_w as f32).min(115.0);
        let (_, _, _, narrow_load_areas) =
            renderer.render_themed(&ai_post_loading, narrow_screen, &theme, false);
        let (_, _, _, narrow_ready_areas) =
            renderer.render_themed(&ai_post, narrow_screen, &theme, false);
        assert_eq!(
            narrow_ready_areas.candidates[0].x,
            narrow_load_areas.candidates[0].x
        );
        assert!(narrow_ready_areas.candidates[0].width > 0.0);

        // 6) Vertical panel header holds sparkle + Tab without inflating header height.
        let mut vertical_theme = theme.clone();
        vertical_theme.panel.orientation = PanelOrientation::Vertical;
        let (_, _, vert_load_h, vert_load_areas) =
            renderer.render_themed(&ai_post_loading, 1920.0, &vertical_theme, false);
        let (_, vert_ready_w, vert_ready_h, vert_ready_areas) =
            renderer.render_themed(&ai_post, 1920.0, &vertical_theme, false);
        assert_eq!(vert_ready_h, vert_load_h);
        assert!(vert_ready_w > 0);
        assert_eq!(
            vert_ready_areas.candidates[0].y,
            vert_load_areas.candidates[0].y
        );
    }

    #[test]
    fn render_wayland_omits_exterior_shadow_padding_for_exact_caret_anchor() {
        let Some(mut renderer) = load_font().and_then(|src| PanelRenderer::with_scale(src, 1.0))
        else {
            eprintln!("skipping wayland shadow alignment test: no CJK font found");
            return;
        };
        let mut theme = keytao_theme::ResolvedImeTheme::default();
        theme.panel.shadow = true;
        theme.mode_hint.shadow = true;
        theme.panel.corner_radius = 10.0;

        let mut state = ImeState::empty();
        state.preedit = "ni".into();
        state.candidates = vec![Candidate {
            text: "你".into(),
            ..Candidate::default()
        }];

        let include_preedit = !theme.ui.effective_embedded_composition();
        let (_, shadow_w, shadow_h, shadow_areas) =
            renderer.render_themed_with_shadow(&state, 1920.0, &theme, include_preedit, true);
        let wayland = renderer.render_wayland(
            Some(&state),
            false,
            1.0,
            1920.0,
            None,
            &theme,
            PanelPointerState::default(),
        );

        // X11 shadow adds 24px margin on all four sides (48px total width/height).
        assert_eq!(wayland.width + 48, shadow_w);
        assert_eq!(wayland.height + 48, shadow_h);
        assert!((shadow_areas.candidates[0].x - wayland.hit_areas.candidates[0].x - 24.0).abs() < 0.5);
        assert!((shadow_areas.candidates[0].y - wayland.hit_areas.candidates[0].y - 24.0).abs() < 0.5);
        // Rounded corner alpha stays transparent even without exterior shadow padding.
        assert_eq!(wayland.pixels[3], 0);

        // Mode hint and loading pill also omit exterior shadow padding on Wayland.
        let (_, hint_shadow_w, hint_shadow_h) =
            renderer.render_text_hint_with_shadow("中", &theme, true);
        let wayland_hint = renderer.render_wayland(
            None,
            false,
            1.0,
            1920.0,
            Some("中"),
            &theme,
            PanelPointerState::default(),
        );
        assert_eq!(wayland_hint.width + 48, hint_shadow_w);
        assert_eq!(wayland_hint.height + 48, hint_shadow_h);

        let mut loading = ImeState::empty();
        loading.prediction_loading = true;
        let (_, pill_shadow_w, pill_shadow_h, _) =
            renderer.render_themed_with_shadow(&loading, 1920.0, &theme, false, true);
        let wayland_pill = renderer.render_wayland(
            Some(&loading),
            false,
            1.0,
            1920.0,
            None,
            &theme,
            PanelPointerState::default(),
        );
        assert_eq!(wayland_pill.width + 48, pill_shadow_w);
        assert_eq!(wayland_pill.height + 48, pill_shadow_h);
    }

    fn test_temp_dir(label: &str) -> std::path::PathBuf {
        use std::sync::atomic::{AtomicU64, Ordering};
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "keytao-linux-panel-font-{label}-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("create temp test dir");
        dir
    }

    fn sfnt_checksum(data: &[u8]) -> u32 {
        data.chunks(4).fold(0u32, |sum, chunk| {
            let mut word = [0u8; 4];
            word[..chunk.len()].copy_from_slice(chunk);
            sum.wrapping_add(u32::from_be_bytes(word))
        })
    }

    fn build_test_name_table(family: &str) -> Vec<u8> {
        let ps_name: String = family
            .chars()
            .filter(|ch| ch.is_ascii_alphanumeric() || *ch == '-')
            .collect();
        let records = [
            (1u16, family),
            (2u16, "Regular"),
            (4u16, family),
            (6u16, ps_name.as_str()),
        ];
        let mut string_data = Vec::new();
        let mut entries = Vec::new();
        for (name_id, text) in records {
            let offset = string_data.len() as u16;
            for unit in text.encode_utf16() {
                string_data.extend_from_slice(&unit.to_be_bytes());
            }
            let len = (string_data.len() as u16) - offset;
            entries.push((name_id, len, offset));
        }
        let header_len = 6 + entries.len() * 12;
        let mut table = Vec::with_capacity(header_len + string_data.len());
        table.extend_from_slice(&0u16.to_be_bytes());
        table.extend_from_slice(&(entries.len() as u16).to_be_bytes());
        table.extend_from_slice(&(header_len as u16).to_be_bytes());
        for (name_id, len, offset) in entries {
            table.extend_from_slice(&3u16.to_be_bytes());
            table.extend_from_slice(&1u16.to_be_bytes());
            table.extend_from_slice(&0x0409u16.to_be_bytes());
            table.extend_from_slice(&name_id.to_be_bytes());
            table.extend_from_slice(&len.to_be_bytes());
            table.extend_from_slice(&offset.to_be_bytes());
        }
        table.extend_from_slice(&string_data);
        table
    }

    fn build_test_ttf_tables(
        family: &str,
        advance: u16,
        x_min: i16,
        x_max: i16,
    ) -> Vec<([u8; 4], Vec<u8>)> {
        let mut os2 = vec![0u8; 96];
        os2[0..2].copy_from_slice(&4u16.to_be_bytes());
        os2[4..6].copy_from_slice(&400u16.to_be_bytes());
        os2[6..8].copy_from_slice(&5u16.to_be_bytes());
        os2[62..64].copy_from_slice(&0x0040u16.to_be_bytes());
        os2[64..66].copy_from_slice(&0x0031u16.to_be_bytes());
        os2[66..68].copy_from_slice(&0x0062u16.to_be_bytes());
        os2[68..70].copy_from_slice(&800i16.to_be_bytes());
        os2[70..72].copy_from_slice(&(-200i16).to_be_bytes());
        os2[74..76].copy_from_slice(&800u16.to_be_bytes());
        os2[76..78].copy_from_slice(&200u16.to_be_bytes());

        // Map '1', 'A', 'T', 'a', 'b' -> glyph 1 (deliberately omitting CJK).
        let chars: &[u16] = &[0x0031, 0x0041, 0x0054, 0x0061, 0x0062];
        let seg_count = (chars.len() + 1) as u16;
        let seg_count_x2 = seg_count * 2;
        let entry_selector = (seg_count as u32).ilog2() as u16;
        let search_range = 2 * (1u16 << entry_selector);
        let range_shift = seg_count_x2 - search_range;
        let sub_len = 16 + seg_count_x2 * 4;

        let mut cmap = Vec::new();
        cmap.extend_from_slice(&0u16.to_be_bytes());
        cmap.extend_from_slice(&1u16.to_be_bytes());
        cmap.extend_from_slice(&3u16.to_be_bytes());
        cmap.extend_from_slice(&1u16.to_be_bytes());
        cmap.extend_from_slice(&12u32.to_be_bytes());
        cmap.extend_from_slice(&4u16.to_be_bytes());
        cmap.extend_from_slice(&sub_len.to_be_bytes());
        cmap.extend_from_slice(&0u16.to_be_bytes());
        cmap.extend_from_slice(&seg_count_x2.to_be_bytes());
        cmap.extend_from_slice(&search_range.to_be_bytes());
        cmap.extend_from_slice(&entry_selector.to_be_bytes());
        cmap.extend_from_slice(&range_shift.to_be_bytes());
        for &code in chars {
            cmap.extend_from_slice(&code.to_be_bytes());
        }
        cmap.extend_from_slice(&0xFFFFu16.to_be_bytes());
        cmap.extend_from_slice(&0u16.to_be_bytes());
        for &code in chars {
            cmap.extend_from_slice(&code.to_be_bytes());
        }
        cmap.extend_from_slice(&0xFFFFu16.to_be_bytes());
        for &code in chars {
            let delta = 1i16.wrapping_sub(code as i16);
            cmap.extend_from_slice(&delta.to_be_bytes());
        }
        cmap.extend_from_slice(&1i16.to_be_bytes());
        for _ in 0..seg_count {
            cmap.extend_from_slice(&0u16.to_be_bytes());
        }

        let mut glyf = Vec::new();
        glyf.extend_from_slice(&1i16.to_be_bytes());
        glyf.extend_from_slice(&x_min.to_be_bytes());
        glyf.extend_from_slice(&0i16.to_be_bytes());
        glyf.extend_from_slice(&x_max.to_be_bytes());
        glyf.extend_from_slice(&700i16.to_be_bytes());
        glyf.extend_from_slice(&3u16.to_be_bytes());
        glyf.extend_from_slice(&0u16.to_be_bytes());
        glyf.extend_from_slice(&[0x01, 0x01, 0x01, 0x01]);
        glyf.extend_from_slice(&x_min.to_be_bytes());
        glyf.extend_from_slice(&0i16.to_be_bytes());
        glyf.extend_from_slice(&(x_max - x_min).to_be_bytes());
        glyf.extend_from_slice(&0i16.to_be_bytes());
        glyf.extend_from_slice(&0i16.to_be_bytes());
        glyf.extend_from_slice(&700i16.to_be_bytes());
        glyf.extend_from_slice(&0i16.to_be_bytes());
        glyf.extend_from_slice(&(-700i16).to_be_bytes());
        while glyf.len() % 4 != 0 {
            glyf.push(0);
        }

        let mut loca = Vec::new();
        loca.extend_from_slice(&0u16.to_be_bytes());
        loca.extend_from_slice(&0u16.to_be_bytes());
        loca.extend_from_slice(&((glyf.len() / 2) as u16).to_be_bytes());

        let mut head = vec![0u8; 54];
        head[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        head[12..16].copy_from_slice(&0x5F0F_3CF5u32.to_be_bytes());
        head[16..18].copy_from_slice(&0x000Bu16.to_be_bytes());
        head[18..20].copy_from_slice(&1000u16.to_be_bytes());
        head[36..38].copy_from_slice(&x_min.to_be_bytes());
        head[40..42].copy_from_slice(&x_max.to_be_bytes());
        head[42..44].copy_from_slice(&700i16.to_be_bytes());
        head[46..48].copy_from_slice(&8u16.to_be_bytes());
        head[48..50].copy_from_slice(&2i16.to_be_bytes());

        let mut hhea = vec![0u8; 36];
        hhea[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        hhea[4..6].copy_from_slice(&800i16.to_be_bytes());
        hhea[6..8].copy_from_slice(&(-200i16).to_be_bytes());
        hhea[10..12].copy_from_slice(&advance.max(500).to_be_bytes());
        hhea[34..36].copy_from_slice(&2u16.to_be_bytes());

        let mut hmtx = Vec::new();
        hmtx.extend_from_slice(&500u16.to_be_bytes());
        hmtx.extend_from_slice(&0i16.to_be_bytes());
        hmtx.extend_from_slice(&advance.to_be_bytes());
        hmtx.extend_from_slice(&x_min.to_be_bytes());

        let mut maxp = vec![0u8; 32];
        maxp[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        maxp[4..6].copy_from_slice(&2u16.to_be_bytes());
        maxp[6..8].copy_from_slice(&4u16.to_be_bytes());
        maxp[8..10].copy_from_slice(&1u16.to_be_bytes());

        let mut post = vec![0u8; 32];
        post[0..4].copy_from_slice(&0x0003_0000u32.to_be_bytes());

        let mut tables = vec![
            (*b"OS/2", os2),
            (*b"cmap", cmap),
            (*b"glyf", glyf),
            (*b"head", head),
            (*b"hhea", hhea),
            (*b"hmtx", hmtx),
            (*b"loca", loca),
            (*b"maxp", maxp),
            (*b"name", build_test_name_table(family)),
            (*b"post", post),
        ];
        tables.sort_by_key(|(tag, _)| *tag);
        tables
    }

    fn write_sfnt_directory(
        out: &mut Vec<u8>,
        tables: &[([u8; 4], Vec<u8>)],
        table_offsets: &[u32],
    ) {
        let num_tables = tables.len() as u16;
        let entry_selector = (num_tables as u32).ilog2() as u16;
        let search_range = 16 * (1u16 << entry_selector);
        let range_shift = num_tables * 16 - search_range;
        out.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        out.extend_from_slice(&num_tables.to_be_bytes());
        out.extend_from_slice(&search_range.to_be_bytes());
        out.extend_from_slice(&entry_selector.to_be_bytes());
        out.extend_from_slice(&range_shift.to_be_bytes());
        for ((tag, data), &offset) in tables.iter().zip(table_offsets) {
            out.extend_from_slice(tag);
            out.extend_from_slice(&sfnt_checksum(data).to_be_bytes());
            out.extend_from_slice(&offset.to_be_bytes());
            out.extend_from_slice(&(data.len() as u32).to_be_bytes());
        }
    }

    fn build_test_ttf(family: &str, advance: u16, x_min: i16, x_max: i16) -> Vec<u8> {
        let tables = build_test_ttf_tables(family, advance, x_min, x_max);
        let mut offset = (12 + tables.len() * 16) as u32;
        let mut offsets = Vec::with_capacity(tables.len());
        for (_, data) in &tables {
            offsets.push(offset);
            offset += ((data.len() + 3) & !3) as u32;
        }
        let mut out = Vec::with_capacity(offset as usize);
        write_sfnt_directory(&mut out, &tables, &offsets);
        for (_, data) in &tables {
            out.extend_from_slice(data);
            while out.len() % 4 != 0 {
                out.push(0);
            }
        }
        out
    }

    fn build_test_ttc(faces: &[(&str, u16, i16, i16)]) -> Vec<u8> {
        let table_sets: Vec<_> = faces
            .iter()
            .map(|&(family, advance, x_min, x_max)| {
                build_test_ttf_tables(family, advance, x_min, x_max)
            })
            .collect();
        let header_len = 12 + table_sets.len() * 4;
        let mut dir_offsets = Vec::with_capacity(table_sets.len());
        let mut cursor = header_len as u32;
        for tables in &table_sets {
            dir_offsets.push(cursor);
            cursor += (12 + tables.len() * 16) as u32;
        }
        let mut all_table_offsets = Vec::with_capacity(table_sets.len());
        for tables in &table_sets {
            let mut offsets = Vec::with_capacity(tables.len());
            for (_, data) in tables {
                offsets.push(cursor);
                cursor += ((data.len() + 3) & !3) as u32;
            }
            all_table_offsets.push(offsets);
        }
        let mut out = Vec::with_capacity(cursor as usize);
        out.extend_from_slice(b"ttcf");
        out.extend_from_slice(&1u16.to_be_bytes());
        out.extend_from_slice(&0u16.to_be_bytes());
        out.extend_from_slice(&(table_sets.len() as u32).to_be_bytes());
        for &dir_offset in &dir_offsets {
            out.extend_from_slice(&dir_offset.to_be_bytes());
        }
        for (tables, offsets) in table_sets.iter().zip(&all_table_offsets) {
            write_sfnt_directory(&mut out, tables, offsets);
        }
        for tables in &table_sets {
            for (_, data) in tables {
                out.extend_from_slice(data);
                while out.len() % 4 != 0 {
                    out.push(0);
                }
            }
        }
        out
    }

    #[test]
    fn imported_font_draws_without_fontconfig_falls_back_and_updates_on_file_or_index_change() {
        let dir = test_temp_dir("imported");
        let narrow_path = dir.join("narrow.ttf");
        let wide_path = dir.join("wide.ttf");
        let ttc_path = dir.join("pair.ttc");
        let missing_path = dir.join("missing.ttf");
        let broken_path = dir.join("broken.ttf");
        let empty_path = dir.join("empty.ttf");
        let truncated_path = dir.join("truncated.ttf");
        let narrow_bytes = build_test_ttf("KeyTaoUnregisteredTestFont", 360, 40, 220);
        std::fs::write(&narrow_path, &narrow_bytes).expect("write narrow");
        std::fs::write(
            &wide_path,
            build_test_ttf("KeyTaoUnregisteredTestFont", 920, 20, 880),
        )
        .expect("write wide");
        std::fs::write(
            &ttc_path,
            build_test_ttc(&[
                ("KeyTaoUnregisteredTestFont", 360, 40, 220),
                ("KeyTaoUnregisteredTestFont", 920, 20, 880),
            ]),
        )
        .expect("write ttc");
        std::fs::write(&broken_path, b"not a valid sfnt font").expect("write broken");
        std::fs::write(&empty_path, b"").expect("write empty");
        std::fs::write(&truncated_path, &narrow_bytes[..64]).expect("write truncated");

        // Always build the fallback source from a real system font if present,
        // or the narrow test font as a minimal base so the test never silently skips.
        let base_source = load_font().unwrap_or(FontSource {
            path: narrow_path.to_string_lossy().into_owned(),
            index: 0,
            allow_weight_lookup: false,
        });
        let mut renderer = PanelRenderer::with_scale(base_source, 1.0).expect("build renderer");

        let mut theme = keytao_theme::ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.mode_hint.shadow = false;
        theme.mode_hint.english_text = "A".into();

        let mut state = ImeState::empty();
        state.preedit = "ab".into();
        state.cloud_start = Some(0);
        state.candidates = vec![Candidate {
            text: "A中".into(),
            comment: None,
            replace: Some("a".into()),
            ..Candidate::default()
        }];

        // Baseline without an imported file.
        let (baseline_px, baseline_w, baseline_h, _) =
            renderer.render_themed(&state, 1920.0, &theme, true);
        let (baseline_hint_px, _, _) =
            renderer.render_text_hint_with_shadow("A", &theme, false);

        // 1) Imported file is used even though fontconfig does not know the family.
        theme.font.effective_family = Some("KeyTaoUnregisteredTestFont".into());
        theme.font.effective_file = Some(narrow_path.to_string_lossy().into_owned());
        theme.font.effective_index = 0;
        let (narrow_px, narrow_w, _, _) = renderer.render_themed(&state, 1920.0, &theme, true);
        let (narrow_hint_px, _, _) =
            renderer.render_text_hint_with_shadow("A", &theme, false);
        assert!(renderer.has_theme_face());

        // Missing glyph ('中') falls back to the base face when a CJK font is installed.
        if load_font().is_some() {
            assert!(renderer.has_glyph_for_char('中', renderer.theme_weight));
            assert!(!renderer.glyph_uses_theme_face('中'));
        }

        // 2) Changing ONLY effective_file (same family) changes the drawn glyph and pixels.
        theme.font.effective_file = Some(wide_path.to_string_lossy().into_owned());
        let (wide_px, wide_w, _, _) = renderer.render_themed(&state, 1920.0, &theme, true);
        let (wide_hint_px, _, _) = renderer.render_text_hint_with_shadow("A", &theme, false);
        assert_ne!(narrow_px, wide_px);
        assert!(wide_w > narrow_w);
        assert_ne!(narrow_hint_px, wide_hint_px);

        // 3) Changing ONLY effective_index inside a TTC changes the drawn glyph.
        theme.font.effective_file = Some(ttc_path.to_string_lossy().into_owned());
        theme.font.effective_index = 0;
        let (ttc0_px, _, _, _) = renderer.render_themed(&state, 1920.0, &theme, true);
        theme.font.effective_index = 1;
        let (ttc1_px, _, _, _) = renderer.render_themed(&state, 1920.0, &theme, true);
        assert_eq!(ttc0_px, narrow_px);
        assert_eq!(ttc1_px, wide_px);

        // 4) Missing, empty, broken, truncated, and bad-index files fall back cleanly.
        for (path, index) in [
            (&missing_path, 0),
            (&empty_path, 0),
            (&broken_path, 0),
            (&truncated_path, 0),
            (&narrow_path, 99),
        ] {
            theme.font.effective_file = Some(path.to_string_lossy().into_owned());
            theme.font.effective_index = index;
            let (fallback_px, fallback_w, fallback_h, _) =
                renderer.render_themed(&state, 1920.0, &theme, true);
            assert!(!renderer.has_theme_face());
            assert_eq!((fallback_w, fallback_h), (baseline_w, baseline_h));
            assert_eq!(fallback_px, baseline_px);
        }

        // 5) Leaving the imported font restores byte-identical baseline pixels.
        theme.font.effective_family = None;
        theme.font.effective_file = None;
        theme.font.effective_index = 0;
        let (restored_px, _, _, _) = renderer.render_themed(&state, 1920.0, &theme, true);
        let (restored_hint_px, _, _) =
            renderer.render_text_hint_with_shadow("A", &theme, false);
        assert_eq!(restored_px, baseline_px);
        assert_eq!(restored_hint_px, baseline_hint_px);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn update_theme_font_compares_family_file_and_index() {
        let dir = test_temp_dir("cache-key");
        let a = dir.join("a.ttf");
        let b = dir.join("b.ttf");
        std::fs::write(&a, build_test_ttf("SameFamily", 360, 40, 220)).expect("write a");
        std::fs::write(&b, build_test_ttf("SameFamily", 920, 20, 880)).expect("write b");

        let mut renderer = PanelRenderer::with_scale(
            FontSource {
                path: a.to_string_lossy().into_owned(),
                index: 0,
                allow_weight_lookup: false,
            },
            1.0,
        )
        .expect("build renderer");

        renderer.update_theme_font(Some("SameFamily"), a.to_str(), 0);
        let a_width = renderer.text_width("A", 24.0);
        // Same (family, file, index) keeps cached glyphs.
        let cached_before = renderer.glyph_cache.borrow().len();
        assert!(cached_before > 0);
        renderer.update_theme_font(Some("SameFamily"), a.to_str(), 0);
        assert_eq!(renderer.glyph_cache.borrow().len(), cached_before);

        // Changing only file clears the cache and loads the new face.
        renderer.update_theme_font(Some("SameFamily"), b.to_str(), 0);
        assert_eq!(renderer.glyph_cache.borrow().len(), 0);
        let b_width = renderer.text_width("A", 24.0);
        assert!(b_width > a_width);

        // Changing only index clears the cache (invalid index -> fallback).
        renderer.update_theme_font(Some("SameFamily"), b.to_str(), 1);
        assert_eq!(renderer.glyph_cache.borrow().len(), 0);
        assert!(!renderer.has_theme_face());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn hostile_extreme_metrics_font_counts_as_missing_and_pixmaps_stay_bounded() {
        let dir = test_temp_dir("hostile-metrics");
        let base_path = dir.join("base.ttf");
        let hostile_path = dir.join("hostile.ttf");
        std::fs::write(&base_path, build_test_ttf("KeyTaoBaseFont", 500, 40, 420))
            .expect("write base");

        // Build hostile TTF with units_per_em=16, advance=65535 (~73,727 px at 18px).
        let mut head = vec![0u8; 54];
        head[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        head[12..16].copy_from_slice(&0x5F0F_3CF5u32.to_be_bytes());
        head[16..18].copy_from_slice(&0x000Bu16.to_be_bytes());
        head[18..20].copy_from_slice(&16u16.to_be_bytes());
        head[40..42].copy_from_slice(&12i16.to_be_bytes());
        head[42..44].copy_from_slice(&12i16.to_be_bytes());
        head[46..48].copy_from_slice(&8u16.to_be_bytes());
        head[48..50].copy_from_slice(&2i16.to_be_bytes());

        let mut hhea = vec![0u8; 36];
        hhea[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        hhea[4..6].copy_from_slice(&16i16.to_be_bytes());
        hhea[6..8].copy_from_slice(&(-4i16).to_be_bytes());
        hhea[10..12].copy_from_slice(&65535u16.to_be_bytes());
        hhea[34..36].copy_from_slice(&2u16.to_be_bytes());

        let mut hmtx = Vec::new();
        hmtx.extend_from_slice(&16u16.to_be_bytes());
        hmtx.extend_from_slice(&0i16.to_be_bytes());
        hmtx.extend_from_slice(&65535u16.to_be_bytes());
        hmtx.extend_from_slice(&0i16.to_be_bytes());

        let mut tables = build_test_ttf_tables("KeyTaoHostileMetrics", 65535, 0, 12);
        for (tag, data) in &mut tables {
            match &*tag {
                b"head" => *data = head.clone(),
                b"hhea" => *data = hhea.clone(),
                b"hmtx" => *data = hmtx.clone(),
                _ => {}
            }
        }
        let mut offset = (12 + tables.len() * 16) as u32;
        let mut offsets = Vec::with_capacity(tables.len());
        for (_, data) in &tables {
            offsets.push(offset);
            offset += ((data.len() + 3) & !3) as u32;
        }
        let mut hostile_bytes = Vec::with_capacity(offset as usize);
        write_sfnt_directory(&mut hostile_bytes, &tables, &offsets);
        for (_, data) in &tables {
            hostile_bytes.extend_from_slice(data);
            while hostile_bytes.len() % 4 != 0 {
                hostile_bytes.push(0);
            }
        }
        std::fs::write(&hostile_path, &hostile_bytes).expect("write hostile");

        let mut renderer = PanelRenderer::with_scale(
            FontSource {
                path: base_path.to_string_lossy().into_owned(),
                index: 0,
                allow_weight_lookup: false,
            },
            1.0,
        )
        .expect("build renderer");

        let mut theme = keytao_theme::ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.mode_hint.shadow = false;
        let mut state = ImeState::empty();
        state.preedit = "ab".into();
        state.candidates = vec![Candidate {
            text: "A".into(),
            comment: Some("ab".into()),
            ..Candidate::default()
        }];
        let (baseline_px, baseline_w, baseline_h, _) =
            renderer.render_themed(&state, 1920.0, &theme, true);
        let (baseline_hint_px, baseline_hint_w, baseline_hint_h) =
            renderer.render_text_hint_with_shadow("A", &theme, false);

        // With the hostile font active, its out-of-range glyph counts as missing and
        // falls back cleanly to the base face without panicking or blowing up pixmaps.
        theme.font.effective_family = Some("KeyTaoHostileMetrics".into());
        theme.font.effective_file = Some(hostile_path.to_string_lossy().into_owned());
        theme.font.effective_index = 0;
        let (px, w, h, _) = renderer.render_themed(&state, 1920.0, &theme, true);
        assert_eq!((w, h), (baseline_w, baseline_h));
        assert_eq!(px, baseline_px);
        let (hint_px, hint_w, hint_h) =
            renderer.render_text_hint_with_shadow("A", &theme, false);
        assert_eq!((hint_w, hint_h), (baseline_hint_w, baseline_hint_h));
        assert_eq!(hint_px, baseline_hint_px);

        // Even an absurdly long hint stays clamped to screen-sized pixmap bounds.
        let (_, long_w, long_h) =
            renderer.render_text_hint_with_shadow(&"A".repeat(400), &theme, false);
        assert!(long_w > 0 && long_w <= MAX_PIXMAP_WIDTH);
        assert!(long_h > 0 && long_h <= MAX_PIXMAP_HEIGHT);
        assert_eq!(
            clamp_pixmap_size(100_000.0, f32::NAN, 1920.0, 1080.0),
            (1920, 1)
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn imported_font_size_limit_matches_keytao_theme() {
        let limit = keytao_theme::font_resolution::metadata::MAX_FONT_FILE_BYTES;
        assert_eq!(limit, 100 * 1024 * 1024);
        assert!(!imported_font_size_allowed(0));
        assert!(imported_font_size_allowed(50 * 1024 * 1024));
        assert!(imported_font_size_allowed(limit));
        assert!(!imported_font_size_allowed(limit + 1));
    }

    #[test]
    fn failed_imported_font_retries_when_file_or_directory_changes_not_every_paint() {
        let dir = test_temp_dir("failed-retry");
        let base_path = dir.join("base.ttf");
        let target_path = dir.join("reimported.ttf");
        std::fs::write(&base_path, build_test_ttf("KeyTaoBaseFont", 360, 40, 220))
            .expect("write base");

        let mut renderer = PanelRenderer::with_scale(
            FontSource {
                path: base_path.to_string_lossy().into_owned(),
                index: 0,
                allow_weight_lookup: false,
            },
            1.0,
        )
        .expect("build renderer");
        let base_width = renderer.text_width("A", 24.0);

        // 1) Missing file fails and records a stamp; repeated unchanged paints do not retry.
        renderer.update_theme_font(Some("Reimported"), target_path.to_str(), 0);
        assert!(!renderer.has_theme_face());
        assert!(renderer.failed_import_stamp.is_some());
        let _ = renderer.text_width("A", 24.0);
        let cached = renderer.glyph_cache.borrow().len();
        assert!(cached > 0);
        renderer.update_theme_font(Some("Reimported"), target_path.to_str(), 0);
        assert_eq!(renderer.glyph_cache.borrow().len(), cached);

        // 2) Corrupt file written at the same path triggers a retry (still fails),
        // and subsequent unchanged paints again avoid retrying.
        std::fs::write(&target_path, b"corrupt font bytes").expect("write corrupt");
        renderer.update_theme_font(Some("Reimported"), target_path.to_str(), 0);
        assert!(!renderer.has_theme_face());
        assert!(renderer.failed_import_stamp.is_some());
        let _ = renderer.text_width("A", 24.0);
        let cached_after_corrupt = renderer.glyph_cache.borrow().len();
        renderer.update_theme_font(Some("Reimported"), target_path.to_str(), 0);
        assert_eq!(renderer.glyph_cache.borrow().len(), cached_after_corrupt);

        // 3) Good file written at the SAME path triggers a retry and succeeds.
        std::fs::write(&target_path, build_test_ttf("Reimported", 920, 20, 880))
            .expect("write good font");
        renderer.update_theme_font(Some("Reimported"), target_path.to_str(), 0);
        assert!(renderer.has_theme_face());
        assert!(renderer.failed_import_stamp.is_none());
        assert!(renderer.text_width("A", 24.0) > base_width);

        let _ = std::fs::remove_dir_all(&dir);
    }

    fn build_test_ttc_with_weights(faces: &[(&str, u16, i16, i16, u16)]) -> Vec<u8> {
        let table_sets: Vec<_> = faces
            .iter()
            .map(|&(family, advance, x_min, x_max, weight_class)| {
                let mut tables = build_test_ttf_tables(family, advance, x_min, x_max);
                for (tag, data) in &mut tables {
                    if tag == b"OS/2" {
                        data[4..6].copy_from_slice(&weight_class.to_be_bytes());
                    }
                }
                tables
            })
            .collect();
        let header_len = 12 + table_sets.len() * 4;
        let mut dir_offsets = Vec::with_capacity(table_sets.len());
        let mut cursor = header_len as u32;
        for tables in &table_sets {
            dir_offsets.push(cursor);
            cursor += (12 + tables.len() * 16) as u32;
        }
        let mut all_table_offsets = Vec::with_capacity(table_sets.len());
        for tables in &table_sets {
            let mut offsets = Vec::with_capacity(tables.len());
            for (_, data) in tables {
                offsets.push(cursor);
                cursor += ((data.len() + 3) & !3) as u32;
            }
            all_table_offsets.push(offsets);
        }
        let mut out = Vec::with_capacity(cursor as usize);
        out.extend_from_slice(b"ttcf");
        out.extend_from_slice(&1u16.to_be_bytes());
        out.extend_from_slice(&0u16.to_be_bytes());
        out.extend_from_slice(&(table_sets.len() as u32).to_be_bytes());
        for &dir_offset in &dir_offsets {
            out.extend_from_slice(&dir_offset.to_be_bytes());
        }
        for (tables, offsets) in table_sets.iter().zip(&all_table_offsets) {
            write_sfnt_directory(&mut out, tables, offsets);
        }
        for tables in &table_sets {
            for (_, data) in tables {
                out.extend_from_slice(data);
                while out.len() % 4 != 0 {
                    out.push(0);
                }
            }
        }
        out
    }

    #[test]
    fn font_weight_embolden_lazy_loading_and_imported_ttc_selection() {
        // Synthetic embolden rule: only when wanted >= 600 and found <= wanted - 150.
        assert!(!should_embolden(FontWeight::Light, 300));
        assert!(!should_embolden(FontWeight::Regular, 400));
        assert!(!should_embolden(FontWeight::Medium, 400));
        assert!(should_embolden(FontWeight::SemiBold, 400));
        assert!(!should_embolden(FontWeight::SemiBold, 500));
        assert!(!should_embolden(FontWeight::SemiBold, 700));
        assert!(should_embolden(FontWeight::Bold, 400));
        assert!(should_embolden(FontWeight::Bold, 500));
        assert!(!should_embolden(FontWeight::Bold, 600));
        assert!(!should_embolden(FontWeight::Bold, 700));
        assert_eq!(fc_weight_to_css(80), 400);
        assert_eq!(fc_weight_to_css(100), 500);
        assert_eq!(fc_weight_to_css(180), 600);
        assert_eq!(fc_weight_to_css(200), 700);

        let dir = test_temp_dir("weights");
        let ttc_path = dir.join("family-weights.ttc");
        std::fs::write(
            &ttc_path,
            build_test_ttc_with_weights(&[
                ("KeyTaoWeightFamily", 360, 40, 220, 400),
                ("KeyTaoWeightFamily", 920, 20, 880, 700),
            ]),
        )
        .expect("write weight ttc");

        let mut renderer = PanelRenderer::with_scale(
            FontSource {
                path: ttc_path.to_string_lossy().into_owned(),
                index: 0,
                allow_weight_lookup: false,
            },
            1.0,
        )
        .expect("build renderer");
        assert!(
            renderer.weight_faces.borrow().is_empty(),
            "weight faces must load lazily"
        );

        // Requesting Regular loads only Regular (400), not Bold (700).
        let mut theme = keytao_theme::ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.font.effective_family = Some("KeyTaoWeightFamily".into());
        theme.font.effective_file = Some(ttc_path.to_string_lossy().into_owned());
        theme.font.effective_index = 0;
        theme.font.weight = FontWeight::Regular;
        let mut state = ImeState::empty();
        state.candidates = vec![Candidate {
            text: "A".into(),
            ..Candidate::default()
        }];
        let (_, reg_w, _, _) = renderer.render_themed(&state, 1920.0, &theme, false);
        assert_eq!(renderer.weight_faces.borrow().len(), 1);
        assert!(renderer.weight_faces.borrow().contains_key(&400));

        // Requesting Bold from the same imported TTC selects the 700 face (wider)
        // and keeps Regular cached alongside it.
        theme.font.weight = FontWeight::Bold;
        let (_, bold_w, _, _) = renderer.render_themed(&state, 1920.0, &theme, false);
        assert!(bold_w > reg_w, "expected Bold face (700) to be selected from TTC");
        assert!(renderer.weight_faces.borrow().contains_key(&700));
        assert!(
            !renderer.weight_faces.borrow()[&700]
                .theme_face
                .as_ref()
                .unwrap()
                .embolden,
            "true Bold face must not be synthetically emboldened"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn page_arrows_scale_by_1_3_in_regular_weight_and_expand_button() {
        let Some(mut renderer) = load_font().and_then(|src| PanelRenderer::with_scale(src, 1.0))
        else {
            eprintln!("skipping arrow size test: no CJK font found");
            return;
        };
        let mut state = ImeState::empty();
        state.is_last_page = false;
        state.candidates = vec![Candidate {
            text: "你好".into(),
            ..Candidate::default()
        }];
        let mut theme = keytao_theme::ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.font.size = 24.0;
        theme.font.weight = FontWeight::Bold;
        theme.navigation.button_size = 20.0;
        let (_, _, _, areas) = renderer.render_themed(&state, 1920.0, &theme, false);
        let next = areas.next_page.expect("next page button");
        assert!(
            next.height >= (24.0_f32 * 1.3).ceil(),
            "expected nav button height >= ceil(size * 1.3), got {}",
            next.height
        );
        // Arrows must load Regular weight even when theme weight is Bold.
        assert!(renderer.weight_faces.borrow().contains_key(&400));
        assert!(renderer.weight_faces.borrow().contains_key(&700));
    }

    #[test]
    fn preedit_caret_mutes_only_its_glyph_without_moving_letters() {
        let Some(renderer) = load_font().and_then(|src| PanelRenderer::with_scale(src, 1.0)) else {
            eprintln!("skipping preedit caret test: no CJK font found");
            return;
        };
        let mut state = ImeState::empty();
        state.preedit = "nihk".into();
        state.cursor = 2;
        assert_eq!(preedit_with_caret(&state), ("ni|hk".into(), 2));
        state.cursor = 99;
        assert_eq!(preedit_with_caret(&state), ("nihk|".into(), 4));

        let foreground = RgbaColor {
            red: 74,
            green: 141,
            blue: 246,
            alpha: 255,
        };
        let caret_color = preedit_caret_color(foreground);
        for (text, caret_index) in [("|ab", 0), ("a||b", 1), ("a||b", 2), ("ab|", 2), ("中|文", 1)] {
            let mut original = Pixmap::new(200, 40).unwrap();
            original.fill(Color::from_rgba8(248, 250, 255, 255));
            let mut muted = original.clone();
            let mut mask = original.clone();
            renderer.draw_text_weighted(
                &mut original,
                text,
                4.0,
                30.0,
                bgra(foreground),
                24.0,
                FontWeight::Regular,
            );
            renderer.draw_text_with_caret(
                &mut muted,
                text,
                4.0,
                30.0,
                bgra(foreground),
                24.0,
                FontWeight::Regular,
                Some((caret_index, bgra(caret_color))),
            );
            let prefix: String = text.chars().take(caret_index).collect();
            renderer.draw_text_weighted(
                &mut mask,
                "|",
                4.0 + renderer.text_width_weighted(&prefix, 24.0, FontWeight::Regular),
                30.0,
                bgra(foreground),
                24.0,
                FontWeight::Regular,
            );
            let mut changed = 0usize;
            for ((orig_px, muted_px), mask_px) in original
                .data()
                .chunks_exact(4)
                .zip(muted.data().chunks_exact(4))
                .zip(mask.data().chunks_exact(4))
            {
                let bg = [248u8, 250, 255, 255];
                if orig_px != muted_px {
                    changed += 1;
                    assert_ne!(
                        mask_px, bg,
                        "caret mutated a pixel outside the caret glyph for {text:?}@{caret_index}"
                    );
                }
            }
            assert!(
                changed > 0,
                "expected muted caret pixels for {text:?}@{caret_index}"
            );
        }
    }

    #[test]
    fn pointer_hover_and_pressed_states_draw_feedback_and_redraw_only_on_change() {
        let mut pointer = PanelPointerState::default();
        assert!(!pointer.set_hover(None));
        assert!(pointer.set_hover(Some(PanelClick::Candidate(1))));
        assert!(!pointer.set_hover(Some(PanelClick::Candidate(1))));
        assert!(pointer.press(Some(PanelClick::Candidate(1))));
        assert_eq!(pointer.active_pressed(), Some(PanelClick::Candidate(1)));
        // Dragging away clears visual pressed without losing the pressed target.
        assert!(pointer.set_hover(Some(PanelClick::Candidate(0))));
        assert_eq!(pointer.active_pressed(), None);
        // Dragging back restores visual pressed.
        assert!(pointer.set_hover(Some(PanelClick::Candidate(1))));
        assert_eq!(pointer.active_pressed(), Some(PanelClick::Candidate(1)));
        // Release over same item confirms click.
        assert_eq!(
            pointer.release(Some(PanelClick::Candidate(1))),
            (Some(PanelClick::Candidate(1)), true)
        );
        // Leave when hovered triggers one redraw; second leave does not.
        assert!(pointer.leave());
        assert!(!pointer.leave());

        let Some(mut renderer) = load_font().and_then(|src| PanelRenderer::with_scale(src, 1.0))
        else {
            eprintln!("skipping hover/pressed render test: no CJK font found");
            return;
        };
        let mut state = ImeState::empty();
        state.is_last_page = false;
        state.candidates = vec![
            Candidate {
                text: "你好".into(),
                ..Candidate::default()
            },
            Candidate {
                text: "您好".into(),
                ..Candidate::default()
            },
        ];
        let mut theme = keytao_theme::ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.panel.background = RgbaColor {
            red: 20,
            green: 20,
            blue: 20,
            alpha: 255,
        };
        theme.candidate.hover_background = RgbaColor {
            red: 0,
            green: 200,
            blue: 0,
            alpha: 255,
        };
        theme.candidate.pressed_background = RgbaColor {
            red: 200,
            green: 0,
            blue: 0,
            alpha: 255,
        };
        theme.navigation.hover_background = RgbaColor {
            red: 0,
            green: 0,
            blue: 200,
            alpha: 255,
        };

        let (base_px, _, _, _) = renderer.render_themed_with_pointer(
            &state,
            1920.0,
            &theme,
            false,
            false,
            PanelPointerState::default(),
        );
        let (hover_px, _, _, _) = renderer.render_themed_with_pointer(
            &state,
            1920.0,
            &theme,
            false,
            false,
            PanelPointerState {
                hovered: Some(PanelClick::Candidate(1)),
                pressed: None,
            },
        );
        let (press_px, _, _, _) = renderer.render_themed_with_pointer(
            &state,
            1920.0,
            &theme,
            false,
            false,
            PanelPointerState {
                hovered: Some(PanelClick::Candidate(1)),
                pressed: Some(PanelClick::Candidate(1)),
            },
        );
        let (nav_hover_px, _, _, _) = renderer.render_themed_with_pointer(
            &state,
            1920.0,
            &theme,
            false,
            false,
            PanelPointerState {
                hovered: Some(PanelClick::NextPage),
                pressed: None,
            },
        );
        assert_ne!(hover_px, base_px);
        assert_ne!(press_px, hover_px);
        assert_ne!(nav_hover_px, base_px);
    }

    #[test]
    fn panel_pictures() {
        let Ok(out_dir) = std::env::var("KEYTAO_PANEL_SHOTS") else {
            return;
        };
        let out_dir = std::path::PathBuf::from(out_dir.trim());
        if out_dir.as_os_str().is_empty() {
            return;
        }
        std::fs::create_dir_all(&out_dir).expect("create KEYTAO_PANEL_SHOTS directory");

        let source = load_font().expect("CJK font required for panel_pictures");
        let scale = 2.0_f32;
        let mut renderer = PanelRenderer::with_scale(source, scale).expect("build PanelRenderer");

        let cand = |text: &str| Candidate {
            text: text.into(),
            ..Candidate::default()
        };
        let mut composing_ai = ImeState::empty();
        composing_ai.preedit = "nihk".into();
        composing_ai.cursor = 4;
        composing_ai.cloud_start = Some(4);
        composing_ai.is_last_page = false;
        composing_ai.candidates = vec![
            cand("你好"),
            cand("您好"),
            cand("你"),
            cand("尼"),
            cand("你好世界"),
            cand("你好朋友"),
        ];

        let mut composing_ai_focused = composing_ai.clone();
        composing_ai_focused.cloud_focused = true;
        composing_ai_focused.highlighted_candidate_index = 4;

        let mut composing_loading = ImeState::empty();
        composing_loading.preedit = "nihk".into();
        composing_loading.cursor = 4;
        composing_loading.prediction_loading = true;
        composing_loading.is_last_page = false;
        composing_loading.candidates = vec![cand("你好"), cand("您好"), cand("你"), cand("尼")];

        let mut loading_alone = ImeState::empty();
        loading_alone.prediction_loading = true;

        let mut suggestions = ImeState::empty();
        suggestions.prediction = true;
        suggestions.candidates = vec![cand("你好世界"), cand("你好朋友"), cand("最近怎么样")];

        let mut correction_diff = ImeState::empty();
        correction_diff.prediction = true;
        correction_diff.candidates = vec![Candidate {
            text: "我们明天去吃饭".into(),
            replace: Some("我门明天去吃反".into()),
            ..Candidate::default()
        }];

        let mut correction_word = ImeState::empty();
        correction_word.prediction = true;
        correction_word.candidates = vec![Candidate {
            text: "Document".into(),
            replace: Some("Documetn".into()),
            ..Candidate::default()
        }];

        let mut correction_tail = ImeState::empty();
        correction_tail.prediction = true;
        correction_tail.candidates = vec![Candidate {
            text: "格式".into(),
            replace: Some("格试".into()),
            replace_tail: Some("格试调整".into()),
            ..Candidate::default()
        }];

        let mut ai_wrap = ImeState::empty();
        ai_wrap.preedit = "nihk".into();
        ai_wrap.cursor = 4;
        ai_wrap.cloud_start = Some(2);
        ai_wrap.candidates = vec![
            cand("你好"),
            cand("您好"),
            cand("你好世界欢迎使用"),
            cand("你好朋友很高兴认识你"),
            cand("今天天气真不错啊"),
            cand("我们一起去吃晚饭吧"),
            cand("这个方案看起来很合理"),
        ];

        let mut plain = ImeState::empty();
        plain.preedit = "nihk".into();
        plain.cursor = 4;
        plain.is_last_page = false;
        plain.candidates = vec![cand("你好"), cand("您好"), cand("你"), cand("尼")];

        let scenes: [(&str, ImeState); 10] = [
            ("composing-ai", composing_ai),
            ("composing-ai-focused", composing_ai_focused),
            ("composing-loading", composing_loading),
            ("loading-alone", loading_alone),
            ("suggestions", suggestions),
            ("correction-diff", correction_diff),
            ("correction-word", correction_word),
            ("correction-tail", correction_tail),
            ("ai-wrap", ai_wrap),
            ("plain", plain),
        ];

        for (scheme, scheme_name) in [
            (keytao_theme::EffectiveColorScheme::Light, "light"),
            (keytao_theme::EffectiveColorScheme::Dark, "dark"),
        ] {
            let mut base_theme =
                keytao_theme::resolve_theme_from_paths_with_system_scheme(None, None, scheme);
            base_theme.ui.embedded_composition = false;
            for (orientation, orient_name) in [
                (PanelOrientation::Horizontal, "horizontal"),
                (PanelOrientation::Vertical, "vertical"),
            ] {
                let mut theme = base_theme.clone();
                theme.panel.orientation = orientation;
                for (scene_name, state) in &scenes {
                    let (mut pixels, width, height, _) =
                        renderer.render_themed(state, 1920.0 * scale, &theme, true);
                    assert!(
                        width > 0 && height > 0 && !pixels.is_empty(),
                        "empty render for {scene_name}-{orient_name}-{scheme_name}"
                    );
                    for px in pixels.chunks_exact_mut(4) {
                        px.swap(0, 2); // BGRA -> RGBA for tiny-skia Pixmap
                    }
                    let pixmap = Pixmap::from_vec(
                        pixels,
                        IntSize::from_wh(width, height).expect("valid pixmap size"),
                    )
                    .expect("wrap rendered buffer");
                    let path = out_dir.join(format!("{scene_name}-{orient_name}-{scheme_name}.png"));
                    pixmap.save_png(&path).expect("save panel picture PNG");
                }
            }
        }
    }
}
