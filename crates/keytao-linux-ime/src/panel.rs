//! Candidate panel renderer.
//!
//! Renders the shared keytao-theme model to a raw BGRA pixel buffer suitable
//! for both X11 XCB image upload and Wayland wl_shm.

use std::{
    borrow::Cow,
    cell::{RefCell, RefMut},
    collections::{hash_map::DefaultHasher, HashMap, HashSet},
    hash::{Hash, Hasher},
    path::Path as StdPath,
    process::Command,
    sync::mpsc::Receiver,
    thread,
    time::{Duration, Instant},
};

use freetype::{bitmap::PixelMode, face::LoadFlag, ffi, Face, Library};
use keytao_core::ImeState;
use keytao_theme::{
    ai_card, resolved_panel_shadow, scaled_candidate_panel, CandidatePanelInput, CommentPosition,
    FontWeight, PanelOrientation, PanelShadow, ResolvedImeTheme, RgbaColor, ThemeCandidate,
    ThemeResolver, UiCapabilities,
};
use tiny_skia::*;

#[allow(dead_code)]
#[path = "../../keytao-theme/src/ai_sparkle.rs"]
mod ai_sparkle;
use crate::panel_background::{
    correction_arrow_slot_width, draw_correction_arrow, draw_finished_rect, draw_nav_chevron,
    draw_rounded_rect, mode_hint_background_image, mode_hint_material, shadow_backdrop, Finish,
    PanelBackground,
};

use crate::panel_hit::{
    fit_candidate_widths, layout, PanelClick, PanelGeometry, PanelHitAreas, PanelRect,
};
use x11rb::{
    connection::Connection as _,
    properties::WmHints,
    protocol::{
        randr::ConnectionExt as _,
        xproto::{
            AtomEnum, ChangeWindowAttributesAux, ColormapAlloc, ConfigureWindowAux,
            ConnectionExt as _, CreateWindowAux, EventMask, ImageFormat, PropMode, Screen,
            VisualClass, WindowClass,
        },
    },
    rust_connection::RustConnection,
    wrapper::ConnectionExt as _,
};

const FONT_PROBE_SIZE: f32 = 22.0;
const COLOR_GLYPH_HEIGHT_FACTOR: f32 = 1.05;
const COLOR_GLYPH_WIDTH_FACTOR: f32 = 1.35;
const MAX_COLLECTION_FACES: isize = 32;
const MAX_CACHED_GLYPHS: usize = 512;
const MAX_TEXT_WIDTH_CACHE: usize = 256;
const MAX_GLYPH_EXTENT_FACTOR: f32 = 8.0;
pub(crate) const IDLE_CACHE_TRIM_DELAY: Duration = Duration::from_secs(5);

#[derive(Clone)]
struct NativeFrameCache {
    layout_sig: u64,
    base_pm: Pixmap,
    frame_pm: Pixmap,
    slot_visuals: Vec<(bool, bool, bool)>,
    slot_pad: f32,
}

#[derive(Clone)]
struct CompositeCache {
    shadow_sig: u64,
    total_w: u32,
    total_h: u32,
    native_ox: i32,
    native_oy: i32,
    shadow_rgba: Option<Vec<u8>>,
    bgra: Vec<u8>,
}

fn text_width_cache_key(text: &str, size_bits: u32, weight_css: u16) -> u64 {
    let mut hasher = DefaultHasher::new();
    text.hash(&mut hasher);
    size_bits.hash(&mut hasher);
    weight_css.hash(&mut hasher);
    hasher.finish()
}

fn copy_pixmap_rect(dst: &mut Pixmap, src: &Pixmap, x0: u32, y0: u32, x1: u32, y1: u32) {
    let w = dst.width();
    let h = dst.height();
    let x0 = x0.min(w);
    let y0 = y0.min(h);
    let x1 = x1.min(w);
    let y1 = y1.min(h);
    if x0 >= x1 || y0 >= y1 {
        return;
    }
    let stride = w as usize * 4;
    let row_bytes = (x1 - x0) as usize * 4;
    let dst_data = dst.data_mut();
    let src_data = src.data();
    for y in y0..y1 {
        let off = y as usize * stride + x0 as usize * 4;
        dst_data[off..off + row_bytes].copy_from_slice(&src_data[off..off + row_bytes]);
    }
}

/// Premultiplied SrcOver composite of `src_rgba` (at `(ox, oy)`) over optional
/// `shadow_rgba` directly into `dst_bgra` for canvas rect `[cx0..cx1, cy0..cy1]`.
#[allow(clippy::too_many_arguments)]
fn composite_rgba_over_shadow_to_bgra(
    dst_bgra: &mut [u8],
    shadow_rgba: Option<&[u8]>,
    total_w: u32,
    total_h: u32,
    src_rgba: &[u8],
    src_w: u32,
    src_h: u32,
    ox: i32,
    oy: i32,
    cx0: u32,
    cy0: u32,
    cx1: u32,
    cy1: u32,
) {
    let cx0 = cx0.min(total_w);
    let cy0 = cy0.min(total_h);
    let cx1 = cx1.min(total_w);
    let cy1 = cy1.min(total_h);
    for y in cy0..cy1 {
        let sy = y as i32 - oy;
        let row_dst = y as usize * total_w as usize * 4;
        for x in cx0..cx1 {
            let sx = x as i32 - ox;
            let dst_off = row_dst + x as usize * 4;
            let (dr, dg, db, da) = if let Some(sh) = shadow_rgba {
                (sh[dst_off], sh[dst_off + 1], sh[dst_off + 2], sh[dst_off + 3])
            } else {
                (0, 0, 0, 0)
            };
            let (r, g, b, a) =
                if sx >= 0 && sy >= 0 && (sx as u32) < src_w && (sy as u32) < src_h {
                    let src_off = (sy as usize * src_w as usize + sx as usize) * 4;
                    let sr = src_rgba[src_off];
                    let sg = src_rgba[src_off + 1];
                    let sb = src_rgba[src_off + 2];
                    let sa = src_rgba[src_off + 3];
                    if sa == 255 || da == 0 {
                        (sr, sg, sb, sa)
                    } else if sa == 0 {
                        (dr, dg, db, da)
                    } else {
                        let inv_a = 255u32 - sa as u32;
                        let blend = |s: u8, d: u8| -> u8 {
                            ((s as u32 + ((d as u32 * inv_a + 127) / 255)).min(255)) as u8
                        };
                        (
                            blend(sr, dr),
                            blend(sg, dg),
                            blend(sb, db),
                            blend(sa, da),
                        )
                    }
                } else {
                    (dr, dg, db, da)
                };
            dst_bgra[dst_off] = b;
            dst_bgra[dst_off + 1] = g;
            dst_bgra[dst_off + 2] = r;
            dst_bgra[dst_off + 3] = a;
        }
    }
}

fn union_dirty_rect(
    acc: Option<(u32, u32, u32, u32)>,
    rect: (u32, u32, u32, u32),
) -> Option<(u32, u32, u32, u32)> {
    let (x, y, w, h) = rect;
    if w == 0 || h == 0 {
        return acc;
    }
    Some(match acc {
        None => (x, y, w, h),
        Some((ax, ay, aw, ah)) => {
            let x0 = ax.min(x);
            let y0 = ay.min(y);
            let x1 = ax.saturating_add(aw).max(x.saturating_add(w));
            let y1 = ay.saturating_add(ah).max(y.saturating_add(h));
            (x0, y0, x1.saturating_sub(x0), y1.saturating_sub(y0))
        }
    })
}

fn rect_to_clamped_bounds(rect: PanelRect, pad: f32, max_w: u32, max_h: u32) -> (u32, u32, u32, u32) {
    let x0 = (rect.x - pad).floor().max(0.0) as u32;
    let y0 = (rect.y - pad).floor().max(0.0) as u32;
    let x1 = (rect.x + rect.width + pad).ceil().max(0.0) as u32;
    let y1 = (rect.y + rect.height + pad).ceil().max(0.0) as u32;
    (x0.min(max_w), y0.min(max_h), x1.min(max_w), y1.min(max_h))
}

fn hash_rgba(h: &mut DefaultHasher, c: RgbaColor) {
    c.red.hash(h);
    c.green.hash(h);
    c.blue.hash(h);
    c.alpha.hash(h);
}

fn hash_rect(h: &mut DefaultHasher, r: PanelRect) {
    r.x.to_bits().hash(h);
    r.y.to_bits().hash(h);
    r.width.to_bits().hash(h);
    r.height.to_bits().hash(h);
}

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
    "sans-serif:lang=zh-cn",
    "system-ui:lang=zh-cn",
    "ui-sans-serif:lang=zh-cn",
    "Sarasa Gothic SC:lang=zh-cn",
    "Source Han Sans SC:lang=zh-cn",
    "Noto Sans CJK SC:lang=zh-cn",
    "LXGW WenKai:lang=zh-cn",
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

fn embolden_strength_for_weight(wanted: FontWeight, found_css_weight: u16) -> f32 {
    ai_card::synthetic_bold_strength_with_medium(
        font_weight_css(wanted),
        found_css_weight,
        ai_card::FREETYPE_SYNTHETIC_MEDIUM_STRENGTH,
    )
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
        embolden_strength: embolden_strength_for_weight(wanted, found_weight),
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
        embolden_strength: embolden_strength_for_weight(wanted, found_weight),
    })
}

fn is_simplified_chinese_family(name: &str) -> bool {
    let trimmed = name.trim();
    trimmed.ends_with(" SC") || trimmed.ends_with("-SC")
}

fn load_font_source_with_samples(
    path: &str,
    preferred_index: Option<isize>,
    samples: &[char],
) -> Option<FontSource> {
    let library = Library::init().ok()?;
    let mut indices = Vec::new();
    let mut push_unique = |index: isize| {
        if index >= 0 && !indices.contains(&index) {
            indices.push(index);
        }
    };
    if let Some(index) = preferred_index {
        push_unique(index);
    } else {
        // When opening a CJK collection directly by path without fontconfig,
        // prefer the Simplified Chinese face by family name rather than a fixed
        // index (index 0 in NotoSansCJK-*.ttc is the Japanese face).
        for index in 0..MAX_COLLECTION_FACES {
            let Ok(face) = library.new_face(path, index) else {
                break;
            };
            if face
                .family_name()
                .as_deref()
                .is_some_and(is_simplified_chinese_family)
            {
                push_unique(index);
            }
        }
    }
    for index in 0..MAX_COLLECTION_FACES {
        push_unique(index);
    }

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
    let pattern = fontconfig_pattern(value, Some("zh-cn"), weight);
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

const DEFAULT_BOLD_PATHS: &[&str] = &[
    "/usr/share/fonts/noto-cjk/NotoSansCJK-Bold.ttc",
    "/usr/share/fonts/noto/NotoSansCJK-Bold.ttc",
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc",
    "/usr/share/fonts/truetype/noto/NotoSansCJKsc-Bold.otf",
];

const DEFAULT_REGULAR_PATHS: &[&str] = &[
    "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/truetype/noto/NotoSansCJKsc-Regular.otf",
    "/usr/share/fonts/wqy-zenhei/wqy-zenhei.ttc",
    "/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc",
];

fn load_bold_fallback_source(base_path: &str) -> Option<FontSource> {
    if base_path.contains("-Regular.") {
        let sibling = base_path.replacen("-Regular.", "-Bold.", 1);
        if sibling != base_path {
            if let Some(font) = load_font_source(&sibling, None) {
                return Some(font);
            }
        }
    }
    if DEFAULT_REGULAR_PATHS.contains(&base_path) {
        for path in DEFAULT_BOLD_PATHS {
            if let Some(font) = load_font_source(path, None) {
                return Some(font);
            }
        }
    }
    None
}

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

    if font_weight_css(weight) >= 600 {
        for p in DEFAULT_BOLD_PATHS {
            if let Some(font) = load_font_source(p, None) {
                return Some((font, None));
            }
        }
    }

    for p in DEFAULT_REGULAR_PATHS {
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
    crate::panel_scale::sanitize_scale(scale)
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
    embolden_strength: f32,
}

struct WeightFaces {
    theme_face: Option<LoadedFace>,
    default_face: Option<LoadedFace>,
}

pub struct PanelRenderer {
    base_source: FontSource,
    symbol_faces: Vec<Face>,
    background: PanelBackground,
    /// True once the candidate panel / mode hint has drawn using the current
    /// theme's background image, so hiding the voice bar keeps it cached as on `main`.
    background_loaded_by_panel: bool,
    /// True when the voice bar alone loaded a theme background image into
    /// `self.background`, so hiding the voice bar gives it back.
    background_loaded_by_voice: bool,
    weight_faces: RefCell<HashMap<u16, WeightFaces>>,
    glyph_cache: RefCell<HashMap<(char, u32, u16), Option<GlyphLayout>>>,
    ink_metrics_cache: RefCell<HashMap<(u32, u16), keytao_theme::text_metrics::InkMetrics>>,
    text_width_cache: RefCell<HashMap<u64, (String, u32, u16, f32)>>,
    native_frame_cache: Option<NativeFrameCache>,
    composite_cache: Option<CompositeCache>,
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
    pub box_rects: Vec<PanelRect>,
    /// Physical dirty sub-rectangle `(x, y, w, h)` in buffer coordinates when
    /// only candidate highlight/hover changed on an identical layout. `Some((0, 0, 0, 0))`
    /// indicates an unchanged frame; `None` indicates a full frame.
    pub dirty_rect: Option<(u32, u32, u32, u32)>,
}

pub struct RenderedVoiceBar {
    pub pixels: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub body_rect: PanelRect,
    pub buttons: Vec<(PanelRect, keytao_theme::voice_bar::VoiceBarButtonAction)>,
    pub shadow_inset: i32,
}

pub struct WaylandVoiceBar {
    pub pixels: Vec<u8>,
    pub raster_width: u32,
    pub width: u32,
    pub height: u32,
    pub logical_width: u32,
    pub logical_height: u32,
    pub buttons: Vec<(PanelRect, keytao_theme::voice_bar::VoiceBarButtonAction)>,
}

pub struct RenderedPanel {
    pub pixels: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub hit_areas: PanelHitAreas,
    pub box_rects: Vec<PanelRect>,
    pub shadow_inset: i32,
    pub native_offset_x: i32,
    /// Tight dirty rectangle `(x, y, w, h)` in pixel coordinates when an
    /// incremental repaint updated only changed candidate slots. `Some((0, 0, 0, 0))`
    /// means nothing changed; `None` means the entire buffer was repainted.
    pub dirty_rect: Option<(u32, u32, u32, u32)>,
}

impl RenderedPanel {
    fn empty() -> Self {
        Self {
            pixels: Vec::new(),
            width: 0,
            height: 0,
            hit_areas: PanelHitAreas::default(),
            box_rects: Vec::new(),
            shadow_inset: 0,
            native_offset_x: 0,
            dirty_rect: None,
        }
    }
}

struct CorrectionRun {
    text: String,
    style: ai_card::CorrectionStyle,
    strike: bool,
    baseline_up: f32,
    arrow_whole_word: Option<bool>,
}

struct CardOptionMeasure {
    natural_width: f32,
    natural_height: f32,
    label_width: f32,
    correction_lines: Option<Vec<Vec<CorrectionRun>>>,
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

    /// Re-evaluate hover and pressed after the panel moves beneath a resting
    /// pointer: any press whose target moved out from under the pointer is
    /// cleared so it cannot linger or resurrect later.
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn reposition(&mut self, next: Option<PanelClick>) -> bool {
        let before = self.visual_pair();
        self.hovered = next;
        if self.pressed.is_some() && self.pressed != next {
            self.pressed = None;
        }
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
    VoiceShow {
        owner: crate::voice::FieldId,
        frame: crate::voice::VoiceBarFrame,
        anchor: CursorAnchor,
    },
    VoiceButtonPress {
        button: u8,
        x: i16,
        y: i16,
    },
    VoiceButtonRelease {
        button: u8,
        x: i16,
        y: i16,
    },
    VoiceHide,
    Hide,
}

pub struct X11OverlayPanel {
    conn: std::sync::Arc<RustConnection>,
    root: u32,
    panel_win: u32,
    panel_pixmap: Option<(u32, u32, u32)>,
    last_geom: Option<(i32, i32, u32, u32)>,
    last_shape_rects: Vec<PanelRect>,
    gc: u32,
    depth: u8,
    visual: u32,
    colormap: u32,
    supports_alpha: bool,
    shape_opcode: Option<u8>,
    screen_width: i32,
    screen_height: i32,
    visible: bool,
    last_window_size: (u32, u32),
    last_inset: i32,
    last_native_offset_x: i32,
    last_prefer_above: bool,
    last_centered: bool,
    renderer: PanelRenderer,
    hit_areas: PanelHitAreas,
    pointer: PanelPointerState,
    card_entrance: CardEntrance,
    voice_win: Option<u32>,
    voice_win_shared: std::sync::Arc<std::sync::atomic::AtomicU32>,
    voice_gc: Option<u32>,
    voice_visible: bool,
    voice_owner: Option<crate::voice::FieldId>,
    voice_dictation: u64,
    voice_monitor_cache: crate::voice_wiring::VoiceMonitorCache,
    voice_buttons: Vec<(PanelRect, keytao_theme::voice_bar::VoiceBarButtonAction)>,
    voice_pressed: Option<keytao_theme::voice_bar::VoiceBarButtonAction>,
    voice_last_body_size: (f32, f32),
    voice_last_inset: i32,
    voice_last_offset_y: f32,
}

#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct CardEntrance {
    was_visible: bool,
    had_card: bool,
    started: Option<Instant>,
}

fn state_shows_card(state: &ImeState) -> bool {
    state.prediction_loading
        || (state.prediction && !state.candidates.is_empty())
        || state
            .cloud_start
            .is_some_and(|start| state.candidates.len() > start)
}

fn state_shows_native(state: &ImeState, include_preedit: bool) -> bool {
    !state.prediction
        && ((include_preedit && !state.preedit.is_empty())
            || state
                .cloud_start
                .map_or(!state.candidates.is_empty(), |start| {
                    !state.candidates.is_empty() && start > 0
                }))
}

/// Rule 14: post-commit inline corrections prefer appearing above the caret line
/// on X11 when there is room.
pub(crate) fn state_prefers_above_anchor(state: &ImeState) -> bool {
    if !state.prediction {
        return false;
    }
    let selected = state
        .candidates
        .get(state.highlighted_candidate_index)
        .filter(|candidate| candidate.replace.as_deref().is_some_and(|r| !r.is_empty()));
    let target = selected.or_else(|| state.candidates.first());
    target.is_some_and(|candidate| candidate.replace.as_deref().is_some_and(|r| !r.is_empty()))
}

impl CardEntrance {
    /// Start the 180 ms slide/fade entrance only when the AI card appears above
    /// a visible native panel (Rule 11). Linux offers this crate no cross-desktop
    /// reduced-motion preference.
    pub(crate) fn update(
        &mut self,
        state: &ImeState,
        visible: bool,
        include_preedit: bool,
        now: Instant,
    ) {
        let has_card = state_shows_card(state);
        let has_native = state_shows_native(state, include_preedit);
        if visible && has_card && has_native {
            if !self.had_card || !self.was_visible {
                self.started = Some(now);
            }
        } else {
            self.started = None;
        }
        self.was_visible = visible && (has_card || has_native);
        self.had_card = visible && has_card;
    }

    pub(crate) fn clear(&mut self) {
        self.was_visible = false;
        self.had_card = false;
        self.started = None;
    }

    pub(crate) fn sample(&mut self, scale: f32, now: Instant) -> Option<(f32, f32)> {
        let started = self.started?;
        match ai_card::entrance(now.saturating_duration_since(started), scale) {
            Some(values) => Some(values),
            None => {
                self.started = None;
                None
            }
        }
    }

    pub(crate) fn expire_if_finished(&mut self, now: Instant) {
        if !self.is_active_at(now) {
            self.started = None;
        }
    }

    pub(crate) fn is_active_at(&self, now: Instant) -> bool {
        self.started.is_some_and(|started| {
            ai_card::entrance(now.saturating_duration_since(started), 1.0).is_some()
        })
    }

    pub(crate) fn is_active(&self) -> bool {
        self.is_active_at(Instant::now())
    }
}

const X11_SHAPE_KIND_BOUNDING: u8 = 0;
const X11_SHAPE_KIND_INPUT: u8 = 2;

pub(crate) fn query_x11_shape_opcode<C: x11rb::connection::Connection>(conn: &C) -> Option<u8> {
    conn.query_extension(b"SHAPE")
        .ok()?
        .reply()
        .ok()
        .filter(|reply| reply.present)
        .map(|reply| reply.major_opcode)
}

fn encode_x11_shape_rectangles(
    opcode: u8,
    dest_kind: u8,
    window: u32,
    rects: &[PanelRect],
) -> Vec<u8> {
    // X11 SHAPE extension ShapeRectangles (minor opcode 1):
    // 16-byte header (4 u32 words) + 8 bytes (2 u32 words) per xproto::Rectangle.
    let count = rects.len().min((u16::MAX as usize - 4) / 2);
    let length_words = (4 + count * 2) as u16;
    let mut buf = Vec::with_capacity(length_words as usize * 4);
    buf.push(opcode);
    buf.push(1); // X_ShapeRectangles
    buf.extend_from_slice(&length_words.to_ne_bytes());
    buf.push(0); // ShapeSet
    buf.push(dest_kind);
    buf.push(0); // Unsorted
    buf.push(0); // pad
    buf.extend_from_slice(&window.to_ne_bytes());
    buf.extend_from_slice(&0_i16.to_ne_bytes()); // x_offset
    buf.extend_from_slice(&0_i16.to_ne_bytes()); // y_offset
    for rect in rects.iter().take(count) {
        let x = rect.x.floor().clamp(i16::MIN as f32, i16::MAX as f32) as i16;
        let y = rect.y.floor().clamp(i16::MIN as f32, i16::MAX as f32) as i16;
        let w = rect.width.ceil().clamp(0.0, u16::MAX as f32) as u16;
        let h = rect.height.ceil().clamp(0.0, u16::MAX as f32) as u16;
        buf.extend_from_slice(&x.to_ne_bytes());
        buf.extend_from_slice(&y.to_ne_bytes());
        buf.extend_from_slice(&w.to_ne_bytes());
        buf.extend_from_slice(&h.to_ne_bytes());
    }
    buf
}

fn send_x11_shape_rectangles<C: x11rb::connection::RequestConnection>(
    conn: &C,
    opcode: u8,
    dest_kind: u8,
    window: u32,
    rects: &[PanelRect],
) {
    let buf = encode_x11_shape_rectangles(opcode, dest_kind, window, rects);
    let slices = [std::io::IoSlice::new(&buf)];
    let _ = conn.send_request_without_reply(&slices, Vec::new());
}

pub(crate) fn apply_x11_panel_shape<C: x11rb::connection::RequestConnection>(
    conn: &C,
    shape_opcode: Option<u8>,
    window: u32,
    supports_alpha: bool,
    box_rects: &[PanelRect],
    full_size: (u32, u32),
) {
    let Some(opcode) = shape_opcode else {
        return;
    };
    send_x11_shape_rectangles(conn, opcode, X11_SHAPE_KIND_INPUT, window, box_rects);
    if !supports_alpha {
        if !box_rects.is_empty() {
            send_x11_shape_rectangles(conn, opcode, X11_SHAPE_KIND_BOUNDING, window, box_rects);
        } else if full_size.0 > 0 && full_size.1 > 0 {
            let full = [PanelRect {
                x: 0.0,
                y: 0.0,
                width: full_size.0 as f32,
                height: full_size.1 as f32,
            }];
            send_x11_shape_rectangles(conn, opcode, X11_SHAPE_KIND_BOUNDING, window, &full);
        }
    }
}

pub(crate) fn apply_x11_voice_shape_with(
    shape_opcode: Option<u8>,
    window: u32,
    supports_alpha: bool,
    button_rects: &[PanelRect],
    body_rect: PanelRect,
    mut send: impl FnMut(&[u8]),
) {
    let Some(opcode) = shape_opcode else {
        return;
    };
    // No input region outside interactive buttons: an empty slice makes the
    // entire voice bar click-through.
    let input_req = encode_x11_shape_rectangles(opcode, X11_SHAPE_KIND_INPUT, window, button_rects);
    send(&input_req);
    if !supports_alpha && body_rect.width > 0.0 && body_rect.height > 0.0 {
        let bound_req =
            encode_x11_shape_rectangles(opcode, X11_SHAPE_KIND_BOUNDING, window, &[body_rect]);
        send(&bound_req);
    }
}

pub(crate) fn apply_x11_voice_shape<C: x11rb::connection::RequestConnection>(
    conn: &C,
    shape_opcode: Option<u8>,
    window: u32,
    supports_alpha: bool,
    button_rects: &[PanelRect],
    body_rect: PanelRect,
) {
    apply_x11_voice_shape_with(
        shape_opcode,
        window,
        supports_alpha,
        button_rects,
        body_rect,
        |buf| {
            let slices = [std::io::IoSlice::new(buf)];
            let _ = conn.send_request_without_reply(&slices, Vec::new());
        },
    );
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn place_x11_voice_bar(
    caret_origin: (i32, i32),
    caret_height: i32,
    body_size: (f32, f32),
    shadow_inset: i32,
    offset_y_logical: f32,
    scale: f32,
    monitor: MonitorRect,
    screen_margin: i32,
) -> (i32, i32) {
    let margin = screen_margin.max(0) as f32;
    let work_w = (monitor.width as f32 - margin * 2.0).max(body_size.0.max(1.0));
    let work_h = (monitor.height as f32 - margin * 2.0).max(body_size.1.max(1.0));
    let work_area = keytao_theme::voice_bar::Rect::new(
        monitor.x as f32 + margin,
        monitor.y as f32 + margin,
        work_w,
        work_h,
    );
    let caret = keytao_theme::voice_bar::Rect::new(
        caret_origin.0 as f32,
        caret_origin.1 as f32,
        1.0,
        caret_height.max(1) as f32,
    );
    let pos = keytao_theme::voice_bar::place_voice_bar(
        caret,
        keytao_theme::voice_bar::Size {
            width: body_size.0,
            height: body_size.1,
        },
        work_area,
        scale,
    );
    let slide = (offset_y_logical * scale).round() as i32;
    (
        pos.x.round() as i32 - shadow_inset,
        pos.y.round() as i32 - shadow_inset + slide,
    )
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

/// Maximum vertical body height that keeps an X11 panel on the larger side of
/// the caret line inside `monitor` (including `screen_margin`) without clamping
/// back over the caret.
pub(crate) fn x11_available_panel_body_height(
    caret_top: i32,
    caret_bottom: i32,
    monitor: MonitorRect,
    caret_gap: i32,
    shadow_inset: i32,
    screen_margin: i32,
) -> f32 {
    let below_body =
        (monitor.y + monitor.height - screen_margin) - caret_bottom - caret_gap - shadow_inset;
    let above_body = caret_top - (monitor.y + screen_margin) - caret_gap - shadow_inset;
    below_body.max(above_body).max(64) as f32
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn x11_panel_position_with_options(
    caret_origin: (i32, i32),
    caret_height: i32,
    size: (u32, u32),
    inset: i32,
    native_offset_x: i32,
    prefer_above: bool,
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
    let below_y = caret_bottom + caret_gap - inset;
    let above_y = caret_top - caret_gap - size.1 as i32 + inset;
    let fits_below = below_y + size.1 as i32 <= mon_bottom;
    let fits_above = above_y >= min_y;
    let y = if prefer_above {
        if fits_above {
            above_y
        } else if fits_below || (mon_bottom - caret_bottom) >= (caret_top - min_y) {
            below_y
        } else {
            above_y
        }
    } else if fits_below {
        below_y
    } else if fits_above || (caret_top - min_y) > (mon_bottom - caret_bottom) {
        above_y
    } else {
        below_y
    };
    (
        (caret_origin.0 - inset - native_offset_x).clamp(min_x, max_x),
        y.clamp(min_y, max_y),
    )
}

#[cfg(test)]
pub(crate) fn x11_panel_position_for_caret(
    caret_origin: (i32, i32),
    caret_height: i32,
    size: (u32, u32),
    inset: i32,
    monitor: MonitorRect,
    margin: i32,
    caret_gap: i32,
) -> (i32, i32) {
    x11_panel_position_with_options(
        caret_origin,
        caret_height,
        size,
        inset,
        0,
        false,
        monitor,
        margin,
        caret_gap,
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
        let shape_opcode = query_x11_shape_opcode(&conn);

        Some(Self {
            conn: std::sync::Arc::new(conn),
            root,
            panel_win,
            panel_pixmap: None,
            last_geom: None,
            last_shape_rects: Vec::new(),
            gc,
            depth,
            visual,
            colormap,
            supports_alpha,
            shape_opcode,
            screen_width,
            screen_height,
            visible: false,
            last_window_size: (0, 0),
            last_inset: 0,
            last_native_offset_x: 0,
            last_prefer_above: false,
            last_centered: false,
            hit_areas: PanelHitAreas::default(),
            pointer: PanelPointerState::default(),
            card_entrance: CardEntrance::default(),
            renderer,
            voice_win: None,
            voice_win_shared: std::sync::Arc::new(std::sync::atomic::AtomicU32::new(0)),
            voice_gc: None,
            voice_visible: false,
            voice_owner: None,
            voice_dictation: 0,
            voice_monitor_cache: crate::voice_wiring::VoiceMonitorCache::default(),
            voice_buttons: Vec::new(),
            voice_pressed: None,
            voice_last_body_size: (0.0, 0.0),
            voice_last_inset: 0,
            voice_last_offset_y: 0.0,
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

    fn window_origin(
        &self,
        anchor: CursorAnchor,
        size: (u32, u32),
        inset: i32,
        native_offset_x: i32,
        prefer_above: bool,
        centered: bool,
    ) -> (i32, i32) {
        let monitor = self.monitor_for_anchor(anchor);
        let anchor_x = if centered {
            anchor.x - (size.0 as i32 - inset * 2) / 2
        } else {
            anchor.x
        };
        let caret_height = effective_caret_height(anchor.height, self.renderer.scale);
        x11_panel_position_with_options(
            (anchor_x, anchor.y),
            caret_height,
            size,
            inset,
            if centered { 0 } else { native_offset_x },
            prefer_above,
            monitor,
            self.renderer.screen_margin(),
            self.caret_gap(),
        )
    }

    fn free_panel_pixmap(&mut self) {
        if let Some((pixmap, _, _)) = self.panel_pixmap.take() {
            let _ = self.conn.change_window_attributes(
                self.panel_win,
                &ChangeWindowAttributesAux::new().background_pixel(0),
            );
            let _ = self.conn.free_pixmap(pixmap);
        }
        self.last_geom = None;
        self.last_shape_rects.clear();
    }

    /// Atomically present pixels via an off-screen `Pixmap` bound as
    /// `background_pixmap` before `configure_window` / `map_window`, avoiding
    /// the resize-then-put_image flash where X11 shows old pixels at the new size.
    #[allow(clippy::too_many_arguments)]
    fn present_panel_pixmap(
        &mut self,
        pixels: &[u8],
        w: u32,
        h: u32,
        x: i32,
        y: i32,
        box_rects: &[PanelRect],
        dirty_rect: Option<(u32, u32, u32, u32)>,
    ) {
        let geom = (x, y, w, h);
        let size_changed = self.panel_pixmap.map(|(_, pw, ph)| (pw, ph)) != Some((w, h));
        let unchanged_pixels = self.visible && !size_changed && dirty_rect == Some((0, 0, 0, 0));
        let geom_changed = self.last_geom != Some(geom);
        let shape_changed = size_changed || self.last_shape_rects != box_rects;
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
                .create_pixmap(self.depth, new_pm, self.panel_win, w as u16, h as u16)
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
            if let Some((dx, dy, dw, dh)) = dirty_rect.filter(|_| !size_changed && self.visible) {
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
                            self.depth,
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
                        self.depth,
                        pixels,
                    )
                    .ok();
            }
        }

        if size_changed || !self.visible {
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
            self.last_geom = Some(geom);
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
            self.last_shape_rects = box_rects.to_vec();
        }

        if !self.visible {
            self.conn.map_window(self.panel_win).ok();
            self.visible = true;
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

    pub fn trim_idle_caches(&mut self) {
        if !self.visible && !self.voice_visible {
            self.free_panel_pixmap();
            self.renderer.trim_idle_caches();
        }
    }

    pub fn show(&mut self, state: &ImeState, anchor: CursorAnchor) {
        let theme = self.renderer.theme_resolver.current_for_key_path();
        if !crate::engine::panel_has_composition(state, &theme.ui) {
            self.hide();
            return;
        }
        let monitor = self.monitor_for_anchor(anchor);
        let include_preedit = !theme.ui.effective_embedded_composition();
        let caret_height = effective_caret_height(anchor.height, self.renderer.scale);
        let shadow_inset = self.renderer.shadow_inset(&theme, theme.panel.shadow);
        let available_body_height = x11_available_panel_body_height(
            anchor.y,
            anchor.y + caret_height,
            monitor,
            self.caret_gap(),
            shadow_inset,
            self.renderer.screen_margin(),
        );
        let now = Instant::now();
        let entrance = if self.supports_alpha {
            self.card_entrance.update(state, true, include_preedit, now);
            self.card_entrance.sample(self.renderer.scale, now)
        } else {
            self.card_entrance.clear();
            None
        };
        let rendered = self.renderer.render_panel_in_bounds(
            state,
            monitor.width as f32,
            Some(available_body_height),
            &theme,
            include_preedit,
            true,
            false,
            self.pointer,
            entrance,
        );
        let RenderedPanel {
            pixels,
            width: w,
            height: h,
            hit_areas,
            box_rects,
            shadow_inset: inset,
            native_offset_x,
            dirty_rect,
        } = rendered;
        if w == 0 || h == 0 {
            self.hide();
            return;
        }
        let prefer_above = state_prefers_above_anchor(state);
        self.hit_areas = hit_areas;
        let (x, y) = x11_panel_position_with_options(
            (anchor.x, anchor.y),
            caret_height,
            (w, h),
            inset,
            native_offset_x,
            prefer_above,
            monitor,
            self.renderer.screen_margin(),
            self.caret_gap(),
        );
        self.last_window_size = (w, h);
        self.last_inset = inset;
        self.last_native_offset_x = native_offset_x;
        self.last_prefer_above = prefer_above;
        self.last_centered = false;
        self.present_panel_pixmap(&pixels, w, h, x, y, &box_rects, dirty_rect);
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

    pub fn reposition(&mut self, anchor: CursorAnchor) -> bool {
        if !self.visible || self.last_window_size.0 == 0 || self.last_window_size.1 == 0 {
            return false;
        }
        let (x, y) = self.window_origin(
            anchor,
            self.last_window_size,
            self.last_inset,
            self.last_native_offset_x,
            self.last_prefer_above,
            self.last_centered,
        );
        let geom = (x, y, self.last_window_size.0, self.last_window_size.1);
        if self.last_geom != Some(geom) {
            self.conn
                .configure_window(self.panel_win, &ConfigureWindowAux::new().x(x).y(y))
                .ok();
            self.last_geom = Some(geom);
            self.conn.flush().ok();
        }
        let new_hit = self
            .conn
            .query_pointer(self.panel_win)
            .ok()
            .and_then(|cookie| cookie.reply().ok())
            .filter(|reply| {
                reply.same_screen
                    && reply.win_x >= 0
                    && reply.win_y >= 0
                    && (reply.win_x as u32) < self.last_window_size.0
                    && (reply.win_y as u32) < self.last_window_size.1
            })
            .and_then(|reply| {
                self.hit_areas
                    .click_at(reply.win_x.into(), reply.win_y.into())
            });
        self.pointer.reposition(new_hit)
    }

    fn show_hint_pixels(&mut self, pixels: &[u8], w: u32, h: u32, anchor: CursorAnchor) {
        self.hit_areas = PanelHitAreas::default();
        self.pointer.clear();
        self.card_entrance.clear();
        let inset = self.renderer.hint_shadow_inset();
        let (x, y) = self.window_origin(anchor, (w, h), inset, 0, false, true);
        self.last_window_size = (w, h);
        self.last_inset = inset;
        self.last_native_offset_x = 0;
        self.last_prefer_above = false;
        self.last_centered = true;
        self.present_panel_pixmap(pixels, w, h, x, y, &[], None);
    }

    pub fn hide(&mut self) {
        self.hit_areas = PanelHitAreas::default();
        self.pointer.clear();
        self.card_entrance.clear();
        self.last_window_size = (0, 0);
        if self.visible {
            self.conn.unmap_window(self.panel_win).ok();
            self.free_panel_pixmap();
            self.conn.flush().ok();
            self.visible = false;
        }
    }

    fn ensure_voice_window(&mut self) -> Option<(u32, u32)> {
        if let (Some(win), Some(gc)) = (self.voice_win, self.voice_gc) {
            return Some((win, gc));
        }
        let win = self.conn.generate_id().ok()?;
        self.conn
            .create_window(
                self.depth,
                win,
                self.root,
                0,
                0,
                160,
                38,
                0,
                WindowClass::INPUT_OUTPUT,
                self.visual,
                &CreateWindowAux::new()
                    .override_redirect(1)
                    .background_pixel(0)
                    .border_pixel(0)
                    .colormap(self.colormap)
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
        self.voice_win_shared
            .store(win, std::sync::atomic::Ordering::Release);
        Some((win, gc))
    }

    fn voice_origin(&mut self, anchor: CursorAnchor) -> (i32, i32) {
        let conn = std::sync::Arc::clone(&self.conn);
        let root = self.root;
        let fallback = (self.screen_width, self.screen_height);
        let cached = self.voice_monitor_cache.get_or_query(
            (anchor.x, anchor.y),
            self.voice_visible,
            || {
                let m = x11_monitor_rect_for_point(
                    conn.as_ref(),
                    root,
                    (anchor.x, anchor.y),
                    fallback,
                );
                crate::voice_wiring::CachedMonitorRect {
                    x: m.x,
                    y: m.y,
                    width: m.width,
                    height: m.height,
                }
            },
        );
        let monitor = MonitorRect {
            x: cached.x,
            y: cached.y,
            width: cached.width,
            height: cached.height,
        };
        let caret_h = effective_caret_height(anchor.height, self.renderer.scale);
        place_x11_voice_bar(
            (anchor.x, anchor.y),
            caret_h,
            self.voice_last_body_size,
            self.voice_last_inset,
            self.voice_last_offset_y,
            self.renderer.scale,
            monitor,
            self.renderer.screen_margin(),
        )
    }

    pub fn show_voice(
        &mut self,
        owner: crate::voice::FieldId,
        frame: &crate::voice::VoiceBarFrame,
        anchor: CursorAnchor,
    ) {
        let rendered = self.renderer.render_voice_bar(frame);
        if rendered.width == 0 || rendered.height == 0 || rendered.pixels.is_empty() {
            self.hide_voice();
            return;
        }
        let Some((win, gc)) = self.ensure_voice_window() else {
            return;
        };
        self.voice_owner = Some(owner);
        self.voice_dictation = frame.dictation;
        self.voice_last_body_size = (rendered.body_rect.width, rendered.body_rect.height);
        self.voice_last_inset = rendered.shadow_inset;
        self.voice_last_offset_y = frame.offset_y;
        self.voice_buttons = rendered.buttons;
        let button_rects: Vec<PanelRect> = self.voice_buttons.iter().map(|(r, _)| *r).collect();
        let (x, y) = self.voice_origin(anchor);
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
                self.depth,
                &rendered.pixels,
            )
            .ok();
        self.conn.flush().ok();
    }

    pub fn reposition_voice(&mut self, anchor: CursorAnchor) {
        if !self.voice_visible {
            return;
        }
        let Some(win) = self.voice_win else {
            return;
        };
        let (x, y) = self.voice_origin(anchor);
        self.conn
            .configure_window(win, &ConfigureWindowAux::new().x(x).y(y))
            .ok();
        self.conn.flush().ok();
    }

    pub fn voice_button_at(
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

    pub fn hide_voice(&mut self) {
        self.voice_buttons.clear();
        self.voice_pressed = None;
        self.voice_owner = None;
        self.voice_dictation = 0;
        self.voice_monitor_cache.invalidate();
        if self.voice_visible {
            if let Some(win) = self.voice_win {
                self.conn.unmap_window(win).ok();
                self.conn.flush().ok();
            }
            self.voice_visible = false;
        }
        if !self.visible {
            self.renderer.release_voice_background();
        }
    }
}

impl Drop for X11OverlayPanel {
    fn drop(&mut self) {
        self.free_panel_pixmap();
        if let Some(win) = self.voice_win {
            self.conn.destroy_window(win).ok();
        }
        if let Some(gc) = self.voice_gc {
            self.conn.free_gc(gc).ok();
        }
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
            let panel_win = panel.panel_win;
            let voice_win_shared = panel.voice_win_shared.clone();
            thread::spawn(move || {
                while let Ok(event) = conn.wait_for_event() {
                    let voice_win = voice_win_shared.load(std::sync::atomic::Ordering::Acquire);
                    match event {
                        x11rb::protocol::Event::DestroyNotify(ev) if ev.window == panel_win => {
                            break;
                        }
                        x11rb::protocol::Event::MotionNotify(event)
                            if event.event == panel_win =>
                        {
                            let Some(tx) = tx.upgrade() else { break };
                            let _ = tx.send(OverlayPanelMessage::PointerMotion {
                                x: event.event_x,
                                y: event.event_y,
                            });
                        }
                        x11rb::protocol::Event::LeaveNotify(event)
                            if event.event == panel_win =>
                        {
                            let Some(tx) = tx.upgrade() else { break };
                            let _ = tx.send(OverlayPanelMessage::PointerLeave);
                        }
                        x11rb::protocol::Event::ButtonPress(event)
                            if voice_win != 0 && event.event == voice_win =>
                        {
                            let Some(tx) = tx.upgrade() else { break };
                            let _ = tx.send(OverlayPanelMessage::VoiceButtonPress {
                                button: event.detail,
                                x: event.event_x,
                                y: event.event_y,
                            });
                        }
                        x11rb::protocol::Event::ButtonRelease(event)
                            if voice_win != 0 && event.event == voice_win =>
                        {
                            let Some(tx) = tx.upgrade() else { break };
                            let _ = tx.send(OverlayPanelMessage::VoiceButtonRelease {
                                button: event.detail,
                                x: event.event_x,
                                y: event.event_y,
                            });
                        }
                        x11rb::protocol::Event::ButtonPress(event)
                            if event.event == panel_win =>
                        {
                            let Some(tx) = tx.upgrade() else { break };
                            let _ = tx.send(OverlayPanelMessage::ButtonPress {
                                button: event.detail,
                                x: event.event_x,
                                y: event.event_y,
                            });
                        }
                        x11rb::protocol::Event::ButtonRelease(event)
                            if event.event == panel_win =>
                        {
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
        let mut idle_trim_until: Option<Instant> = None;
        let mut composition: Option<(
            ImeState,
            crate::engine::ImeSession,
            crate::engine::WordMenuSlot,
            CursorAnchor,
        )> = None;
        loop {
            let animating = panel
                .as_ref()
                .is_some_and(|panel| panel.card_entrance.is_active());
            let mut timeout = match (mode_hint_until, animating) {
                (Some(deadline), true) => {
                    let now = Instant::now();
                    if now >= deadline {
                        if let Some(panel) = panel.as_mut() {
                            if let Some((state, _, _, anchor)) = composition.as_ref() {
                                panel.show(state, *anchor);
                            } else {
                                panel.hide();
                                idle_trim_until = Some(Instant::now() + IDLE_CACHE_TRIM_DELAY);
                            }
                        }
                        mode_hint_until = None;
                        continue;
                    }
                    Some(
                        deadline
                            .saturating_duration_since(now)
                            .min(Duration::from_millis(16)),
                    )
                }
                (Some(deadline), false) => {
                    let now = Instant::now();
                    if now >= deadline {
                        if let Some(panel) = panel.as_mut() {
                            if let Some((state, _, _, anchor)) = composition.as_ref() {
                                panel.show(state, *anchor);
                            } else {
                                panel.hide();
                                idle_trim_until = Some(Instant::now() + IDLE_CACHE_TRIM_DELAY);
                            }
                        }
                        mode_hint_until = None;
                        continue;
                    }
                    Some(deadline.saturating_duration_since(now))
                }
                (None, true) => Some(Duration::from_millis(16)),
                (None, false) => None,
            };
            if let Some(trim_deadline) = idle_trim_until {
                let now = Instant::now();
                if now >= trim_deadline {
                    idle_trim_until = None;
                    if let Some(panel) = panel.as_mut() {
                        panel.trim_idle_caches();
                    }
                    continue;
                }
                let rem = trim_deadline.saturating_duration_since(now);
                timeout = Some(timeout.map_or(rem, |t| t.min(rem)));
            }
            let msg = match timeout {
                Some(wait) => match rx.recv_timeout(wait) {
                    Ok(msg) => Some(msg),
                    Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                        if animating {
                            if let (Some(panel), Some((state, _, slot, anchor))) =
                                (panel.as_mut(), composition.as_ref())
                            {
                                let menu_display = slot
                                    .lock()
                                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                                    .as_ref()
                                    .map(|active| active.display());
                                panel.show(menu_display.as_ref().unwrap_or(state), *anchor);
                            }
                        }
                        continue;
                    }
                    Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => None,
                },
                None => rx.recv().ok(),
            };
            let Some(msg) = msg else {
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
                        | OverlayPanelMessage::VoiceShow { .. }
                        | OverlayPanelMessage::VoiceButtonPress { .. }
                        | OverlayPanelMessage::VoiceButtonRelease { .. }
                        | OverlayPanelMessage::VoiceHide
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
                        // Rule 8: take menu under lock and release lock BEFORE
                        // calling librime (`choose`/`capture`) or X11 (`panel.show`).
                        let existing_menu = slot
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .take();
                        let hit = panel.hit_areas.click_at(x.into(), y.into());
                        if let Some(active) = existing_menu {
                            panel.pointer.clear();
                            if let (1, Some(crate::panel_hit::PanelClick::Candidate(index))) =
                                (button, hit)
                            {
                                active.choose(index);
                            }
                            let latest = session.peek_state();
                            if latest.preedit.is_empty()
                                && latest.candidates.is_empty()
                                && !latest.prediction_loading
                            {
                                panel.hide();
                                composition = None;
                            } else {
                                panel.show(&latest, *anchor);
                            }
                        } else if let (3, Some(crate::panel_hit::PanelClick::Candidate(index))) =
                            (button, hit)
                        {
                            panel.pointer.clear();
                            if let Some(active) = state.candidates.get(index).and_then(|word| {
                                crate::engine::WordMenu::capture(session, index, &word.text)
                            }) {
                                panel.show(&active.display(), *anchor);
                                *slot
                                    .lock()
                                    .unwrap_or_else(std::sync::PoisonError::into_inner) =
                                    Some(active);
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
                        idle_trim_until = None;
                        panel.show(&state, anchor);
                        composition = Some((state, session, menu, anchor));
                    }
                    OverlayPanelMessage::Move { anchor } => {
                        if let Some((_, _, _, stored_anchor)) = composition.as_mut() {
                            *stored_anchor = anchor;
                        }
                        panel.reposition_voice(anchor);
                        if panel.reposition(anchor) {
                            if let Some((state, _, slot, _)) = composition.as_ref() {
                                let menu_display = slot
                                    .lock()
                                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                                    .as_ref()
                                    .map(|active| active.display());
                                panel.show(menu_display.as_ref().unwrap_or(state), anchor);
                            }
                        }
                    }
                    OverlayPanelMessage::VoiceShow {
                        owner,
                        frame,
                        anchor,
                    } => {
                        panel.show_voice(owner, &frame, anchor);
                    }
                    OverlayPanelMessage::VoiceButtonPress { button, x, y } => {
                        if button == 1 {
                            panel.voice_pressed = panel.voice_button_at(x, y);
                        }
                    }
                    OverlayPanelMessage::VoiceButtonRelease { button, x, y } => {
                        if button == 1 {
                            let hit = panel.voice_button_at(x, y);
                            if let (Some(pressed), Some(released)) = (panel.voice_pressed.take(), hit)
                            {
                                if pressed == released {
                                    crate::voice::launch_button_action(released);
                                    if let Some(owner) = panel.voice_owner {
                                        crate::voice::global()
                                            .dismiss_error(owner, panel.voice_dictation);
                                    }
                                    panel.hide_voice();
                                }
                            }
                        }
                    }
                    OverlayPanelMessage::VoiceHide => {
                        panel.hide_voice();
                    }
                    OverlayPanelMessage::ModeHint { ascii_mode, anchor } => {
                        idle_trim_until = None;
                        composition = None;
                        mode_hint_until = panel.show_mode_hint(ascii_mode, anchor);
                    }
                    OverlayPanelMessage::SwitchHint { text, anchor } => {
                        idle_trim_until = None;
                        panel.show_deployment_hint(&text, anchor);
                        mode_hint_until = Some(Instant::now() + panel.renderer.mode_hint_duration());
                    }
                    OverlayPanelMessage::DeploymentHint { text, anchor } => {
                        idle_trim_until = None;
                        mode_hint_until = None;
                        composition = None;
                        panel.show_deployment_hint(text, anchor);
                    }
                    OverlayPanelMessage::Hide => {
                        mode_hint_until = None;
                        composition = None;
                        panel.hide();
                        idle_trim_until = Some(Instant::now() + IDLE_CACHE_TRIM_DELAY);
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
            background_loaded_by_panel: false,
            background_loaded_by_voice: false,
            weight_faces: RefCell::default(),
            glyph_cache: RefCell::default(),
            ink_metrics_cache: RefCell::default(),
            text_width_cache: RefCell::default(),
            native_frame_cache: None,
            composite_cache: None,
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
        self.theme_resolver.current_for_key_path().ui.hide_candidate_panel
    }

    pub fn candidate_panel_layout(&self) -> keytao_core::key_policy::CandidatePanelLayout {
        crate::engine::candidate_panel_layout(&self.theme_resolver.current_for_key_path())
    }

    pub fn screen_margin(&self) -> i32 {
        self.s(self.theme_resolver.current_for_key_path().panel.screen_margin)
            .ceil() as i32
    }

    pub(crate) fn scale(&self) -> f32 {
        self.scale
    }

    pub(crate) fn fallback_line_height(&self) -> i32 {
        let font_size = self.theme_resolver.current_for_key_path().font.size;
        ((font_size * 1.4).max(20.0) * self.scale).round().max(1.0) as i32
    }

    pub(crate) fn panel_shadow_inset(&self) -> i32 {
        let theme = self.theme_resolver.current_for_key_path();
        self.shadow_inset(&theme, theme.panel.shadow)
    }

    pub fn hint_shadow_inset(&self) -> i32 {
        let theme = self.theme_resolver.current_for_key_path();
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
    #[cfg(test)]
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
        self.render_wayland_with_entrance(
            state,
            ascii_mode,
            scale,
            screen_width,
            text_hint,
            theme,
            pointer,
            None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn render_wayland_with_entrance(
        &mut self,
        state: Option<&ImeState>,
        ascii_mode: bool,
        scale: f32,
        screen_width: f32,
        text_hint: Option<&str>,
        theme: &keytao_theme::ResolvedImeTheme,
        pointer: PanelPointerState,
        card_entrance: Option<(f32, f32)>,
    ) -> WaylandPanel {
        let scale = crate::panel_scale::sanitize_scale(scale);
        if self.scale != scale {
            self.scale = scale;
            self.glyph_cache.get_mut().clear();
            self.ink_metrics_cache.get_mut().clear();
            self.text_width_cache.get_mut().clear();
            self.native_frame_cache = None;
            self.composite_cache = None;
        }
        // Wayland input-panel / input-popup surfaces have no window-geometry
        // offset protocol: compositors anchor surface (0, 0) directly to the
        // text-input cursor rectangle. Exterior shadow padding would shift the
        // visible panel 24 logical px away from the caret on every side.
        let (pixels, width, height, mut hit_areas, mut box_rects, dirty_rect) = if let Some(text) = text_hint {
            let (pixels, width, height) = self.render_text_hint_with_shadow(text, theme, false);
            (pixels, width, height, PanelHitAreas::default(), Vec::new(), None)
        } else if let Some(state) = state {
            let rendered = self.render_panel(
                state,
                screen_width * scale,
                theme,
                !theme.ui.effective_embedded_composition(),
                false,
                true,
                pointer,
                card_entrance,
            );
            (
                rendered.pixels,
                rendered.width,
                rendered.height,
                rendered.hit_areas,
                rendered.box_rects,
                rendered.dirty_rect,
            )
        } else {
            let model = theme.mode_hint_model(ascii_mode);
            let (pixels, width, height) =
                self.render_text_hint_with_shadow(&model.text, theme, false);
            (pixels, width, height, PanelHitAreas::default(), Vec::new(), None)
        };
        if width == 0 || height == 0 || pixels.is_empty() {
            return WaylandPanel {
                pixels: Vec::new(),
                raster_width: 0,
                width: 0,
                height: 0,
                logical_width: 0,
                logical_height: 0,
                hit_areas: PanelHitAreas::default(),
                box_rects: Vec::new(),
                dirty_rect: None,
            };
        }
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
            .chain(box_rects.iter_mut())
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
            box_rects,
            dirty_rect,
        }
    }

    /// Release glyph bitmaps, text measurement caches, decoded theme background,
    /// and incremental frame/composite buffers after the panel stays hidden.
    /// Keeps the FreeType library and base font source so the next key stays fast.
    pub fn trim_idle_caches(&mut self) {
        {
            let mut glyphs = self.glyph_cache.borrow_mut();
            glyphs.clear();
            glyphs.shrink_to_fit();
        }
        {
            let mut ink = self.ink_metrics_cache.borrow_mut();
            ink.clear();
            ink.shrink_to_fit();
        }
        {
            let mut widths = self.text_width_cache.borrow_mut();
            widths.clear();
            widths.shrink_to_fit();
        }
        self.native_frame_cache = None;
        self.composite_cache = None;
        self.background.clear();
        self.background_loaded_by_panel = false;
        self.background_loaded_by_voice = false;
        #[cfg(target_env = "gnu")]
        unsafe {
            libc::malloc_trim(0);
        }
    }

    fn note_panel_background_use(&mut self, image_id: Option<&str>) {
        if image_id.is_some() {
            self.background_loaded_by_panel = true;
            self.background_loaded_by_voice = false;
        } else {
            self.background_loaded_by_panel = false;
            self.background_loaded_by_voice = false;
        }
    }

    /// Release any cached decoded background-image `Pixmap` ONLY when the voice
    /// bar alone loaded it. Hiding the candidate panel during normal typing
    /// keeps the decoded picture cached as on `main`.
    pub fn release_voice_background(&mut self) {
        if self.background_loaded_by_voice && !self.background_loaded_by_panel {
            self.background = PanelBackground::default();
            self.background_loaded_by_voice = false;
        }
    }

    /// Render the floating voice bar to a BGRA buffer for X11/XIM/X11OverlayPanel
    /// (includes the panel's normal Gaussian shadow when `supports_alpha`).
    pub fn render_voice_bar(&mut self, frame: &crate::voice::VoiceBarFrame) -> RenderedVoiceBar {
        let theme = self.theme_resolver.current_for_key_path();
        self.render_voice_bar_themed(frame, &theme, true)
    }

    fn render_voice_bar_themed(
        &mut self,
        frame: &crate::voice::VoiceBarFrame,
        theme: &ResolvedImeTheme,
        allow_shadow: bool,
    ) -> RenderedVoiceBar {
        self.update_theme_font_with_weight(
            theme.font.effective_family.as_deref(),
            theme.font.effective_file.as_deref(),
            theme.font.effective_index,
            theme.font.weight,
        );
        let mut bg = std::mem::take(&mut self.background);
        let painted = crate::voice_painter::paint_voice_bar(
            frame,
            theme,
            self.scale,
            self.supports_alpha,
            allow_shadow,
            &mut bg,
            self,
        );
        self.background = bg;
        if theme.panel.background_image.is_some() {
            if !self.background_loaded_by_panel {
                self.background_loaded_by_voice = true;
            }
        } else {
            self.background_loaded_by_panel = false;
            self.background_loaded_by_voice = false;
        }
        let Some(painted) = painted else {
            return RenderedVoiceBar {
                pixels: Vec::new(),
                width: 0,
                height: 0,
                body_rect: PanelRect {
                    x: 0.0,
                    y: 0.0,
                    width: 0.0,
                    height: 0.0,
                },
                buttons: Vec::new(),
                shadow_inset: 0,
            };
        };
        let bgra = painted.into_bgra();
        RenderedVoiceBar {
            pixels: bgra.pixels,
            width: bgra.width,
            height: bgra.height,
            body_rect: PanelRect {
                x: bgra.body_rect.x,
                y: bgra.body_rect.y,
                width: bgra.body_rect.width,
                height: bgra.body_rect.height,
            },
            buttons: bgra
                .buttons
                .into_iter()
                .map(|(r, action)| {
                    (
                        PanelRect {
                            x: r.x,
                            y: r.y,
                            width: r.width,
                            height: r.height,
                        },
                        action,
                    )
                })
                .collect(),
            shadow_inset: bgra.shadow_inset,
        }
    }

    /// Render the floating voice bar to a Wayland SHM BGRA buffer, scaling
    /// button hit rectangles into surface-local logical coordinates.
    pub fn render_wayland_voice_bar(
        &mut self,
        frame: &crate::voice::VoiceBarFrame,
        scale: f32,
        theme: &ResolvedImeTheme,
    ) -> WaylandVoiceBar {
        let scale = crate::panel_scale::sanitize_scale(scale);
        if self.scale != scale {
            self.scale = scale;
            self.glyph_cache.get_mut().clear();
            self.ink_metrics_cache.get_mut().clear();
            self.text_width_cache.get_mut().clear();
            self.native_frame_cache = None;
            self.composite_cache = None;
        }
        // Wayland input-popup / input-panel surfaces anchor (0, 0) directly to
        // the text-input caret without window-geometry offsets, matching
        // `render_wayland_with_entrance`.
        let rendered = self.render_voice_bar_themed(frame, theme, false);
        if rendered.width == 0 || rendered.height == 0 || rendered.pixels.is_empty() {
            return WaylandVoiceBar {
                pixels: Vec::new(),
                raster_width: 0,
                width: 0,
                height: 0,
                logical_width: 0,
                logical_height: 0,
                buttons: Vec::new(),
            };
        }
        let logical_width = (rendered.width as f64 / scale as f64).ceil().max(1.0) as u32;
        let logical_height = (rendered.height as f64 / scale as f64).ceil().max(1.0) as u32;
        let buffer_width = crate::panel_scale::logical_to_physical(logical_width, scale);
        let buffer_height = crate::panel_scale::logical_to_physical(logical_height, scale);
        let x_scale = logical_width as f32 / buffer_width as f32;
        let y_scale = logical_height as f32 / buffer_height as f32;
        let buttons = rendered
            .buttons
            .into_iter()
            .map(|(mut r, action)| {
                r.x *= x_scale;
                r.y *= y_scale;
                r.width *= x_scale;
                r.height *= y_scale;
                (r, action)
            })
            .collect();
        WaylandVoiceBar {
            pixels: rendered.pixels,
            raster_width: rendered.width,
            width: buffer_width,
            height: buffer_height,
            logical_width,
            logical_height,
            buttons,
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
        let rendered = self.render_panel_with_pointer(
            state,
            screen_width,
            None,
            PanelPointerState::default(),
            None,
        );
        (rendered.pixels, rendered.width, rendered.height, rendered.hit_areas)
    }

    pub fn render_panel_with_pointer(
        &mut self,
        state: &ImeState,
        screen_width: f32,
        available_body_height: Option<f32>,
        pointer: PanelPointerState,
        card_entrance: Option<(f32, f32)>,
    ) -> RenderedPanel {
        let theme = self.theme_resolver.current_for_key_path();
        self.render_panel_in_bounds(
            state,
            screen_width,
            available_body_height,
            &theme,
            true,
            true,
            false,
            pointer,
            card_entrance,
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

    #[cfg(test)]
    fn render_themed_with_pointer(
        &mut self,
        state: &ImeState,
        screen_width: f32,
        theme: &keytao_theme::ResolvedImeTheme,
        include_preedit: bool,
        allow_shadow: bool,
        pointer: PanelPointerState,
    ) -> (Vec<u8>, u32, u32, PanelHitAreas) {
        let rendered = self.render_panel(
            state,
            screen_width,
            theme,
            include_preedit,
            allow_shadow,
            false,
            pointer,
            None,
        );
        (rendered.pixels, rendered.width, rendered.height, rendered.hit_areas)
    }

    fn scale_theme_for_ai_card(&self, theme: &ResolvedImeTheme) -> ResolvedImeTheme {
        let mut scaled = theme.clone();
        scaled.font.size = self.s(theme.font.size);
        scaled.font.label_size = self.s(theme.font.label_size);
        scaled.font.comment_size = self.s(theme.font.comment_size);
        scaled.font.preedit_size = self.s(theme.font.preedit_size);
        scaled.panel.corner_radius = self.s(theme.panel.corner_radius);
        scaled.candidate.corner_radius = self.s(theme.candidate.corner_radius);
        scaled.candidate.min_height = self.s(theme.candidate.min_height);
        scaled.candidate.padding_x = self.s(theme.candidate.padding_x);
        scaled.candidate.padding_y = self.s(theme.candidate.padding_y);
        scaled.candidate.inline_gap = self.s(theme.candidate.inline_gap);
        scaled
    }

    fn build_correction_runs(
        &self,
        replace: &str,
        text: &str,
        replace_tail: Option<&str>,
        styles: ai_card::CorrectionStyles,
    ) -> Vec<CorrectionRun> {
        let clamp_muted_weight = |weight: FontWeight| {
            if font_weight_css(weight) < 400 {
                FontWeight::Regular
            } else {
                weight
            }
        };
        let mut context_style = styles.context;
        context_style.weight = clamp_muted_weight(context_style.weight);
        context_style.opacity = ai_card::muted_span_opacity(context_style.opacity);
        let mut wrong_style = styles.wrong;
        wrong_style.weight = clamp_muted_weight(wrong_style.weight);
        wrong_style.opacity = ai_card::muted_span_opacity(wrong_style.opacity);
        let mut arrow_style = styles.arrow;
        arrow_style.opacity = ai_card::muted_span_opacity(arrow_style.opacity);

        let pieces = ai_card::correction_pieces(replace, text, replace_tail);
        let mut runs = Vec::new();
        for piece in pieces {
            match piece {
                ai_card::CorrectionPiece::Context(ctx) => {
                    if !ctx.is_empty() {
                        runs.push(CorrectionRun {
                            text: ctx,
                            style: context_style,
                            strike: false,
                            baseline_up: self.s(0.5),
                            arrow_whole_word: None,
                        });
                    }
                }
                ai_card::CorrectionPiece::Change {
                    wrong,
                    fixed,
                    whole_word,
                } => {
                    if !wrong.is_empty() {
                        runs.push(CorrectionRun {
                            text: wrong.clone(),
                            style: wrong_style,
                            strike: true,
                            baseline_up: self.s(0.3),
                            arrow_whole_word: None,
                        });
                    }
                    if !wrong.is_empty() && !fixed.is_empty() {
                        runs.push(CorrectionRun {
                            text: String::new(),
                            style: arrow_style,
                            strike: false,
                            baseline_up: self.s(0.8),
                            arrow_whole_word: Some(whole_word),
                        });
                    }
                    if !fixed.is_empty() {
                        runs.push(CorrectionRun {
                            text: fixed,
                            style: styles.fixed,
                            strike: false,
                            baseline_up: 0.0,
                            arrow_whole_word: None,
                        });
                    }
                }
            }
        }
        runs
    }

    fn correction_run_width(&self, run: &CorrectionRun) -> f32 {
        if let Some(whole_word) = run.arrow_whole_word {
            correction_arrow_slot_width(run.style.size, whole_word)
        } else {
            self.text_width_weighted(&run.text, run.style.size, run.style.weight)
        }
    }

    fn measure_correction_runs(&self, runs: &[CorrectionRun]) -> f32 {
        runs.iter().map(|run| self.correction_run_width(run)).sum()
    }

    fn wrap_correction_runs(
        &self,
        runs: Vec<CorrectionRun>,
        max_width: f32,
    ) -> Vec<Vec<CorrectionRun>> {
        let max_width = max_width.max(1.0);
        let mut lines: Vec<Vec<CorrectionRun>> = Vec::new();
        let mut current_line: Vec<CorrectionRun> = Vec::new();
        let mut line_w = 0.0_f32;

        for run in runs {
            if run.arrow_whole_word.is_some() {
                let cw = self.correction_run_width(&run);
                if line_w > 0.0 && line_w + cw > max_width {
                    if !current_line.is_empty() {
                        lines.push(std::mem::take(&mut current_line));
                    }
                    line_w = 0.0;
                }
                line_w += cw;
                current_line.push(run);
                continue;
            }
            let mut chunk = String::new();
            for ch in run.text.chars() {
                let mut buf = [0u8; 4];
                let s = ch.encode_utf8(&mut buf);
                let cw = self.text_width_weighted(s, run.style.size, run.style.weight);
                if line_w > 0.0 && line_w + cw > max_width {
                    if !chunk.is_empty() {
                        current_line.push(CorrectionRun {
                            text: std::mem::take(&mut chunk),
                            style: run.style,
                            strike: run.strike,
                            baseline_up: run.baseline_up,
                            arrow_whole_word: None,
                        });
                    }
                    if !current_line.is_empty() {
                        lines.push(std::mem::take(&mut current_line));
                    }
                    line_w = 0.0;
                }
                chunk.push(ch);
                line_w += cw;
            }
            if !chunk.is_empty() {
                current_line.push(CorrectionRun {
                    text: chunk,
                    style: run.style,
                    strike: run.strike,
                    baseline_up: run.baseline_up,
                    arrow_whole_word: None,
                });
            }
        }
        if !current_line.is_empty() {
            lines.push(current_line);
        }
        if lines.is_empty() {
            lines.push(Vec::new());
        }
        lines
    }

    #[allow(clippy::too_many_arguments)]
    fn render_card_box(
        &mut self,
        parts: &ai_card::PanelParts,
        max_width: f32,
        theme: &ResolvedImeTheme,
        hovered: Option<PanelClick>,
        pressed: Option<PanelClick>,
    ) -> Option<(Pixmap, f32, Vec<(usize, PanelRect)>)> {
        let scaled_theme = self.scale_theme_for_ai_card(theme);
        let card_theme = ai_card::card_theme(&scaled_theme, self.scale);
        let card_font_size = card_theme.font.size;
        let card_label_size = card_theme.font.label_size;
        let card_pad_x = card_theme.candidate.padding_x;
        let card_pad_y = card_theme.candidate.padding_y;
        let card_min_height = card_theme.candidate.min_height;
        let card_inline_gap = card_theme.candidate.inline_gap;
        let card_icon = ai_card::card_icon_size(card_font_size, self.scale);
        let ai_color = keytao_theme::voice_bar::panel_accent_color(theme);

        if parts.loading_only {
            let layout = ai_card::layout_loading_pill(card_icon, max_width, self.scale);
            let mut pm =
                allocate_panel_pixmap(layout.width, layout.height, max_width, MAX_PIXMAP_HEIGHT as f32)?;
            if !self.supports_alpha {
                let color = theme.panel.background;
                pm.fill(Color::from_rgba8(color.red, color.green, color.blue, 255));
            }
            self.note_panel_background_use(theme.panel.background_image.as_deref());
            self.background.draw(
                &mut pm,
                theme.panel.background_image.as_deref(),
                layout.radius,
                theme.panel.background,
                theme.panel.border_color,
                self.s(theme.panel.border_width),
                None,
                theme.panel.material,
                Finish::panel(theme, self.s(1.0)),
            );
            ai_sparkle::draw_ai_sparkle(
                &mut pm,
                layout.icon.x + layout.icon.width * 0.5,
                layout.icon.y + layout.icon.height * 0.5,
                layout.icon.width,
                ai_color,
                Some(ai_sparkle::ai_sparkle_phase()),
            );
            return Some((pm, layout.radius, Vec::new()));
        }

        let tab_font_size = self.s(9.0).max(card_label_size);
        let tab_weight = card_theme.font.weight;
        let (tab_l, tab_t, tab_r, tab_b) =
            self.text_bounds_weighted("Tab", tab_font_size, tab_weight);
        let tab_text_w = (tab_r - tab_l)
            .max(self.text_width_weighted("Tab", tab_font_size, tab_weight));
        let tab_text_h = (tab_b - tab_t).max((tab_font_size * 1.2).ceil());
        let tab_w = tab_text_w.ceil() + self.s(10.0);
        let tab_h = tab_text_h.ceil() + self.s(4.0);

        let card_inner_max = (max_width.min(self.s(540.0)) - self.s(20.0)).max(1.0);
        let corr_styles = ai_card::correction_styles(&card_theme.font, self.scale);
        let card_ink = self
            .ink_metrics(card_font_size, card_theme.font.weight)
            .merge_envelope(self.ink_metrics(card_label_size, card_theme.font.weight));
        let line_advance = card_ink.line_advance();
        let card_single_h = card_ink.line_height();

        let measures: Vec<CardOptionMeasure> = parts
            .card
            .iter()
            .map(|candidate| {
                let label_width = self.text_width_weighted(
                    &candidate.label,
                    card_label_size,
                    card_theme.font.weight,
                );
                // Keep `card_inline_gap` for labeled AI/mixed lists (e.g. 10th item),
                // matching macOS and Windows; omit it for unlabeled unfocused habit chips
                // so horizontal padding stays symmetric around the text.
                let label_slot = if parts.compact_unlabeled_card && candidate.label.is_empty() {
                    0.0
                } else {
                    label_width + card_inline_gap
                };
                if let Some(wrong) = candidate.replace.as_deref().filter(|s| !s.is_empty()) {
                    let runs = self.build_correction_runs(
                        wrong,
                        &candidate.text,
                        candidate.replace_tail.as_deref(),
                        corr_styles,
                    );
                    let natural_runs_w = self.measure_correction_runs(&runs);
                    let single_w = card_pad_x * 2.0 + label_slot + natural_runs_w;
                    if single_w > card_inner_max {
                        let text_budget = (card_inner_max - label_slot - card_pad_x * 2.0).max(1.0);
                        let lines = self.wrap_correction_runs(runs, text_budget);
                        let content_h = card_single_h
                            + (lines.len().saturating_sub(1) as f32) * line_advance;
                        return CardOptionMeasure {
                            natural_width: card_inner_max,
                            natural_height: card_min_height.max(content_h + card_pad_y * 2.0),
                            label_width,
                            correction_lines: Some(lines),
                        };
                    }
                    return CardOptionMeasure {
                        natural_width: single_w,
                        natural_height: card_min_height.max(card_single_h + card_pad_y * 2.0),
                        label_width,
                        correction_lines: Some(vec![runs]),
                    };
                }
                let text_w = self.text_width_weighted(
                    &candidate.text,
                    card_font_size,
                    card_theme.font.weight,
                );
                CardOptionMeasure {
                    natural_width: card_pad_x * 2.0 + label_slot + text_w,
                    natural_height: card_min_height.max(card_single_h + card_pad_y * 2.0),
                    label_width,
                    correction_lines: None,
                }
            })
            .collect();

        let option_widths: Vec<f32> = measures.iter().map(|m| m.natural_width).collect();
        let row_height = measures
            .iter()
            .map(|m| m.natural_height)
            .fold(card_icon.max(tab_h), f32::max)
            .ceil();

        let card_layout = ai_card::layout_card(
            &option_widths,
            max_width,
            card_icon,
            (tab_w, tab_h),
            row_height,
            &card_theme,
            self.scale,
        );
        let mut pm = allocate_panel_pixmap(
            card_layout.width,
            card_layout.height,
            max_width,
            MAX_PIXMAP_HEIGHT as f32,
        )?;
        if !self.supports_alpha {
            let color = theme.panel.background;
            pm.fill(Color::from_rgba8(color.red, color.green, color.blue, 255));
        }
        self.note_panel_background_use(theme.panel.background_image.as_deref());
        self.background.draw(
            &mut pm,
            theme.panel.background_image.as_deref(),
            card_layout.radius,
            theme.panel.background,
            theme.panel.border_color,
            self.s(theme.panel.border_width),
            None,
            theme.panel.material,
            Finish::panel(theme, self.s(1.0)),
        );

        match parts.card_icon {
            ai_card::CardIcon::Sparkle => ai_sparkle::draw_ai_sparkle(
                &mut pm,
                card_layout.icon.x + card_layout.icon.width * 0.5,
                card_layout.icon.y + card_layout.icon.height * 0.5,
                card_layout.icon.width,
                ai_color,
                None,
            ),
            ai_card::CardIcon::History => ai_sparkle::draw_habit_history(
                &mut pm,
                card_layout.icon.x + card_layout.icon.width * 0.5,
                card_layout.icon.y + card_layout.icon.height * 0.5,
                card_layout.icon.width,
                ai_color,
            ),
        }

        let fg = theme.candidate.foreground;
        if let Some(tab_rect) = card_layout.tab {
            let tab_bg = with_opacity(fg, 0.08);
            let tab_border = with_opacity(fg, 0.18);
            draw_rounded_rect(
                &mut pm,
                tab_rect.x,
                tab_rect.y,
                tab_rect.width,
                tab_rect.height,
                self.s(5.0),
                tab_bg,
                tab_border,
                self.s(0.5),
            );
            let text_x = tab_rect.x + (tab_rect.width - (tab_r - tab_l)) * 0.5 - tab_l;
            let text_baseline = tab_rect.y + (tab_rect.height - (tab_b - tab_t)) * 0.5 - tab_t;
            self.draw_text_weighted(
                &mut pm,
                "Tab",
                text_x,
                text_baseline,
                bgra(ai_color),
                tab_font_size,
                tab_weight,
            );
        }

        let divider_color = with_opacity(fg, 0.14);
        draw_rounded_rect(
            &mut pm,
            card_layout.divider.x,
            card_layout.divider.y,
            card_layout.divider.width,
            card_layout.divider.height,
            0.0,
            divider_color,
            divider_color,
            0.0,
        );

        let mut option_hits = Vec::with_capacity(parts.card.len());
        let strike_color = ai_card::CORRECTION_STRIKE_COLOR;
        let soft_first_colors = parts
            .soft_first_option
            .then(|| ai_card::habit_first_option_colors(theme));

        for (opt_idx, ((candidate, measure), rect)) in parts
            .card
            .iter()
            .zip(&measures)
            .zip(&card_layout.options)
            .enumerate()
        {
            let opt_rect = PanelRect {
                x: rect.x,
                y: rect.y,
                width: rect.width,
                height: rect.height,
            };
            option_hits.push((candidate.index, opt_rect));
            let is_hovered = hovered == Some(PanelClick::Candidate(candidate.index));
            let is_pressed = pressed == Some(PanelClick::Candidate(candidate.index));
            let is_soft_first = opt_idx == 0 && soft_first_colors.is_some();
            let candidate_theme = &theme.candidate;
            let background = if is_pressed {
                candidate_theme.pressed_background
            } else if candidate.selected {
                candidate_theme.selected_background
            } else if is_hovered {
                candidate_theme.hover_background
            } else if let Some((soft_bg, _)) = soft_first_colors.filter(|_| is_soft_first) {
                soft_bg
            } else {
                candidate_theme.background
            };
            let border = if candidate.selected {
                candidate_theme.selected_border_color
            } else {
                candidate_theme.border_color
            };
            let finish = if candidate.selected && !is_pressed {
                Finish::selection(theme)
            } else {
                Finish::default()
            };
            draw_finished_rect(
                &mut pm,
                opt_rect.x,
                opt_rect.y,
                opt_rect.width,
                opt_rect.height,
                card_layout.option_radius,
                background,
                border,
                self.s(candidate_theme.border_width),
                finish,
            );
            if let Some(color) = candidate_theme
                .selected_indicator_color
                .filter(|color| candidate.selected && color.alpha > 0)
            {
                let indicator_width = self.s(3.0).min(card_pad_x / 3.0).min(opt_rect.width / 3.0);
                let indicator_height = self.s(20.0).min(opt_rect.height * 0.55);
                if indicator_width >= 1.0 && indicator_height >= 1.0 {
                    draw_rounded_rect(
                        &mut pm,
                        opt_rect.x + indicator_width,
                        opt_rect.y + (opt_rect.height - indicator_height) * 0.5,
                        indicator_width,
                        indicator_height,
                        indicator_width * 0.5,
                        color,
                        color,
                        0.0,
                    );
                }
            }
            let label_color = if candidate.selected {
                candidate_theme.selected_label_color
            } else {
                candidate_theme.label_color
            };
            let text_color = if is_pressed {
                candidate_theme.pressed_foreground
            } else if candidate.selected {
                candidate_theme.selected_foreground
            } else if let Some((_, soft_fg)) = soft_first_colors.filter(|_| is_soft_first) {
                soft_fg
            } else {
                candidate_theme.foreground
            };
            let label_x = opt_rect.x + card_pad_x;
            let text_x = if parts.compact_unlabeled_card && candidate.label.is_empty() {
                label_x
            } else {
                label_x + measure.label_width + card_inline_gap
            };
            let right = opt_rect.x + opt_rect.width - card_pad_x;

            if let Some(lines) = measure.correction_lines.as_ref() {
                let first_baseline = card_ink.centered_multiline_first_baseline(
                    opt_rect.y,
                    opt_rect.height,
                    lines.len(),
                    line_advance,
                );
                if !candidate.label.is_empty() {
                    self.draw_text_weighted(
                        &mut pm,
                        &candidate.label,
                        label_x,
                        first_baseline,
                        bgra(label_color),
                        card_label_size,
                        card_theme.font.weight,
                    );
                }
                for (line_idx, line) in lines.iter().enumerate() {
                    let line_baseline = first_baseline + line_idx as f32 * line_advance;
                    let mut draw_x = text_x;
                    for run in line {
                        let run_color = with_opacity(text_color, run.style.opacity);
                        let run_baseline = line_baseline - run.baseline_up;
                        let run_w = self.correction_run_width(run);
                        if let Some(whole_word) = run.arrow_whole_word {
                            let center_y = run_baseline - card_font_size * 0.34;
                            draw_correction_arrow(
                                &mut pm,
                                draw_x,
                                center_y,
                                run.style.size,
                                whole_word,
                                run_color,
                            );
                        } else {
                            self.draw_text_weighted(
                                &mut pm,
                                &run.text,
                                draw_x,
                                run_baseline,
                                bgra(run_color),
                                run.style.size,
                                run.style.weight,
                            );
                            if run.strike {
                                let strike_h = self.s(1.25).max(1.0);
                                let strike_y = run_baseline - run.style.size * 0.34;
                                draw_rounded_rect(
                                    &mut pm,
                                    draw_x,
                                    strike_y,
                                    run_w,
                                    strike_h,
                                    0.0,
                                    strike_color,
                                    strike_color,
                                    0.0,
                                );
                            }
                        }
                        draw_x += run_w;
                    }
                }
            } else {
                let baseline = card_ink.centered_baseline(opt_rect.y, opt_rect.height);
                if !candidate.label.is_empty() {
                    let label = if opt_rect.width < measure.natural_width {
                        self.fit_line_weighted(
                            &candidate.label,
                            card_label_size,
                            right - label_x,
                            card_theme.font.weight,
                        )
                    } else {
                        Cow::Borrowed(candidate.label.as_str())
                    };
                    self.draw_text_weighted(
                        &mut pm,
                        &label,
                        label_x,
                        baseline,
                        bgra(label_color),
                        card_label_size,
                        card_theme.font.weight,
                    );
                }
                let text = if opt_rect.width < measure.natural_width {
                    self.fit_line_weighted(
                        &candidate.text,
                        card_font_size,
                        right - text_x,
                        card_theme.font.weight,
                    )
                } else {
                    Cow::Borrowed(candidate.text.as_str())
                };
                self.draw_text_weighted(
                    &mut pm,
                    &text,
                    text_x,
                    baseline,
                    bgra(text_color),
                    card_font_size,
                    card_theme.font.weight,
                );
            }
        }

        Some((pm, card_layout.radius, option_hits))
    }

    #[allow(clippy::too_many_arguments)]
    fn render_panel(
        &mut self,
        state: &ImeState,
        screen_width: f32,
        theme: &keytao_theme::ResolvedImeTheme,
        include_preedit: bool,
        allow_shadow: bool,
        align_left_when_wider: bool,
        pointer: PanelPointerState,
        card_entrance: Option<(f32, f32)>,
    ) -> RenderedPanel {
        self.render_panel_in_bounds(
            state,
            screen_width,
            None,
            theme,
            include_preedit,
            allow_shadow,
            align_left_when_wider,
            pointer,
            card_entrance,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn render_panel_in_bounds(
        &mut self,
        state: &ImeState,
        screen_width: f32,
        available_body_height: Option<f32>,
        theme: &keytao_theme::ResolvedImeTheme,
        include_preedit: bool,
        allow_shadow: bool,
        align_left_when_wider: bool,
        pointer: PanelPointerState,
        card_entrance: Option<(f32, f32)>,
    ) -> RenderedPanel {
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
        let total_candidates = model.candidates.len();
        let parts = ai_card::split_panel(
            &model,
            ai_card::AiFocus {
                prediction: state.prediction,
                cloud_start: state.cloud_start,
                cloud_focused: state.cloud_focused,
                loading: state.prediction_loading,
                habit_only: state.prediction_source == Some(keytao_core::PredictionSource::Habit),
            },
        );
        if !parts.shows_native && !parts.shows_card {
            return RenderedPanel::empty();
        }
        let (hovered, pressed) = pointer.visual_pair();
        let shadow = self.shadow(&theme, allow_shadow && theme.panel.shadow);
        let shadow_inset = shadow.map_or(0.0, |s| self.s(s.margin).ceil());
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

        let card_box = if parts.shows_card {
            self.render_card_box(&parts, max_width, &theme, hovered, pressed)
        } else {
            None
        };
        let card_reserved_height = card_box
            .as_ref()
            .map_or(0.0, |(pm, _, _)| pm.height() as f32 + self.s(4.0));

        let native_box = if parts.shows_native {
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
                && parts
                    .native
                    .iter()
                    .any(|candidate| candidate.comment.is_some());
            let min_option_height = self.s(theme.candidate.min_height);
            let preedit_ink = self.ink_metrics(preedit_size, self.theme_weight);
            let mut cand_ink = self
                .ink_metrics(font_size, self.theme_weight)
                .merge_envelope(self.ink_metrics(label_size, self.theme_weight));
            if !below {
                cand_ink = cand_ink.merge_envelope(self.ink_metrics(comment_size, self.theme_weight));
            }
            let single_line_height = cand_ink.line_height();
            let single_option_height =
                min_option_height.max(single_line_height + option_pad_y * 2.0);
            let nav_count = usize::from(model.navigation.can_go_previous)
                + usize::from(model.navigation.can_go_next);
            let nav_button = if nav_count > 0 {
                self.s(theme.navigation.button_size).max(font_size * 1.3)
            } else {
                self.s(theme.navigation.button_size)
            };
            let has_preedit = model.preedit.is_some();
            let nav_in_header =
                model.orientation == PanelOrientation::Vertical && has_preedit && nav_count > 0;
            let preedit_padding = self.s(theme.panel.preedit_padding_x.unwrap_or(0.0));
            let (natural_widths, mut stacked): (Vec<_>, Vec<_>) = parts
                .native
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
                    // Keep the label gap even when the AI card has focus and hides
                    // native numbers, matching macOS and Windows so words do not shift.
                    let label_gap = inline_gap;
                    if comment.is_some() || align_stacked_row {
                        let (_, label_top, label_right, label_bottom) =
                            if candidate.label.is_empty() {
                                (0.0, 0.0, 0.0, 0.0)
                            } else {
                                self.text_bounds(&candidate.label, label_size)
                            };
                        let (word_left, word_top, word_right, word_bottom) =
                            self.text_bounds(&candidate.text, font_size);
                        let (comment_left, comment_top, comment_right, comment_bottom) = comment
                            .map(|text| self.text_bounds(text, comment_size))
                            .unwrap_or_default();
                        let word_x = label_right + label_gap - word_left.min(comment_left);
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
                    let label_w = if candidate.label.is_empty() {
                        inline_gap
                    } else {
                        self.text_width(&candidate.label, label_size) + inline_gap
                    };
                    let width = option_pad_x * 2.0
                        + label_w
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
            let row_width = (max_width - panel_pad_left - panel_pad_right).max(0.0);
            let preedit_width = model
                .preedit
                .as_ref()
                .map(|preedit| self.text_width(preedit, preedit_size) + 2.0 * preedit_padding)
                .unwrap_or(0.0);
            let candidate_count = parts.native.len();
            let selected = parts
                .native
                .iter()
                .position(|c| c.selected)
                .unwrap_or(0)
                .min(candidate_count.saturating_sub(1));
            let header_row_height = if has_preedit {
                let line = preedit_ink
                    .line_height()
                    .max(preedit_size)
                    .max(self.s(theme.panel.preedit_min_height.unwrap_or(0.0)));
                if nav_in_header {
                    line.max(nav_button)
                } else {
                    line
                }
            } else {
                0.0
            };
            let has_body = !parts.native.is_empty() || (!nav_in_header && nav_count > 0);
            let preedit_height = if has_preedit {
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
                let available = (row_width - nav_width - gaps as f32 * panel_gap).max(0.0);
                if natural_widths.iter().sum::<f32>() <= available {
                    natural_widths.clone()
                } else {
                    let ellipsis_width = self.text_bounds(self.ellipsis(), font_size).2;
                    let minimum_widths: Vec<_> = parts
                        .native
                        .iter()
                        .enumerate()
                        .map(|(index, candidate)| {
                            let word_x = stacked[index].map_or_else(
                                || {
                                    if candidate.label.is_empty() {
                                        inline_gap
                                    } else {
                                        self.text_width(&candidate.label, label_size) + inline_gap
                                    }
                                },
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
                        .collect();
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
                if nav_in_header {
                    preedit_width + panel_gap + nav_width
                } else {
                    preedit_width
                }
            } else {
                0.0
            };

            let (content_width, content_height) =
                if model.orientation == PanelOrientation::Vertical {
                    let max_option_width = option_widths.iter().copied().fold(0.0, f32::max);
                    let candidate_height = option_heights.as_deref().map_or_else(
                        || parts.native.len() as f32 * option_height,
                        |heights| heights.iter().sum(),
                    ) + parts.native.len().saturating_sub(1) as f32 * panel_gap;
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
                        candidate_width + nav_extra,
                        preedit_height
                            + if has_body {
                                option_height.max(if nav_count > 0 { nav_button } else { 0.0 })
                            } else {
                                0.0
                            },
                    )
                };
            let width_f = self
                .s(theme.panel.min_width)
                .max(content_width.max(header_width) + panel_pad_left + panel_pad_right);
            let max_native_h = (self.s(theme.panel.max_height) - card_reserved_height)
                .max(1.0)
                .min(
                    available_body_height
                        .map_or(f32::INFINITY, |avail| (avail - card_reserved_height).max(1.0)),
                );
            let height_f = (content_height + panel_pad_top + panel_pad_bottom).min(max_native_h);
            let target_w = (width_f.ceil().max(1.0) as u32).min(max_width.floor().max(1.0) as u32);
            let target_h = (height_f.ceil().max(1.0) as u32).min(MAX_PIXMAP_HEIGHT);

            let y_candidates = panel_pad_top + if model.preedit.is_some() { preedit_height } else { 0.0 };
            let header_right_x = panel_pad_left
                + content_width
                    .max(header_width)
                    .max(
                        (self.s(theme.panel.min_width) - panel_pad_left - panel_pad_right)
                            .max(0.0),
                    )
                    .min(row_width);
            let mut native_areas = layout(&PanelGeometry {
                vertical: model.orientation == PanelOrientation::Vertical,
                pad_x: panel_pad_left,
                top: y_candidates,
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

            let can_cache_native = !parts.shows_card && parts.native_opacity >= 0.999 && card_entrance.is_none();
            let slot_visuals: Vec<(bool, bool, bool)> = parts
                .native
                .iter()
                .map(|c| {
                    (
                        c.selected,
                        hovered == Some(PanelClick::Candidate(c.index)),
                        pressed == Some(PanelClick::Candidate(c.index)),
                    )
                })
                .collect();
            let layout_sig = if can_cache_native {
                let mut h = DefaultHasher::new();
                target_w.hash(&mut h);
                target_h.hash(&mut h);
                self.scale.to_bits().hash(&mut h);
                self.supports_alpha.hash(&mut h);
                self.font_family.hash(&mut h);
                self.font_file.hash(&mut h);
                self.font_index.hash(&mut h);
                font_weight_css(self.theme_weight).hash(&mut h);
                theme.ui.hide_candidate_panel.hash(&mut h);
                (model.orientation == PanelOrientation::Vertical).hash(&mut h);
                theme.panel.background_image.hash(&mut h);
                self.background
                    .image_revision(theme.panel.background_image.as_deref())
                    .hash(&mut h);
                hash_rgba(&mut h, theme.panel.background);
                hash_rgba(&mut h, theme.panel.border_color);
                theme.panel.border_width.to_bits().hash(&mut h);
                theme.panel.corner_radius.to_bits().hash(&mut h);
                hash_rgba(&mut h, theme.candidate.background);
                hash_rgba(&mut h, theme.candidate.selected_background);
                hash_rgba(&mut h, theme.candidate.hover_background);
                hash_rgba(&mut h, theme.candidate.pressed_background);
                hash_rgba(&mut h, theme.candidate.border_color);
                hash_rgba(&mut h, theme.candidate.selected_border_color);
                theme.candidate.border_width.to_bits().hash(&mut h);
                theme.candidate.corner_radius.to_bits().hash(&mut h);
                hash_rgba(&mut h, theme.candidate.foreground);
                hash_rgba(&mut h, theme.candidate.selected_foreground);
                hash_rgba(&mut h, theme.candidate.pressed_foreground);
                hash_rgba(&mut h, theme.candidate.label_color);
                hash_rgba(&mut h, theme.candidate.selected_label_color);
                hash_rgba(&mut h, theme.candidate.comment_color);
                hash_rgba(&mut h, theme.candidate.selected_comment_color);
                theme.candidate.separator_visible.hash(&mut h);
                hash_rgba(&mut h, theme.candidate.separator_color);
                model.preedit.hash(&mut h);
                preedit_caret.hash(&mut h);
                (hovered == Some(PanelClick::PreviousPage)
                    || pressed == Some(PanelClick::PreviousPage))
                .hash(&mut h);
                (hovered == Some(PanelClick::NextPage) || pressed == Some(PanelClick::NextPage))
                    .hash(&mut h);
                native_areas.previous_page.is_some().hash(&mut h);
                native_areas.next_page.is_some().hash(&mut h);
                parts.native.len().hash(&mut h);
                for (cand, rect) in parts.native.iter().zip(native_areas.candidates.iter()) {
                    hash_rect(&mut h, *rect);
                    cand.label.hash(&mut h);
                    cand.text.hash(&mut h);
                    cand.comment.hash(&mut h);
                    cand.replace.hash(&mut h);
                }
                Some(h.finish())
            } else {
                None
            };

            let mut native_dirty_rect: Option<(u32, u32, u32, u32)> = None;
            let pm = if let Some(sig) = layout_sig {
                if let Some(mut cache) = self.native_frame_cache.take() {
                    if cache.layout_sig == sig
                        && cache.frame_pm.width() == target_w
                        && cache.frame_pm.height() == target_h
                        && cache.slot_visuals.len() == slot_visuals.len()
                    {
                        let mut dirty: Option<(u32, u32, u32, u32)> = None;
                        for (index, ((candidate, rect), (&old_vis, &new_vis))) in parts
                            .native
                            .iter()
                            .zip(native_areas.candidates.iter())
                            .zip(cache.slot_visuals.iter().zip(slot_visuals.iter()))
                            .enumerate()
                        {
                            if old_vis == new_vis || rect.width <= 0.0 {
                                continue;
                            }
                            let (x0, y0, x1, y1) =
                                rect_to_clamped_bounds(*rect, cache.slot_pad, target_w, target_h);
                            copy_pixmap_rect(&mut cache.frame_pm, &cache.base_pm, x0, y0, x1, y1);
                            self.draw_candidate_option(
                                &mut cache.frame_pm,
                                candidate,
                                *rect,
                                stacked[index],
                                label_size,
                                font_size,
                                comment_size,
                                &theme,
                                align_stacked_row,
                                rect.width < natural_widths[index],
                                new_vis.1,
                                new_vis.2,
                            );
                            dirty = union_dirty_rect(
                                dirty,
                                (x0, y0, x1.saturating_sub(x0), y1.saturating_sub(y0)),
                            );
                        }
                        cache.slot_visuals = slot_visuals.clone();
                        let out_pm = cache.frame_pm.clone();
                        self.native_frame_cache = Some(cache);
                        native_dirty_rect = Some(dirty.unwrap_or((0, 0, 0, 0)));
                        Some(out_pm)
                    } else {
                        None
                    }
                } else {
                    None
                }
            } else {
                self.native_frame_cache = None;
                None
            };

            let (pm, width, height) = if let Some(pm) = pm {
                let (w, h) = (pm.width(), pm.height());
                (pm, w, h)
            } else {
                let Some(mut pm) =
                    allocate_panel_pixmap(width_f, height_f, max_width, MAX_PIXMAP_HEIGHT as f32)
                else {
                    tracing::warn!(
                        "candidate panel: failed to allocate pixmap {width_f}x{height_f}"
                    );
                    return RenderedPanel::empty();
                };
                let (width, height) = (pm.width(), pm.height());
                if !self.supports_alpha {
                    let color = theme.panel.background;
                    pm.fill(Color::from_rgba8(color.red, color.green, color.blue, 255));
                }
                self.note_panel_background_use(theme.panel.background_image.as_deref());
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

                if let Some(preedit) = model.preedit.as_ref() {
                    let y = panel_pad_top;
                    let preedit_top = y + (header_row_height - preedit_ink.line_height()) * 0.5;
                    let baseline = preedit_ink.centered_baseline(y, header_row_height);
                    if theme.ui.hide_candidate_panel {
                        draw_rounded_rect(
                            &mut pm,
                            panel_pad_left + preedit_padding,
                            preedit_top,
                            self.text_width(preedit, preedit_size),
                            preedit_ink.line_height(),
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
                        preedit_caret.map(|index| {
                            (index, ai_card::effective_preedit_caret_color(preedit_color))
                        }),
                    );
                }
                for (rect, glyph, target) in [
                    (native_areas.previous_page, "‹", PanelClick::PreviousPage),
                    (native_areas.next_page, "›", PanelClick::NextPage),
                ] {
                    if let Some(rect) = rect {
                        self.draw_navigation_button(
                            &mut pm,
                            rect,
                            glyph == "‹",
                            font_size,
                            &theme,
                            hovered == Some(target) || pressed == Some(target),
                        );
                    }
                }
                if theme.candidate.separator_visible {
                    for (index, rect) in native_areas.candidates.iter().enumerate() {
                        if rect.width <= 0.0 || !last_visible.is_some_and(|last| index < last) {
                            continue;
                        }
                        let (sx, sy, sw, sh) = if model.orientation == PanelOrientation::Vertical {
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
                            sx,
                            sy,
                            sw,
                            sh,
                            0.0,
                            theme.candidate.separator_color,
                            theme.candidate.separator_color,
                            0.0,
                        );
                    }
                }
                let base_pm_for_cache = layout_sig.map(|_| pm.clone());

                // Rule 8: when cloud_focused, dim ONLY native candidates and their
                // separators to 0.65 while leaving preedit, arrows, and panel background at 1.0.
                let mut dim_layer = (parts.native_opacity < 0.999)
                    .then(|| Pixmap::new(width, height))
                    .flatten();
                let cand_target = dim_layer.as_mut().unwrap_or(&mut pm);
                for (index, (candidate, rect)) in parts
                    .native
                    .iter()
                    .zip(native_areas.candidates.iter())
                    .enumerate()
                {
                    if rect.width <= 0.0 {
                        continue;
                    }
                    self.draw_candidate_option(
                        cand_target,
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
                }
                if let Some(layer) = dim_layer {
                    let paint = PixmapPaint {
                        opacity: parts.native_opacity,
                        ..PixmapPaint::default()
                    };
                    pm.draw_pixmap(0, 0, layer.as_ref(), &paint, Transform::identity(), None);
                }
                if let (Some(sig), Some(base_pm)) = (layout_sig, base_pm_for_cache) {
                    let border_w = self.s(theme.candidate.border_width);
                    let slot_pad = if border_w > 0.0 {
                        (border_w * 0.5).ceil() + 1.0
                    } else {
                        (panel_gap * 0.5).floor().clamp(0.0, 1.0)
                    };
                    self.native_frame_cache = Some(NativeFrameCache {
                        layout_sig: sig,
                        base_pm,
                        frame_pm: pm.clone(),
                        slot_visuals,
                        slot_pad,
                    });
                }
                (pm, width, height)
            };

            for rect in native_areas
                .candidates
                .iter_mut()
                .chain(native_areas.previous_page.iter_mut())
                .chain(native_areas.next_page.iter_mut())
            {
                rect.width = rect.width.min((width as f32 - rect.x).max(0.0));
                rect.height = rect.height.min((height as f32 - rect.y).max(0.0));
            }
            Some((pm, self.s(theme.panel.corner_radius), native_areas, native_dirty_rect))
        } else {
            self.native_frame_cache = None;
            None
        };

        let placement = ai_card::stack(
            native_box
                .as_ref()
                .map(|(pm, _, _, _)| (pm.width() as f32, pm.height() as f32)),
            card_box
                .as_ref()
                .map(|(pm, _, _)| (pm.width() as f32, pm.height() as f32)),
            self.scale,
            align_left_when_wider,
        );
        let content_w = placement.width.ceil().max(1.0) as u32;
        let content_h = placement.height.ceil().max(1.0) as u32;
        let inset = shadow.map_or(0, |s| (s.margin * self.scale).ceil() as u32);
        let total_w = content_w
            .saturating_add(inset.saturating_mul(2))
            .min(MAX_PIXMAP_WIDTH);
        let total_h = content_h
            .saturating_add(inset.saturating_mul(2))
            .min(MAX_PIXMAP_HEIGHT);

        // Without a compositor (24-bit X11), do not slide or alpha-fade the card
        // inside a static XShape bounding box (which would expose a black strip).
        let (card_slide_y, card_opacity) = if self.supports_alpha {
            card_entrance.unwrap_or((0.0, 1.0))
        } else {
            (0.0, 1.0)
        };
        let inset_f = inset as f32;
        let native_pos = native_box.as_ref().map(|(pm, radius, _, _)| {
            (
                inset_f + placement.native_x,
                inset_f + placement.native_y,
                pm.width() as f32,
                pm.height() as f32,
                *radius,
            )
        });
        let card_pos = card_box.as_ref().map(|(pm, radius, _)| {
            (
                inset_f + placement.card_x,
                inset_f + placement.card_y + card_slide_y,
                pm.width() as f32,
                pm.height() as f32,
                *radius,
            )
        });

        let mut box_rects = Vec::with_capacity(2);
        let mut final_areas = PanelHitAreas {
            candidates: vec![
                PanelRect {
                    x: 0.0,
                    y: 0.0,
                    width: 0.0,
                    height: 0.0,
                };
                total_candidates
            ],
            previous_page: None,
            next_page: None,
        };

        // Fast incremental composite path when only native candidate slots changed.
        let shadow_sig = {
            let mut h = DefaultHasher::new();
            total_w.hash(&mut h);
            total_h.hash(&mut h);
            inset.hash(&mut h);
            self.scale.to_bits().hash(&mut h);
            if let Some(s) = shadow.as_ref() {
                true.hash(&mut h);
                s.margin.to_bits().hash(&mut h);
                s.offset_y.to_bits().hash(&mut h);
                s.blur_radius.to_bits().hash(&mut h);
                s.themed.hash(&mut h);
                hash_rgba(&mut h, s.color);
                if let Some(c) = s.contact {
                    true.hash(&mut h);
                    c.offset_y.to_bits().hash(&mut h);
                    c.blur_radius.to_bits().hash(&mut h);
                    hash_rgba(&mut h, c.color);
                } else {
                    false.hash(&mut h);
                }
            } else {
                false.hash(&mut h);
            }
            if let Some((_, radius, _, _)) = native_box.as_ref() {
                radius.to_bits().hash(&mut h);
            }
            h.finish()
        };

        if card_box.is_none() && card_entrance.is_none() {
            if let Some((native_pm, _, native_areas, Some(dirty))) = native_box.as_ref() {
                let ox = inset_f + placement.native_x;
                let oy = inset_f + placement.native_y;
                let ox_i = ox.round() as i32;
                let oy_i = oy.round() as i32;
                if let Some(comp) = self.composite_cache.as_mut().filter(|c| {
                    c.shadow_sig == shadow_sig
                        && c.total_w == total_w
                        && c.total_h == total_h
                        && c.native_ox == ox_i
                        && c.native_oy == oy_i
                }) {
                    let canvas_dirty = if dirty == &(0, 0, 0, 0) {
                        (0, 0, 0, 0)
                    } else {
                        let (dx, dy, dw, dh) = *dirty;
                        let cx0 = (ox_i + dx as i32).max(0) as u32;
                        let cy0 = (oy_i + dy as i32).max(0) as u32;
                        let cx1 = (ox_i + (dx + dw) as i32).max(0).min(total_w as i32) as u32;
                        let cy1 = (oy_i + (dy + dh) as i32).max(0).min(total_h as i32) as u32;
                        composite_rgba_over_shadow_to_bgra(
                            &mut comp.bgra,
                            comp.shadow_rgba.as_deref(),
                            total_w,
                            total_h,
                            native_pm.data(),
                            native_pm.width(),
                            native_pm.height(),
                            ox_i,
                            oy_i,
                            cx0,
                            cy0,
                            cx1,
                            cy1,
                        );
                        (cx0, cy0, cx1.saturating_sub(cx0), cy1.saturating_sub(cy0))
                    };
                    box_rects.push(PanelRect {
                        x: ox,
                        y: oy,
                        width: native_pm.width() as f32,
                        height: native_pm.height() as f32,
                    });
                    for (candidate, mut rect) in
                        parts.native.iter().zip(native_areas.candidates.iter().copied())
                    {
                        if rect.width > 0.0 && candidate.index < final_areas.candidates.len() {
                            rect.x += ox;
                            rect.y += oy;
                            final_areas.candidates[candidate.index] = rect;
                        }
                    }
                    final_areas.previous_page = native_areas.previous_page.map(|mut r| {
                        r.x += ox;
                        r.y += oy;
                        r
                    });
                    final_areas.next_page = native_areas.next_page.map(|mut r| {
                        r.x += ox;
                        r.y += oy;
                        r
                    });
                    return RenderedPanel {
                        pixels: comp.bgra.clone(),
                        width: total_w,
                        height: total_h,
                        hit_areas: final_areas,
                        box_rects,
                        shadow_inset: inset as i32,
                        native_offset_x: placement.native_x.round() as i32,
                        dirty_rect: Some(canvas_dirty),
                    };
                }
            }
        }

        let Some(mut canvas) = Pixmap::new(total_w, total_h) else {
            return RenderedPanel::empty();
        };

        let mut cached_shadow_rgba: Option<Vec<u8>> = None;
        if let Some(shadow) = shadow {
            if let Some(mut shadow_layer) = Pixmap::new(total_w, total_h) {
                if let Some((pm, radius, _, _)) = native_box.as_ref() {
                    if let Some((sb, _)) =
                        shadow_backdrop(pm.width(), pm.height(), *radius, &shadow, self.scale)
                    {
                        shadow_layer.draw_pixmap(
                            placement.native_x.round() as i32,
                            placement.native_y.round() as i32,
                            sb.as_ref(),
                            &PixmapPaint::default(),
                            Transform::identity(),
                            None,
                        );
                    }
                }
                if let Some((pm, radius, _)) = card_box.as_ref() {
                    if let Some((sb, _)) =
                        shadow_backdrop(pm.width(), pm.height(), *radius, &shadow, self.scale)
                    {
                        let paint = PixmapPaint {
                            opacity: card_opacity,
                            ..PixmapPaint::default()
                        };
                        shadow_layer.draw_pixmap(
                            placement.card_x.round() as i32,
                            (placement.card_y + card_slide_y).round() as i32,
                            sb.as_ref(),
                            &paint,
                            Transform::identity(),
                            None,
                        );
                    }
                }
                // Punch out each box interior so neither box's shadow tints the other's
                // translucent background (matches macOS PanelShadowBackdropView).
                let mut clear_paint = Paint::default();
                clear_paint.blend_mode = BlendMode::Clear;
                clear_paint.anti_alias = true;
                for rect in [native_pos, card_pos].into_iter().flatten() {
                    if let Some(path) =
                        panel_rounded_rect_path(rect.0, rect.1, rect.2, rect.3, rect.4)
                    {
                        shadow_layer.fill_path(
                            &path,
                            &clear_paint,
                            FillRule::Winding,
                            Transform::identity(),
                            None,
                        );
                    }
                }
                if card_box.is_none() && card_entrance.is_none() {
                    cached_shadow_rgba = Some(shadow_layer.data().to_vec());
                }
                canvas.draw_pixmap(
                    0,
                    0,
                    shadow_layer.as_ref(),
                    &PixmapPaint::default(),
                    Transform::identity(),
                    None,
                );
            }
        }

        let mut native_origin_for_cache = None;
        if let Some((native_pm, _, native_areas, _)) = native_box {
            let ox = inset_f + placement.native_x;
            let oy = inset_f + placement.native_y;
            native_origin_for_cache = Some((ox.round() as i32, oy.round() as i32));
            canvas.draw_pixmap(
                ox.round() as i32,
                oy.round() as i32,
                native_pm.as_ref(),
                &PixmapPaint::default(),
                Transform::identity(),
                None,
            );
            box_rects.push(PanelRect {
                x: ox,
                y: oy,
                width: native_pm.width() as f32,
                height: native_pm.height() as f32,
            });
            for (candidate, mut rect) in parts.native.iter().zip(native_areas.candidates) {
                if rect.width > 0.0 && candidate.index < final_areas.candidates.len() {
                    rect.x += ox;
                    rect.y += oy;
                    final_areas.candidates[candidate.index] = rect;
                }
            }
            final_areas.previous_page = native_areas.previous_page.map(|mut r| {
                r.x += ox;
                r.y += oy;
                r
            });
            final_areas.next_page = native_areas.next_page.map(|mut r| {
                r.x += ox;
                r.y += oy;
                r
            });
        }

        let has_card_box = card_box.is_some();
        if let Some((card_pm, _, card_hits)) = card_box {
            let ox = inset_f + placement.card_x;
            let oy = inset_f + placement.card_y;
            let paint = PixmapPaint {
                opacity: card_opacity,
                ..PixmapPaint::default()
            };
            canvas.draw_pixmap(
                ox.round() as i32,
                (oy + card_slide_y).round() as i32,
                card_pm.as_ref(),
                &paint,
                Transform::identity(),
                None,
            );
            box_rects.push(PanelRect {
                x: ox,
                y: oy,
                width: card_pm.width() as f32,
                height: card_pm.height() as f32,
            });
            for (cand_index, mut rect) in card_hits {
                if rect.width > 0.0 && cand_index < final_areas.candidates.len() {
                    rect.x += ox;
                    rect.y += oy;
                    final_areas.candidates[cand_index] = rect;
                }
            }
        }

        // Convert RGBA (tiny-skia) → BGRA (platform native)
        let mut out = canvas.take();
        for px in out.chunks_exact_mut(4) {
            px.swap(0, 2); // R↔B
        }

        if !has_card_box && card_entrance.is_none() {
            if let Some((ox_i, oy_i)) = native_origin_for_cache {
                self.composite_cache = Some(CompositeCache {
                    shadow_sig,
                    total_w,
                    total_h,
                    native_ox: ox_i,
                    native_oy: oy_i,
                    shadow_rgba: cached_shadow_rgba,
                    bgra: out.clone(),
                });
            }
        } else {
            self.composite_cache = None;
        }

        RenderedPanel {
            pixels: out,
            width: total_w,
            height: total_h,
            hit_areas: final_areas,
            box_rects,
            shadow_inset: inset as i32,
            native_offset_x: if parts.shows_native {
                placement.native_x.round() as i32
            } else {
                0
            },
            dirty_rect: None,
        }
    }

    pub fn render_mode_hint(&mut self, ascii_mode: bool) -> (Vec<u8>, u32, u32) {
        let theme = self.theme_resolver.current_for_key_path();
        let model = theme.mode_hint_model(ascii_mode);
        self.render_text_hint_themed(&model.text, &theme)
    }

    pub fn render_text_hint(&mut self, label: &str) -> (Vec<u8>, u32, u32) {
        let theme = self.theme_resolver.current_for_key_path();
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
        let bg_image = mode_hint_background_image(theme);
        self.note_panel_background_use(bg_image);
        self.background.draw(
            &mut pm,
            bg_image,
            self.s(theme.mode_hint.corner_radius)
                .min(hint_height as f32 * 0.5),
            theme.mode_hint.background,
            theme.mode_hint.border_color,
            self.s(theme.mode_hint.border_width),
            Some(self.s(1.0)),
            mode_hint_material(theme),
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
        let theme = self.theme_resolver.current_for_key_path();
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
            let mut cand_ink = self
                .ink_metrics(font_size, self.theme_weight)
                .merge_envelope(self.ink_metrics(label_size, self.theme_weight));
            if candidate.comment.is_some() {
                cand_ink = cand_ink.merge_envelope(self.ink_metrics(comment_size, self.theme_weight));
            }
            let baseline = cand_ink.centered_baseline(y, height);
            let label_w = if candidate.label.is_empty() {
                0.0
            } else {
                self.text_width(&candidate.label, label_size)
            };
            let text_x = label_x + label_w + inline_gap;
            (text_x, baseline, baseline)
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
        left: bool,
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
        draw_nav_chevron(
            pm,
            rect.x,
            rect.y,
            rect.width,
            rect.height,
            font_size,
            left,
            theme.navigation.foreground,
        );
    }

    fn ink_metrics(&self, size: f32, weight: FontWeight) -> keytao_theme::text_metrics::InkMetrics {
        let key = (size.to_bits(), font_weight_css(weight));
        if let Some(cached) = self.ink_metrics_cache.borrow().get(&key).copied() {
            return cached;
        }
        let (_, rt, _, rb) =
            self.text_bounds_weighted(keytao_theme::text_metrics::CENTER_REF, size, weight);
        let (_, et, _, eb) =
            self.text_bounds_weighted(keytao_theme::text_metrics::ENVELOPE_REF, size, weight);
        let metrics =
            keytao_theme::text_metrics::InkMetrics::from_top_down(size, (rt, rb), (et, eb));
        let mut cache = self.ink_metrics_cache.borrow_mut();
        if cache.len() >= 128 {
            cache.clear();
        }
        cache.insert(key, metrics);
        metrics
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
        self.ink_metrics_cache.get_mut().clear();
        self.text_width_cache.get_mut().clear();
        self.native_frame_cache = None;
        self.composite_cache = None;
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
        } else if font_weight_css(weight) >= 600 {
            if let Some(source) = load_bold_fallback_source(&self.base_source.path) {
                if let Some(loaded) = load_face_for_weight(
                    &self.library,
                    &source.path,
                    source.index,
                    weight,
                    None,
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
        let pattern = fontconfig_pattern(&self.font_family, Some("zh-cn"), Some(weight));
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
                Self::rasterize_from_face(&loaded.face, ch, size, loaded.embolden_strength)
            } else {
                None
            }
        };
        let try_symbol = |face: &Face| -> Option<GlyphLayout> {
            if face.get_char_index(ch as usize).unwrap_or_default() != 0 {
                Self::rasterize_from_face(face, ch, size, 0.0)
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
        embolden_strength: f32,
    ) -> Option<GlyphLayout> {
        if !size.is_finite() || size <= 0.0 {
            return None;
        }
        let max_extent = (size * MAX_GLYPH_EXTENT_FACTOR).max(MIN_GLYPH_EXTENT_PX);
        let color_face = face.has_color();
        let load_flags = if color_face {
            LoadFlag::RENDER | LoadFlag::COLOR
        } else {
            // Avoid per-glyph hinting so narrow Latin letters (e.g. 'i' in "nihk")
            // keep smooth proportional advances instead of rounding letter by letter.
            LoadFlag::NO_HINTING
        };
        let char_size = (size * 64.0).round().max(64.0) as ffi::FT_F26Dot6;
        let sized = unsafe {
            ffi::FT_Set_Char_Size(face.raw() as *const _ as ffi::FT_Face, 0, char_size, 0, 72) == 0
        };
        if !sized && face.set_pixel_sizes(0, size.ceil() as u32).is_err() {
            let _ = face.select_size(0);
        }
        face.load_char(ch as usize, load_flags).ok()?;
        let mut embolden_advance_px = 0.0_f32;
        if !color_face {
            let glyph = face.glyph();
            let raw_advance = glyph.linear_hori_advance() as f32 / 65536.0;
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
            let strength = if embolden_strength > 0.0
                && embolden_strength < 0.99
                && ch.is_ascii_digit()
            {
                (embolden_strength * 1.65).min(1.60)
            } else {
                embolden_strength
            };
            unsafe {
                if strength > 0.0 {
                    if (*slot).format == ffi::FT_GLYPH_FORMAT_OUTLINE {
                        let xstr_px = ((size / 26.0) * strength).clamp(0.2, 3.0);
                        let ystr_px = ((size / 42.0) * strength).clamp(0.15, 2.0);
                        let xstr = (xstr_px * 64.0).round() as ffi::FT_Pos;
                        let ystr = (ystr_px * 64.0).round() as ffi::FT_Pos;
                        ffi::FT_Outline_EmboldenXY(&mut (*slot).outline, xstr, ystr);
                        embolden_advance_px = xstr_px;
                    } else {
                        ffi::FT_GlyphSlot_Embolden(slot);
                    }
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
            let linear = glyph.linear_hori_advance() as f32 / 65536.0;
            let base = if linear.is_finite() && linear > 0.0 {
                linear
            } else {
                glyph.advance().x as f32 / 64.0
            };
            (base + embolden_advance_px).max(0.0)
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
        caret: Option<(usize, RgbaColor)>,
    ) {
        for (char_index, ch) in text.chars().enumerate() {
            if is_zero_width_selector(ch) {
                continue;
            }
            if ch == '\u{200A}' {
                x += (size * 0.12).max(1.0);
                continue;
            }
            if let Some((caret_index, caret_color)) = caret {
                if caret_index == char_index {
                    let advance = self
                        .layout_glyph(ch, size, weight)
                        .map_or(size * 0.5, |layout| layout.advance);
                    let (bar_x, bar_top, bar_w, bar_h) =
                        ai_card::preedit_caret_rect(x, advance, baseline, size);
                    draw_rounded_rect(
                        pm,
                        bar_x,
                        bar_top,
                        bar_w,
                        bar_h,
                        0.0,
                        caret_color,
                        caret_color,
                        0.0,
                    );
                    x += advance;
                    continue;
                }
            }
            let draw_color = color;
            let Some(layout) = self.layout_glyph(ch, size, weight) else {
                x += size * 0.5;
                continue;
            };
            let pitch = layout.pitch.unsigned_abs() as usize;
            let buffer = &layout.bitmap;
            let gx = (x + layout.left).round() as i32;
            let gy = (baseline - layout.top).round() as i32;
            let pm_w = pm.width() as i32;
            let pm_h = pm.height() as i32;
            let row_start = (-gy).max(0) as usize;
            let row_end = (pm_h - gy).max(0).min(layout.rows as i32) as usize;
            let col_start = (-gx).max(0) as usize;
            let col_end = (pm_w - gx).max(0).min(layout.width as i32) as usize;
            let draw_a = draw_color[3] as f32 / 255.0;
            let is_bgra = layout.pixel_mode == Some(PixelMode::Bgra);
            let inv_scale = 1.0 / layout.scale;

            for row in row_start..row_end {
                let scaled_row = (row as f32 * inv_scale).floor() as usize;
                let source_row = if layout.pitch >= 0 {
                    scaled_row.min(layout.bitmap_rows - 1)
                } else {
                    layout.bitmap_rows - scaled_row.min(layout.bitmap_rows - 1) - 1
                };
                let row_offset = source_row * pitch;
                let py = gy + row as i32;
                if is_bgra {
                    for col in col_start..col_end {
                        let source_col = ((col as f32 * inv_scale).floor() as usize)
                            .min(layout.bitmap_width - 1);
                        let offset = row_offset + source_col * 4;
                        if offset + 3 >= buffer.len() {
                            continue;
                        }
                        let alpha = buffer[offset + 3];
                        if alpha == 0 {
                            continue;
                        }
                        blend_premultiplied_pixel(
                            pm,
                            gx + col as i32,
                            py,
                            buffer[offset + 2],
                            buffer[offset + 1],
                            buffer[offset],
                            alpha,
                            draw_a,
                        );
                    }
                } else {
                    let r = draw_color[2];
                    let g = draw_color[1];
                    let b = draw_color[0];
                    for col in col_start..col_end {
                        let source_col = ((col as f32 * inv_scale).floor() as usize)
                            .min(layout.bitmap_width - 1);
                        let offset = row_offset + source_col;
                        if offset >= buffer.len() {
                            continue;
                        }
                        let alpha = buffer[offset];
                        if alpha == 0 {
                            continue;
                        }
                        blend_pixel(
                            pm,
                            gx + col as i32,
                            py,
                            r,
                            g,
                            b,
                            alpha as f32 / 255.0 * draw_a,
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
        if text.is_empty() {
            return 0.0;
        }
        let size_bits = size.to_bits();
        let weight_css = font_weight_css(weight);
        let key = text_width_cache_key(text, size_bits, weight_css);
        if let Some((cached_text, cached_size, cached_weight, width)) =
            self.text_width_cache.borrow().get(&key)
        {
            if *cached_size == size_bits && *cached_weight == weight_css && cached_text == text {
                return *width;
            }
        }
        let width: f32 = text
            .chars()
            .filter(|ch| !is_zero_width_selector(*ch))
            .map(|ch| {
                if ch == '\u{200A}' {
                    (size * 0.12).max(1.0)
                } else {
                    self.layout_glyph(ch, size, weight)
                        .map_or(size * 0.5, |layout| layout.advance)
                }
            })
            .sum();
        let mut cache = self.text_width_cache.borrow_mut();
        if cache.len() >= MAX_TEXT_WIDTH_CACHE {
            cache.clear();
        }
        cache.insert(key, (text.to_owned(), size_bits, weight_css, width));
        width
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
            if ch == '\u{200A}' {
                x += (size * 0.12).max(1.0);
                continue;
            }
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

impl crate::voice_painter::VoiceTextBackend for PanelRenderer {
    fn measure_text(
        &self,
        text: &str,
        font_size: f32,
        weight: FontWeight,
    ) -> keytao_theme::voice_bar::Size {
        keytao_theme::voice_bar::Size {
            width: self.text_width_weighted(text, font_size, weight),
            height: font_size * 1.2,
        }
    }

    fn ink_bounds(&self, text: &str, font_size: f32, weight: FontWeight) -> (f32, f32, f32, f32) {
        self.text_bounds_weighted(text, font_size, weight)
    }

    fn draw_text_clipped(
        &self,
        pm: &mut Pixmap,
        text: &str,
        mut x: f32,
        baseline: f32,
        color: RgbaColor,
        font_size: f32,
        weight: FontWeight,
        clip_left: f32,
        clip_right: f32,
        fade_left: f32,
    ) {
        for ch in text.chars() {
            if is_zero_width_selector(ch) {
                continue;
            }
            if ch == '\u{200A}' {
                x += (font_size * 0.12).max(1.0);
                continue;
            }
            let Some(layout) = self.layout_glyph(ch, font_size, weight) else {
                x += font_size * 0.5;
                continue;
            };
            let pitch = layout.pitch.unsigned_abs() as usize;
            let buffer = &layout.bitmap;
            let gx = (x + layout.left).round() as i32;
            let gy = (baseline - layout.top).round() as i32;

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
                    let px = gx + col as i32;
                    let py = gy + row as i32;
                    match layout.pixel_mode {
                        Some(PixelMode::Bgra) => {
                            let offset = source_row * pitch + source_col * 4;
                            if offset + 3 >= buffer.len() {
                                continue;
                            }
                            let fx = px as f32 + 0.5;
                            if fx < clip_left || fx >= clip_right {
                                continue;
                            }
                            let fade = if fade_left > 0.0 && fx < clip_left + fade_left {
                                ((fx - clip_left) / fade_left).clamp(0.0, 1.0)
                            } else {
                                1.0
                            };
                            blend_premultiplied_pixel(
                                pm,
                                px,
                                py,
                                buffer[offset + 2],
                                buffer[offset + 1],
                                buffer[offset],
                                buffer[offset + 3],
                                (color.alpha as f32 / 255.0) * fade,
                            );
                        }
                        _ => {
                            let offset = source_row * pitch + source_col;
                            if offset >= buffer.len() {
                                continue;
                            }
                            crate::voice_painter::blend_clipped_glyph_pixel(
                                pm,
                                px,
                                py,
                                color,
                                buffer[offset],
                                clip_left,
                                clip_right,
                                fade_left,
                            );
                        }
                    }
                }
            }
            x += layout.advance;
        }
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

fn with_opacity(color: RgbaColor, opacity: f32) -> RgbaColor {
    RgbaColor {
        alpha: ((color.alpha as f32) * opacity.clamp(0.0, 1.0)).round() as u8,
        ..color
    }
}

fn panel_rounded_rect_path(x: f32, y: f32, w: f32, h: f32, r: f32) -> Option<Path> {
    if w <= 0.0 || h <= 0.0 {
        return None;
    }
    let r = r.max(0.0).min(w * 0.5).min(h * 0.5);
    let k = r * 0.5523;
    let mut pb = PathBuilder::new();
    pb.move_to(x + r, y);
    pb.line_to(x + w - r, y);
    pb.cubic_to(x + w - r + k, y, x + w, y + r - k, x + w, y + r);
    pb.line_to(x + w, y + h - r);
    pb.cubic_to(x + w, y + h - r + k, x + w - r + k, y + h, x + w - r, y + h);
    pb.line_to(x + r, y + h);
    pb.cubic_to(x + r - k, y + h, x, y + h - r + k, x, y + h - r);
    pb.line_to(x, y + r);
    pb.cubic_to(x, y + r - k, x + r - k, y, x + r, y);
    pb.close();
    pb.finish()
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
        effective_caret_height, encode_x11_shape_rectangles, select_monitor_rect,
        state_prefers_above_anchor, x11_panel_position, x11_panel_position_for_caret,
        x11_panel_position_with_options, x11_shadow_supported, CardEntrance, MonitorRect,
        PanelRect, X11_SHAPE_KIND_INPUT,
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

    #[test]
    fn native_offset_keeps_native_left_edge_at_caret_and_clamps_to_monitor() {
        let monitor = MonitorRect {
            x: 0,
            y: 0,
            width: 1920,
            height: 1080,
        };
        // Card wider than native by 80px -> native_offset_x = 80, inset = 24.
        let origin = x11_panel_position_with_options(
            (400, 300),
            20,
            (360, 180),
            24,
            80,
            false,
            monitor,
            8,
            4,
        );
        assert_eq!(origin.0 + 24 + 80, 400);

        // Near left screen edge, clamp window inside monitor margin.
        let left_clamped = x11_panel_position_with_options(
            (40, 300),
            20,
            (360, 180),
            24,
            80,
            false,
            monitor,
            8,
            4,
        );
        assert_eq!(left_clamped.0, 8);

        // Near right screen edge, clamp full window inside monitor margin.
        let right_clamped = x11_panel_position_with_options(
            (1890, 300),
            20,
            (360, 180),
            24,
            80,
            false,
            monitor,
            8,
            4,
        );
        assert_eq!(right_clamped.0 + 360 + 8, 1920);
    }

    #[test]
    fn xshape_rectangles_packet_matches_x11_shape_wire_format() {
        let rects = [
            PanelRect {
                x: 24.0,
                y: 80.0,
                width: 200.0,
                height: 44.0,
            },
            PanelRect {
                x: 24.0,
                y: 24.0,
                width: 300.0,
                height: 52.0,
            },
        ];
        let packet = encode_x11_shape_rectangles(129, X11_SHAPE_KIND_INPUT, 0x1234_5678, &rects);
        assert_eq!(packet.len(), (4 + 2 * 2) * 4);
        assert_eq!(packet[0], 129);
        assert_eq!(packet[1], 1); // X_ShapeRectangles
        assert_eq!(u16::from_ne_bytes([packet[2], packet[3]]), 8);
        assert_eq!(packet[4], 0); // ShapeSet
        assert_eq!(packet[5], X11_SHAPE_KIND_INPUT);
        assert_eq!(
            u32::from_ne_bytes([packet[8], packet[9], packet[10], packet[11]]),
            0x1234_5678
        );
        assert_eq!(i16::from_ne_bytes([packet[16], packet[17]]), 24);
        assert_eq!(i16::from_ne_bytes([packet[18], packet[19]]), 80);
        assert_eq!(u16::from_ne_bytes([packet[20], packet[21]]), 200);
        assert_eq!(u16::from_ne_bytes([packet[22], packet[23]]), 44);
    }

    #[test]
    fn correction_prefers_above_caret_when_room_exists_and_flips_below_at_top_edge() {
        let monitor = MonitorRect {
            x: 0,
            y: 0,
            width: 1920,
            height: 1080,
        };
        let mut correction = keytao_core::ImeState::empty();
        correction.prediction = true;
        correction.candidates = vec![keytao_core::Candidate {
            text: "格式".into(),
            replace: Some("格试".into()),
            ..keytao_core::Candidate::default()
        }];
        assert!(state_prefers_above_anchor(&correction));

        let mut plain = keytao_core::ImeState::empty();
        plain.prediction = true;
        plain.candidates = vec![keytao_core::Candidate {
            text: "明天见".into(),
            ..keytao_core::Candidate::default()
        }];
        assert!(!state_prefers_above_anchor(&plain));

        // Plenty of room above caret at y = 300: placed above caret line.
        let above = x11_panel_position_with_options(
            (400, 300),
            24,
            (248, 108),
            24,
            0,
            true,
            monitor,
            8,
            4,
        );
        assert_eq!(above.1 + 108 - 24, 300 - 4);

        // Caret near top edge (y = 20): no room above, flips below caret line.
        let below = x11_panel_position_with_options(
            (400, 20),
            24,
            (248, 108),
            24,
            0,
            true,
            monitor,
            8,
            4,
        );
        assert_eq!(below.1 + 24, 20 + 24 + 4);
    }

    #[test]
    fn card_entrance_runs_180ms_only_when_card_appears_above_native_and_stops_at_rest() {
        let t0 = std::time::Instant::now();
        let mut entrance = CardEntrance::default();

        // Card alone (post-commit suggestions) does not animate.
        let mut suggestions = keytao_core::ImeState::empty();
        suggestions.prediction = true;
        suggestions.candidates = vec![keytao_core::Candidate {
            text: "明天见".into(),
            ..keytao_core::Candidate::default()
        }];
        entrance.update(&suggestions, true, true, t0);
        assert!(!entrance.is_active());
        assert_eq!(entrance.sample(2.0, t0), None);

        // Card alone with Wayland embedded preedit (include_preedit=false) does not animate.
        let mut embedded_card_only = keytao_core::ImeState::empty();
        embedded_card_only.preedit = "nihk".into();
        embedded_card_only.cloud_start = Some(0);
        embedded_card_only.candidates = vec![keytao_core::Candidate {
            text: "你好世界".into(),
            ..keytao_core::Candidate::default()
        }];
        entrance.clear();
        entrance.update(&embedded_card_only, true, false, t0);
        assert!(!entrance.is_active());

        // Native panel appears, then AI card arrives above it -> starts 180 ms animation.
        let mut native_only = keytao_core::ImeState::empty();
        native_only.preedit = "nihk".into();
        native_only.candidates = vec![keytao_core::Candidate {
            text: "你好".into(),
            ..keytao_core::Candidate::default()
        }];
        entrance.clear();
        entrance.update(&native_only, true, true, t0);
        assert!(!entrance.is_active());

        let mut with_card = native_only.clone();
        with_card.cloud_start = Some(1);
        with_card.candidates.push(keytao_core::Candidate {
            text: "你好世界".into(),
            ..keytao_core::Candidate::default()
        });
        entrance.update(&with_card, true, true, t0);
        assert!(entrance.is_active());
        let start = entrance.sample(2.0, t0).expect("initial frame");
        assert!(start.0 > 0.0 && start.1 < 0.05);
        let mid = entrance
            .sample(2.0, t0 + std::time::Duration::from_millis(90))
            .expect("mid frame");
        assert!(mid.0 < start.0 && mid.1 > start.1 && mid.1 < 1.0);

        // At 180 ms, sample returns None and deactivates so event loops sleep at rest.
        assert_eq!(
            entrance.sample(2.0, t0 + std::time::Duration::from_millis(180)),
            None
        );
        assert!(!entrance.is_active());
    }

    #[test]
    fn card_entrance_expires_after_180ms_even_without_sample() {
        let past = std::time::Instant::now()
            .checked_sub(std::time::Duration::from_millis(250))
            .unwrap();
        let mut entrance = CardEntrance::default();
        let mut state = keytao_core::ImeState::empty();
        state.preedit = "nihk".into();
        state.cloud_start = Some(1);
        state.candidates = vec![
            keytao_core::Candidate {
                text: "你好".into(),
                ..keytao_core::Candidate::default()
            },
            keytao_core::Candidate {
                text: "你好世界".into(),
                ..keytao_core::Candidate::default()
            },
        ];
        entrance.update(&state, true, true, past);
        // Even if SHM slots stayed busy and sample() was never called, is_active()
        // must become false after 180 ms so the event loop never spins at 60 Hz.
        assert!(!entrance.is_active());
    }

    #[test]
    fn pointer_reposition_updates_hover_and_clears_stale_press() {
        use super::{PanelClick, PanelPointerState};
        let mut pointer = PanelPointerState::default();
        assert!(pointer.press(Some(PanelClick::Candidate(0))));
        assert_eq!(pointer.hovered, Some(PanelClick::Candidate(0)));
        assert_eq!(pointer.pressed, Some(PanelClick::Candidate(0)));

        // Moving to the same hit keeps the press intact (no spurious redraw).
        assert!(!pointer.reposition(Some(PanelClick::Candidate(0))));
        assert_eq!(pointer.pressed, Some(PanelClick::Candidate(0)));

        // Moving the panel so a different item sits under the resting pointer
        // updates hover and clears the stale press.
        assert!(pointer.reposition(Some(PanelClick::Candidate(1))));
        assert_eq!(pointer.hovered, Some(PanelClick::Candidate(1)));
        assert_eq!(pointer.pressed, None);

        // Moving the panel completely away clears hover too.
        assert!(pointer.reposition(None));
        assert_eq!(pointer.hovered, None);
        assert_eq!(pointer.pressed, None);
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
                let expected_top = theme.candidate.padding_y * scale;
                assert!(
                    word_top_gap >= (expected_top - 2.0 * scale).max(0.0)
                        && word_top_gap <= expected_top + font_size * scale * 0.25
                        && word_bottom_gap >= (expected_top - 2.0 * scale).max(0.0),
                    "candidate glyph baseline should sit at padding_y={expected_top} at scale={scale} font_size={font_size}: top_gap={word_top_gap}, bottom_gap={word_bottom_gap}"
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
    fn ai_card_renders_separate_boxes_dimming_corrections_and_hit_areas() {
        let Some(mut renderer) = load_font().and_then(|src| PanelRenderer::with_scale(src, 1.0))
        else {
            eprintln!("skipping AI card test: no CJK font found");
            return;
        };
        let mut theme = keytao_theme::ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.ui.embedded_composition = false;

        // 1) Loading-only pill (no candidates, no preedit)
        let mut loading_only = ImeState::empty();
        loading_only.prediction = true;
        loading_only.prediction_loading = true;
        let pill = renderer.render_panel(
            &loading_only,
            1920.0,
            &theme,
            true,
            false,
            false,
            PanelPointerState::default(),
            None,
        );
        assert!(pill.width > 0 && pill.height > 0 && pill.width < 80);
        assert_eq!(pill.box_rects.len(), 1);
        assert!(pill.hit_areas.candidates.is_empty());

        // 2) Composing + loading: native box below loading pill, no fake candidate.
        let mut base = ImeState::empty();
        base.preedit = "nihk".into();
        base.cursor = 4;
        base.candidates = vec![
            Candidate {
                text: "你好".into(),
                ..Candidate::default()
            },
            Candidate {
                text: "您好".into(),
                ..Candidate::default()
            },
        ];
        let mut comp_loading = base.clone();
        comp_loading.prediction_loading = true;
        let base_r = renderer.render_panel(
            &base,
            1920.0,
            &theme,
            true,
            false,
            false,
            PanelPointerState::default(),
            None,
        );
        let load_r = renderer.render_panel(
            &comp_loading,
            1920.0,
            &theme,
            true,
            false,
            false,
            PanelPointerState::default(),
            None,
        );
        assert_eq!(load_r.box_rects.len(), 2);
        assert!(load_r.height > base_r.height);
        assert_eq!(
            load_r.hit_areas.candidates.len(),
            base_r.hit_areas.candidates.len()
        );
        // Gap between the two boxes misses every candidate hit area.
        let native_box = load_r.box_rects[0];
        let card_box = load_r.box_rects[1];
        assert!(card_box.y + card_box.height < native_box.y);
        let gap_y = (card_box.y + card_box.height + native_box.y) * 0.5;
        assert_eq!(
            load_r
                .hit_areas
                .click_at((native_box.x + 8.0).into(), gap_y.into()),
            None
        );

        // 3) Composing + AI results: card above native, results win over loading,
        // hit areas return exact candidate.index for both boxes, and focusing AI dims native.
        let mut comp_ai = base.clone();
        comp_ai.cloud_start = Some(2);
        comp_ai.prediction_loading = true; // Rule 6: results win over loading
        comp_ai.candidates.push(Candidate {
            text: "你好世界".into(),
            ..Candidate::default()
        });
        comp_ai.candidates.push(Candidate {
            text: "你好朋友".into(),
            ..Candidate::default()
        });
        let comp_ai_r = renderer.render_panel(
            &comp_ai,
            1920.0,
            &theme,
            true,
            false,
            false,
            PanelPointerState::default(),
            None,
        );
        assert_eq!(comp_ai_r.box_rects.len(), 2);
        assert_eq!(comp_ai_r.hit_areas.candidates.len(), 4);
        for idx in 0..4 {
            let rect = comp_ai_r.hit_areas.candidates[idx];
            assert!(rect.width > 0.0 && rect.height > 0.0, "candidate {idx} has rect");
            assert_eq!(
                comp_ai_r.hit_areas.click_at(
                    (rect.x + rect.width * 0.5).into(),
                    (rect.y + rect.height * 0.5).into(),
                ),
                Some(PanelClick::Candidate(idx))
            );
        }
        // Card candidates sit above native candidates.
        assert!(comp_ai_r.hit_areas.candidates[2].y < comp_ai_r.hit_areas.candidates[0].y);

        // Rule 8: cloud_focused dims native candidate area while keeping card crisp.
        let mut comp_focused = comp_ai.clone();
        comp_focused.cloud_focused = true;
        comp_focused.highlighted_candidate_index = 2;
        let focused_r = renderer.render_panel(
            &comp_focused,
            1920.0,
            &theme,
            true,
            false,
            false,
            PanelPointerState::default(),
            None,
        );
        assert_ne!(focused_r.pixels, comp_ai_r.pixels);

        // 4) Desktop panel inputs (IBus / kimpanel) keep "Tab" comment unchanged.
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

        // 5) Inline correction (Rule 10) renders red strikethrough on wrong characters only,
        // and works across scales 1.0, 1.5, and 2.0.
        let mut correction = ImeState::empty();
        correction.prediction = true;
        correction.candidates = vec![Candidate {
            text: "我们明天去吃饭".into(),
            replace: Some("我门明天去吃反".into()),
            ..Candidate::default()
        }];
        for scale in [1.0_f32, 1.5, 2.0] {
            let mut r = PanelRenderer::with_scale(load_font().unwrap(), scale).unwrap();
            let out = r.render_panel(
                &correction,
                1920.0 * scale,
                &theme,
                true,
                true,
                false,
                PanelPointerState::default(),
                None,
            );
            assert_eq!(out.box_rects.len(), 1);
            assert_eq!(out.hit_areas.candidates.len(), 1);
            let red_pixels = out
                .pixels
                .chunks_exact(4)
                .filter(|px| px[2] > 200 && px[1] < 100 && px[0] < 100 && px[3] > 100)
                .count();
            assert!(
                red_pixels > 0,
                "expected red strikethrough pixels at scale={scale}"
            );
        }

        // 6) Wayland render returns logical box_rects: 2 for composing+AI, 0 for hints.
        let mut wl_renderer = PanelRenderer::with_scale(load_font().unwrap(), 2.0).unwrap();
        let wl_two = wl_renderer.render_wayland(
            Some(&comp_ai),
            false,
            2.0,
            1920.0,
            None,
            &theme,
            PanelPointerState::default(),
        );
        assert_eq!(wl_two.box_rects.len(), 2);
        for rect in &wl_two.box_rects {
            assert!(rect.width > 0.0 && rect.height > 0.0);
            assert!(rect.x + rect.width <= wl_two.logical_width as f32 + 1.0);
            assert!(rect.y + rect.height <= wl_two.logical_height as f32 + 1.0);
        }
        let wl_hint = wl_renderer.render_wayland(
            None,
            false,
            2.0,
            1920.0,
            Some("中"),
            &theme,
            PanelPointerState::default(),
        );
        assert!(wl_hint.box_rects.is_empty());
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
        // Shared synthetic thickening rule (ai_card::synthetic_bold_strength):
        // gentle 0.45 for missing Medium (500..600, found < wanted - 50),
        // full 1.0 for missing SemiBold/Bold (>= 600, found < wanted - 150),
        // 0.0 when a real face is close enough.
        assert_eq!(embolden_strength_for_weight(FontWeight::Light, 300), 0.0);
        assert_eq!(embolden_strength_for_weight(FontWeight::Regular, 400), 0.0);
        assert!(
            (embolden_strength_for_weight(FontWeight::Medium, 400)
                - ai_card::FREETYPE_SYNTHETIC_MEDIUM_STRENGTH)
                .abs()
                < 1e-5
        );
        assert_eq!(embolden_strength_for_weight(FontWeight::Medium, 500), 0.0);
        assert_eq!(embolden_strength_for_weight(FontWeight::SemiBold, 400), 1.0);
        assert_eq!(embolden_strength_for_weight(FontWeight::SemiBold, 500), 0.0);
        assert_eq!(embolden_strength_for_weight(FontWeight::SemiBold, 700), 0.0);
        assert_eq!(embolden_strength_for_weight(FontWeight::Bold, 400), 1.0);
        assert_eq!(embolden_strength_for_weight(FontWeight::Bold, 500), 1.0);
        assert_eq!(embolden_strength_for_weight(FontWeight::Bold, 600), 0.0);
        assert_eq!(embolden_strength_for_weight(FontWeight::Bold, 700), 0.0);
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
        assert_eq!(
            renderer.weight_faces.borrow()[&700]
                .theme_face
                .as_ref()
                .unwrap()
                .embolden_strength,
            0.0,
            "true Bold face must not be synthetically emboldened"
        );

        // Requesting Medium on a Regular-only TTC triggers gentle 0.45 thickening;
        // measured width equals the rasterized glyph advance, and a true Medium face
        // gets zero thickening (never thickened twice).
        let med_path = dir.join("regular-and-medium.ttc");
        std::fs::write(
            &med_path,
            build_test_ttc_with_weights(&[
                ("KeyTaoMediumFamily", 360, 40, 220, 400),
                ("KeyTaoMediumFamily", 420, 35, 280, 500),
            ]),
        )
        .expect("write medium ttc");
        theme.font.weight = FontWeight::Medium;
        let (_, synth_med_w, _, _) = renderer.render_themed(&state, 1920.0, &theme, false);
        assert!(
            (renderer.weight_faces.borrow()[&500]
                .theme_face
                .as_ref()
                .unwrap()
                .embolden_strength
                - ai_card::FREETYPE_SYNTHETIC_MEDIUM_STRENGTH)
                .abs()
                < 1e-5,
            "missing Medium face must use FreeType synthetic Medium thickening"
        );
        assert!(synth_med_w >= reg_w);
        let measured = renderer.text_width_weighted("A", 34.0, FontWeight::Medium);
        let drawn_adv = renderer
            .layout_glyph('A', 34.0, FontWeight::Medium)
            .expect("layout A")
            .advance;
        assert!((measured - drawn_adv).abs() < 1e-4);

        theme.font.effective_family = Some("KeyTaoMediumFamily".into());
        theme.font.effective_file = Some(med_path.to_string_lossy().into_owned());
        theme.font.effective_index = 0;
        theme.font.weight = FontWeight::Medium;
        let _ = renderer.render_themed(&state, 1920.0, &theme, false);
        assert_eq!(
            renderer.weight_faces.borrow()[&500]
                .theme_face
                .as_ref()
                .unwrap()
                .embolden_strength,
            0.0,
            "true Medium face must not be synthetically thickened"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn regular_and_bold_produce_different_ink_for_default_and_imported_fonts() {
        let glyph_ink = |renderer: &PanelRenderer, ch: char, weight: FontWeight| -> u64 {
            renderer
                .rasterize_glyph(ch, 28.0, weight)
                .expect("rasterize glyph")
                .bitmap
                .iter()
                .map(|&a| u64::from(a))
                .sum()
        };

        // 1. Default font: regular vs bold produce different panel pixels and more glyph ink.
        if let Some(source) = load_font() {
            let mut renderer = PanelRenderer::with_scale(source, 1.0).expect("build renderer");
            let mut theme = keytao_theme::ResolvedImeTheme::default();
            theme.panel.shadow = false;
            let mut state = ImeState::empty();
            state.candidates = vec![Candidate {
                text: "你好".into(),
                ..Candidate::default()
            }];

            theme.font.weight = FontWeight::Regular;
            let (reg_pixels, _, _, _) = renderer.render_themed(&state, 1920.0, &theme, false);
            let reg_ink = glyph_ink(&renderer, '好', FontWeight::Regular);

            theme.font.weight = FontWeight::Bold;
            let (bold_pixels, _, _, _) = renderer.render_themed(&state, 1920.0, &theme, false);
            let bold_ink = glyph_ink(&renderer, '好', FontWeight::Bold);

            assert_ne!(reg_pixels, bold_pixels, "default font bold panel must differ from regular");
            assert!(
                bold_ink > reg_ink,
                "default font bold ink {bold_ink} <= regular ink {reg_ink}"
            );
        }

        // 2. Imported font: regular vs bold produce different panel pixels and more glyph ink.
        let dir = test_temp_dir("weight-ink");
        let ttc_path = dir.join("imported-ink.ttc");
        std::fs::write(
            &ttc_path,
            build_test_ttc_with_weights(&[
                ("KeyTaoInkFamily", 360, 40, 220, 400),
                ("KeyTaoInkFamily", 920, 20, 880, 700),
            ]),
        )
        .expect("write weight ink ttc");

        let mut renderer = PanelRenderer::with_scale(
            FontSource {
                path: ttc_path.to_string_lossy().into_owned(),
                index: 0,
                allow_weight_lookup: false,
            },
            1.0,
        )
        .expect("build imported renderer");
        let mut theme = keytao_theme::ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.font.effective_family = Some("KeyTaoInkFamily".into());
        theme.font.effective_file = Some(ttc_path.to_string_lossy().into_owned());
        theme.font.effective_index = 0;
        let mut state = ImeState::empty();
        state.candidates = vec![Candidate {
            text: "A".into(),
            ..Candidate::default()
        }];

        theme.font.weight = FontWeight::Regular;
        let (reg_pixels, _, _, _) = renderer.render_themed(&state, 1920.0, &theme, false);
        let reg_ink = glyph_ink(&renderer, 'A', FontWeight::Regular);

        theme.font.weight = FontWeight::Bold;
        let (bold_pixels, _, _, _) = renderer.render_themed(&state, 1920.0, &theme, false);
        let bold_ink = glyph_ink(&renderer, 'A', FontWeight::Bold);

        assert_ne!(reg_pixels, bold_pixels, "imported font bold panel must differ from regular");
        assert!(
            bold_ink > reg_ink,
            "imported font bold ink {bold_ink} <= regular ink {reg_ink}"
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
        let (pixels, width, _, areas) = renderer.render_themed(&state, 1920.0, &theme, false);
        let next = areas.next_page.expect("next page button");
        assert!(
            next.height >= 24.0_f32 * 1.3 - 0.5,
            "expected nav button height >= font_size * 1.3, got {}",
            next.height
        );
        // Vector chevron draws centered visible pixels without loading an extra font weight.
        let mut ink = 0usize;
        for y in next.y.floor() as u32..(next.y + next.height).ceil() as u32 {
            for x in next.x.floor() as u32..(next.x + next.width).ceil() as u32 {
                let idx = (y as usize * width as usize + x as usize) * 4;
                if pixels.get(idx + 3).copied().unwrap_or(0) > 0
                    && pixels[idx] != theme.panel.background.blue
                {
                    ink += 1;
                }
            }
        }
        assert!(ink > 20, "expected visible vector chevron pixels, got {ink}");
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
        let caret_color = ai_card::effective_preedit_caret_color(foreground);
        for (text, caret_index) in [("|ab", 0), ("a||b", 1), ("a||b", 2), ("ab|", 2), ("中|文", 1)] {
            let mut original = Pixmap::new(200, 40).unwrap();
            original.fill(Color::from_rgba8(248, 250, 255, 255));
            let mut muted = original.clone();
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
                Some((caret_index, caret_color)),
            );
            let prefix: String = text.chars().take(caret_index).collect();
            let slot_x = 4.0 + renderer.text_width_weighted(&prefix, 24.0, FontWeight::Regular);
            let slot_w = renderer.text_width_weighted("|", 24.0, FontWeight::Regular);
            let mut changed = 0usize;
            for (idx, (orig_px, muted_px)) in original
                .data()
                .chunks_exact(4)
                .zip(muted.data().chunks_exact(4))
                .enumerate()
            {
                if orig_px != muted_px {
                    changed += 1;
                    let px_x = (idx % 200) as f32;
                    assert!(
                        px_x >= slot_x.floor() - 1.0 && px_x <= (slot_x + slot_w).ceil() + 1.0,
                        "caret mutated pixel x={px_x} outside caret slot [{slot_x}..{}] for {text:?}@{caret_index}",
                        slot_x + slot_w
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

    enum FixtureJson {
        Null,
        Bool(bool),
        Int(i64),
        Str(String),
        Arr(Vec<FixtureJson>),
        Obj(Vec<(String, FixtureJson)>),
    }

    impl FixtureJson {
        fn field(&self, key: &str) -> Option<&FixtureJson> {
            match self {
                FixtureJson::Obj(entries) => entries.iter().find(|(k, _)| k == key).map(|(_, v)| v),
                _ => None,
            }
        }
        fn as_str(&self) -> Option<&str> {
            match self {
                FixtureJson::Str(s) => Some(s.as_str()),
                _ => None,
            }
        }
        fn as_bool(&self) -> Option<bool> {
            match self {
                FixtureJson::Bool(b) => Some(*b),
                _ => None,
            }
        }
        fn as_usize(&self) -> Option<usize> {
            match self {
                FixtureJson::Int(n) if *n >= 0 => Some(*n as usize),
                _ => None,
            }
        }
        fn as_arr(&self) -> Option<&[FixtureJson]> {
            match self {
                FixtureJson::Arr(items) => Some(items.as_slice()),
                _ => None,
            }
        }
    }

    fn parse_fixture_json(input: &str) -> FixtureJson {
        let bytes = input.as_bytes();
        let mut i = 0usize;
        fn skip_ws(b: &[u8], i: &mut usize) {
            while *i < b.len() && b[*i].is_ascii_whitespace() {
                *i += 1;
            }
        }
        fn parse_str(b: &[u8], i: &mut usize) -> String {
            assert_eq!(b[*i], b'"');
            *i += 1;
            let mut out = String::new();
            while *i < b.len() {
                let c = b[*i];
                *i += 1;
                if c == b'"' {
                    return out;
                }
                if c == b'\\' {
                    let esc = b[*i];
                    *i += 1;
                    match esc {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        other => panic!("unsupported JSON escape: {}", other as char),
                    }
                } else {
                    let start = *i - 1;
                    let s = std::str::from_utf8(&b[start..]).expect("valid utf-8 in fixture");
                    let ch = s.chars().next().unwrap();
                    out.push(ch);
                    *i = start + ch.len_utf8();
                }
            }
            panic!("unterminated JSON string");
        }
        fn parse_val(b: &[u8], i: &mut usize) -> FixtureJson {
            skip_ws(b, i);
            match b[*i] {
                b'"' => FixtureJson::Str(parse_str(b, i)),
                b'{' => {
                    *i += 1;
                    let mut entries = Vec::new();
                    loop {
                        skip_ws(b, i);
                        if b[*i] == b'}' {
                            *i += 1;
                            return FixtureJson::Obj(entries);
                        }
                        let key = parse_str(b, i);
                        skip_ws(b, i);
                        assert_eq!(b[*i], b':');
                        *i += 1;
                        let val = parse_val(b, i);
                        entries.push((key, val));
                        skip_ws(b, i);
                        if b[*i] == b',' {
                            *i += 1;
                        }
                    }
                }
                b'[' => {
                    *i += 1;
                    let mut items = Vec::new();
                    loop {
                        skip_ws(b, i);
                        if b[*i] == b']' {
                            *i += 1;
                            return FixtureJson::Arr(items);
                        }
                        items.push(parse_val(b, i));
                        skip_ws(b, i);
                        if b[*i] == b',' {
                            *i += 1;
                        }
                    }
                }
                b't' => {
                    assert!(&b[*i..].starts_with(b"true"));
                    *i += 4;
                    FixtureJson::Bool(true)
                }
                b'f' => {
                    assert!(&b[*i..].starts_with(b"false"));
                    *i += 5;
                    FixtureJson::Bool(false)
                }
                b'n' => {
                    assert!(&b[*i..].starts_with(b"null"));
                    *i += 4;
                    FixtureJson::Null
                }
                _ => {
                    let start = *i;
                    if b[*i] == b'-' {
                        *i += 1;
                    }
                    while *i < b.len() && b[*i].is_ascii_digit() {
                        *i += 1;
                    }
                    let num = std::str::from_utf8(&b[start..*i])
                        .unwrap()
                        .parse::<i64>()
                        .unwrap();
                    FixtureJson::Int(num)
                }
            }
        }
        parse_val(bytes, &mut i)
    }

    fn load_shared_panel_scenes() -> Vec<(String, ImeState)> {
        let raw = include_str!("../../keytao-theme/fixtures/panel_scenes.json");
        let root = parse_fixture_json(raw);
        root.as_arr()
            .expect("panel_scenes.json root array")
            .iter()
            .map(|entry| {
                let name = entry
                    .field("name")
                    .and_then(FixtureJson::as_str)
                    .expect("scene name")
                    .to_string();
                let st = entry.field("state").expect("scene state");
                let mut state = ImeState::empty();
                state.preedit = st
                    .field("preedit")
                    .and_then(FixtureJson::as_str)
                    .unwrap_or("")
                    .to_string();
                state.commit_preview = st
                    .field("commit_preview")
                    .and_then(FixtureJson::as_str)
                    .unwrap_or("")
                    .to_string();
                state.cursor = st.field("cursor").and_then(FixtureJson::as_usize).unwrap_or(0);
                state.sel_start = st
                    .field("sel_start")
                    .and_then(FixtureJson::as_usize)
                    .unwrap_or(0);
                state.sel_end = st
                    .field("sel_end")
                    .and_then(FixtureJson::as_usize)
                    .unwrap_or(0);
                state.candidates = st
                    .field("candidates")
                    .and_then(FixtureJson::as_arr)
                    .unwrap_or(&[])
                    .iter()
                    .map(|cand| Candidate {
                        text: cand
                            .field("text")
                            .and_then(FixtureJson::as_str)
                            .unwrap_or("")
                            .to_string(),
                        comment: cand
                            .field("comment")
                            .and_then(FixtureJson::as_str)
                            .map(str::to_string),
                        replace: cand
                            .field("replace")
                            .and_then(FixtureJson::as_str)
                            .map(str::to_string),
                        delete_chars: cand
                            .field("delete_chars")
                            .and_then(FixtureJson::as_usize),
                        replace_tail: cand
                            .field("replace_tail")
                            .and_then(FixtureJson::as_str)
                            .map(str::to_string),
                        ..Candidate::default()
                    })
                    .collect();
                state.prediction = st
                    .field("prediction")
                    .and_then(FixtureJson::as_bool)
                    .unwrap_or(false);
                state.prediction_loading = st
                    .field("prediction_loading")
                    .and_then(FixtureJson::as_bool)
                    .unwrap_or(false);
                state.cloud_start = st.field("cloud_start").and_then(FixtureJson::as_usize);
                state.cloud_focused = st
                    .field("cloud_focused")
                    .and_then(FixtureJson::as_bool)
                    .unwrap_or(false);
                state.highlighted_candidate_index = st
                    .field("highlighted_candidate_index")
                    .and_then(FixtureJson::as_usize)
                    .unwrap_or(0);
                state.page_size = st
                    .field("page_size")
                    .and_then(FixtureJson::as_usize)
                    .unwrap_or(5);
                state.page = st.field("page").and_then(FixtureJson::as_usize).unwrap_or(0);
                state.is_last_page = st
                    .field("is_last_page")
                    .and_then(FixtureJson::as_bool)
                    .unwrap_or(true);
                state.committed = st
                    .field("committed")
                    .and_then(FixtureJson::as_str)
                    .map(str::to_string);
                state.delete_before = st
                    .field("delete_before")
                    .and_then(FixtureJson::as_usize)
                    .unwrap_or(0);
                state.select_keys = st
                    .field("select_keys")
                    .and_then(FixtureJson::as_str)
                    .map(str::to_string);
                state.ascii_mode = st
                    .field("ascii_mode")
                    .and_then(FixtureJson::as_bool)
                    .unwrap_or(false);
                state.chord_composer = st
                    .field("chord_composer")
                    .and_then(FixtureJson::as_bool)
                    .unwrap_or(false);
                state.schema_id = st
                    .field("schema_id")
                    .and_then(FixtureJson::as_str)
                    .unwrap_or("keytao")
                    .to_string();
                state.schema_name = st
                    .field("schema_name")
                    .and_then(FixtureJson::as_str)
                    .unwrap_or("键道")
                    .to_string();
                (name, state)
            })
            .collect()
    }

    #[test]
    fn panel_pictures() {
        let scenes = load_shared_panel_scenes();
        assert_eq!(scenes.len(), 10, "expected 10 shared panel scenes");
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

    #[test]
    fn x11_onscreen_picture() {
        let Ok(out_path) = std::env::var("KEYTAO_XVFB_SHOT") else {
            return;
        };
        let out_path = out_path.trim();
        if out_path.is_empty() {
            return;
        }
        use x11rb::protocol::xproto::{
            ChangeWindowAttributesAux, CreateGCAux, Rectangle,
        };
        let (conn, screen_num) = RustConnection::connect(None).expect("connect to Xvfb DISPLAY");
        let screen = &conn.setup().roots[screen_num];
        let root = screen.root;
        let sw = screen.width_in_pixels;
        let sh = screen.height_in_pixels;

        // Paint a distinct slate desktop background and a red caret bar at (540, 220).
        conn.change_window_attributes(
            root,
            &ChangeWindowAttributesAux::new().background_pixel(0x00C8D6E5),
        )
        .expect("set root bg");
        conn.clear_area(false, root, 0, 0, sw, sh)
            .expect("clear root");
        let gc = conn.generate_id().expect("gen root gc");
        conn.create_gc(gc, root, &CreateGCAux::new().foreground(0x00E53935))
            .expect("create root gc");
        let anchor = CursorAnchor {
            x: 540,
            y: 220,
            height: 24,
        };
        conn.poly_fill_rectangle(
            root,
            gc,
            &[Rectangle {
                x: anchor.x as i16,
                y: anchor.y as i16,
                width: 2,
                height: anchor.height as u16,
            }],
        )
        .expect("draw caret marker");
        conn.flush().expect("flush root");

        let scenes = load_shared_panel_scenes();
        let (_, state) = scenes
            .iter()
            .find(|(name, _)| name == "ai-wrapped")
            .expect("ai-wrapped scene");
        let mut panel = X11OverlayPanel::new().expect("create X11OverlayPanel");
        panel.show(state, anchor);
        thread::sleep(Duration::from_millis(220));
        // Second show settles the 180 ms entrance animation to resting opacity 1.0.
        panel.show(state, anchor);
        thread::sleep(Duration::from_millis(120));

        let reply = conn
            .get_image(ImageFormat::Z_PIXMAP, root, 0, 0, sw, sh, u32::MAX)
            .expect("get_image request")
            .reply()
            .expect("get_image reply");
        let mut rgba = reply.data;
        for px in rgba.chunks_exact_mut(4) {
            px.swap(0, 2); // BGRX -> RGBX
            px[3] = 255;
        }
        let pixmap = Pixmap::from_vec(
            rgba,
            IntSize::from_wh(u32::from(sw), u32::from(sh)).expect("valid screen size"),
        )
        .expect("wrap root image");
        pixmap.save_png(out_path).expect("save Xvfb screen PNG");
    }

    #[test]
    fn review_f6_n1_n2_f4_regressions() {
        let Some(source) = load_font() else {
            eprintln!("skipping review regression tests: no CJK font found");
            return;
        };
        let mut renderer = PanelRenderer::with_scale(source.clone(), 2.0).unwrap();
        let mut theme = keytao_theme::ResolvedImeTheme::default();
        theme.ui.embedded_composition = false;
        let mut state = ImeState::empty();
        state.preedit = "nihk".into();
        state.cloud_start = Some(1);
        state.candidates = vec![
            Candidate {
                text: "你好".into(),
                ..Candidate::default()
            },
            Candidate {
                text: "你好世界".into(),
                ..Candidate::default()
            },
        ];

        // F6: zero and extreme scales are clamped safely without u32::MAX or panic.
        let zero_wl = renderer.render_wayland(
            Some(&state),
            false,
            0.0,
            1920.0,
            None,
            &theme,
            PanelPointerState::default(),
        );
        assert!(
            zero_wl.width > 0 && zero_wl.width <= 4096 && zero_wl.logical_width <= 4096,
            "zero scale produced unsafe buffer {}x{} (logical {}x{})",
            zero_wl.width,
            zero_wl.height,
            zero_wl.logical_width,
            zero_wl.logical_height
        );
        let huge_wl = renderer.render_wayland(
            Some(&state),
            false,
            10_000.0,
            1920.0,
            None,
            &theme,
            PanelPointerState::default(),
        );
        assert!(
            huge_wl.width > 0 && huge_wl.width <= 16_384 && huge_wl.height <= 16_384,
            "huge scale produced unsafe buffer {}x{}",
            huge_wl.width,
            huge_wl.height
        );

        // N1: empty render (prediction=true, preedit non-empty, no candidates) returns 0x0.
        let mut empty_pred = ImeState::empty();
        empty_pred.prediction = true;
        empty_pred.preedit = "x".into();
        let empty_wl = renderer.render_wayland(
            Some(&empty_pred),
            false,
            2.0,
            1920.0,
            None,
            &theme,
            PanelPointerState::default(),
        );
        assert_eq!(
            (empty_wl.width, empty_wl.height, empty_wl.logical_width),
            (0, 0, 0),
            "empty render must return 0x0 so Wayland hides the surface"
        );

        // N2: non-composited X11 entrance must not expose a [0,0,0,0] strip inside card box.
        let mut non_comp = PanelRenderer::new_x11(source.clone(), false).unwrap();
        let rendered = non_comp.render_panel(
            &state,
            1920.0,
            &theme,
            true,
            true,
            false,
            PanelPointerState::default(),
            Some((12.0, 0.0)),
        );
        assert_eq!(rendered.box_rects.len(), 2);
        let card = rendered.box_rects[1];
        let probe_x = (card.x + card.width * 0.5) as usize;
        let probe_y = (card.y + 3.0) as usize;
        let px_idx = (probe_y * rendered.width as usize + probe_x) * 4;
        assert!(
            rendered.pixels[px_idx + 3] > 200,
            "non-composited card top strip must not be transparent/black: {:?}",
            &rendered.pixels[px_idx..px_idx + 4]
        );

        // F4: tall vertical list + AI card on 1920x1080@2x with caret at y=500, h=40
        // must not cover the caret line [500, 540].
        let mut vert_theme = theme.clone();
        vert_theme.panel.orientation = PanelOrientation::Vertical;
        let mut tall = ImeState::empty();
        tall.preedit = "nihk".into();
        tall.cloud_start = Some(8);
        for i in 0..8 {
            tall.candidates.push(Candidate {
                text: format!("候选词{i}"),
                ..Candidate::default()
            });
        }
        tall.candidates.push(Candidate {
            text: "你好世界欢迎来到键道输入法".into(),
            ..Candidate::default()
        });
        let mut r2 = PanelRenderer::with_scale(source, 2.0).unwrap();
        let monitor = MonitorRect {
            x: 0,
            y: 0,
            width: 1920,
            height: 1080,
        };
        let avail_body = x11_available_panel_body_height(
            500,
            540,
            monitor,
            8,
            r2.panel_shadow_inset(),
            r2.screen_margin(),
        );
        let out = r2.render_panel_in_bounds(
            &tall,
            monitor.width as f32,
            Some(avail_body),
            &vert_theme,
            true,
            true,
            false,
            PanelPointerState::default(),
            None,
        );
        let (wx, wy) = x11_panel_position_with_options(
            (400, 500),
            40,
            (out.width, out.height),
            out.shadow_inset,
            out.native_offset_x,
            false,
            monitor,
            r2.screen_margin(),
            8,
        );
        let body_top = wy + out.shadow_inset;
        let body_bottom = wy + out.height as i32 - out.shadow_inset;
        let covers_caret = body_top < 540 && body_bottom > 500;
        assert!(
            !covers_caret,
            "panel body [{body_top}..{body_bottom}] at x={wx} covers caret [500..540] (total_h={} inset={})",
            out.height,
            out.shadow_inset
        );
    }

    #[test]
    fn preedit_latin_spacing_is_even_without_artificial_narrow_floor() {
        let Some(source) = load_font() else {
            return;
        };
        let renderer = PanelRenderer::with_scale(source, 2.0).unwrap();
        let mut pm = Pixmap::new(160, 48).unwrap();
        pm.fill(Color::from_rgba8(255, 255, 255, 255));
        renderer.draw_text_weighted(
            &mut pm,
            "nihk",
            12.0,
            34.0,
            [22, 29, 46, 255],
            26.0,
            FontWeight::Medium,
        );
        // Find inked column runs for n, i, h, k.
        let w = pm.width() as usize;
        let h = pm.height() as usize;
        let data = pm.data();
        let mut runs: Vec<(usize, usize)> = Vec::new();
        let mut start = None;
        for x in 0..w {
            let hit = (0..h).any(|y| {
                let o = (y * w + x) * 4;
                data[o] < 220 || data[o + 1] < 220 || data[o + 2] < 220
            });
            match (hit, start) {
                (true, None) => start = Some(x),
                (false, Some(s)) => {
                    runs.push((s, x - 1));
                    start = None;
                }
                _ => {}
            }
        }
        assert_eq!(runs.len(), 4, "expected 4 letter runs in 'nihk', got {runs:?}");
        let gap_ni = runs[1].0.saturating_sub(runs[0].1 + 1);
        let gap_ih = runs[2].0.saturating_sub(runs[1].1 + 1);
        let gap_hk = runs[3].0.saturating_sub(runs[2].1 + 1);
        assert!(
            gap_ih <= gap_ni + 2 && gap_ih <= gap_hk + 2,
            "gap between 'i' and 'h' ({gap_ih}) must stay even with n-i ({gap_ni}) and h-k ({gap_hk}); runs={runs:?}"
        );
    }

    #[test]
    fn preferred_collection_index_wins_over_zero() {
        let dir = test_temp_dir("preferred_idx");
        let ttc_path = dir.join("two-faces.ttc");
        std::fs::write(
            &ttc_path,
            build_test_ttc_with_weights(&[
                ("FaceZero", 360, 40, 220, 400),
                ("FaceOne", 920, 20, 880, 400),
            ]),
        )
        .expect("write ttc");
        let path_str = ttc_path.to_str().unwrap();
        let picked = load_font_source_with_samples(path_str, Some(1), &['A'])
            .expect("should load face 1");
        assert_eq!(
            picked.index, 1,
            "preferred index 1 must win over index 0 (got {})",
            picked.index
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn collection_opened_by_path_picks_cjk_sc_face() {
        let dir = test_temp_dir("cjk_sc_path");
        let ttc_path = dir.join("fake-noto-cjk.ttc");
        std::fs::write(
            &ttc_path,
            build_test_ttc_with_weights(&[
                ("Fake Sans CJK JP", 360, 40, 220, 400),
                ("Fake Sans CJK KR", 400, 40, 260, 400),
                ("Fake Sans CJK SC", 920, 20, 880, 400),
            ]),
        )
        .expect("write fake cjk ttc");
        let picked = load_font_source_with_samples(ttc_path.to_str().unwrap(), None, &['A'])
            .expect("should load SC face from path");
        assert_eq!(
            picked.index, 2,
            "collection opened by path without preferred index must pick the 'CJK SC' face by name (got index {})",
            picked.index
        );
        let _ = std::fs::remove_dir_all(&dir);

        // Also verify real system NotoSansCJK-Regular.ttc and -Bold.ttc when present.
        let lib = Library::init().expect("ft init");
        for path in [
            "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc",
        ] {
            if !StdPath::new(path).exists() {
                continue;
            }
            let src = load_font_source(path, None).expect("load noto cjk by path");
            let face = lib.new_face(&src.path, src.index).expect("open picked face");
            let family = face.family_name().unwrap_or_default();
            assert!(
                family.trim().ends_with("CJK SC"),
                "expected CJK SC face for {path}, got index={} family={family:?}",
                src.index
            );
        }
    }

    #[test]
    fn panel_renders_simplified_chinese_men_glyph_in_regular_and_bold() {
        let Some(source) = load_font() else {
            return;
        };
        let lib = Library::init().expect("ft init");
        let renderer = PanelRenderer::with_scale(source, 2.0).expect("build renderer");
        for (weight, noto_path) in [
            (
                FontWeight::Regular,
                "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
            ),
            (
                FontWeight::Bold,
                "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc",
            ),
        ] {
            if !StdPath::new(noto_path).exists() {
                continue;
            }
            // Locate SC face (by family name) and JP face (face 0) in Noto CJK.
            let mut sc_index = None;
            for idx in 0..MAX_COLLECTION_FACES {
                if let Ok(face) = lib.new_face(noto_path, idx) {
                    if face
                        .family_name()
                        .as_deref()
                        .is_some_and(|n| n.trim().ends_with("CJK SC"))
                    {
                        sc_index = Some(idx);
                        break;
                    }
                }
            }
            let Some(sc_index) = sc_index else { continue };
            let sc_face = lib.new_face(noto_path, sc_index).expect("sc face");
            let jp_face = lib.new_face(noto_path, 0).expect("jp face");
            let sc_gid = sc_face.get_char_index('门' as usize).expect("sc 门 gid");
            let jp_gid = jp_face.get_char_index('门' as usize).expect("jp 门 gid");
            assert_ne!(sc_gid, jp_gid, "Noto SC and JP must use distinct glyph ids for 门");

            renderer.ensure_weight_faces(weight);
            let faces = renderer.weight_faces.borrow();
            let entry = faces.get(&font_weight_css(weight)).expect("weight entry");
            let loaded = entry
                .theme_face
                .as_ref()
                .or(entry.default_face.as_ref())
                .expect("loaded face");
            let panel_gid = loaded.face.get_char_index('门' as usize).expect("panel 门 gid");
            let panel_family = loaded.face.family_name().unwrap_or_default();
            assert_eq!(
                panel_gid, sc_gid,
                "panel {weight:?} drew 门 with gid={panel_gid} (family={panel_family:?}), expected SC gid={sc_gid} (JP gid={jp_gid})"
            );
        }
    }

    #[test]
    fn unnumbered_card_option_preserves_inline_gap_like_macos() {
        let Some(source) = load_font() else {
            return;
        };
        let mut renderer = PanelRenderer::with_scale(source, 2.0).expect("build renderer");
        let theme = keytao_theme::ResolvedImeTheme::default();
        let mut state = ImeState::empty();
        state.prediction = true;
        // 10 items so item 10 (index 9) has an empty label ("").
        for i in 0..10 {
            state.candidates.push(Candidate {
                text: format!("测试词{i}"),
                ..Candidate::default()
            });
        }
        let rendered = renderer.render_panel(
            &state,
            1920.0,
            &theme,
            false,
            true,
            false,
            PanelPointerState::default(),
            None,
        );
        assert_eq!(rendered.hit_areas.candidates.len(), 10);
        let r9 = rendered.hit_areas.candidates[9];
        // Measure the inked left edge of item 10's text inside r9.
        let w = rendered.width as usize;
        let bg_off = ((r9.y as usize + 4) * w + (r9.x as usize + 4)) * 4;
        let bg = &rendered.pixels[bg_off..bg_off + 4];
        let mut first_ink_x = None;
        for px in (r9.x.floor() as usize)..(r9.x + r9.width).ceil() as usize {
            let hit = ((r9.y.floor() as usize + 6)..(r9.y + r9.height).ceil() as usize - 6).any(|py| {
                let o = (py * w + px) * 4;
                let p = &rendered.pixels[o..o + 4];
                (p[0] as i32 - bg[0] as i32).abs()
                    + (p[1] as i32 - bg[1] as i32).abs()
                    + (p[2] as i32 - bg[2] as i32).abs()
                    > 60
            });
            if hit {
                first_ink_x = Some(px as f32);
                break;
            }
        }
        let scaled = renderer.scale_theme_for_ai_card(&theme);
        let card_theme = ai_card::card_theme(&scaled, 2.0);
        let expected_left = r9.x + card_theme.candidate.padding_x + card_theme.candidate.inline_gap;
        let ink_x = first_ink_x.expect("item 10 should draw text");
        assert!(
            ink_x >= expected_left - 2.0,
            "unnumbered card item text starts at {ink_x}, expected >= {expected_left} (rect.x={}, pad_x={}, inline_gap={})",
            r9.x,
            card_theme.candidate.padding_x,
            card_theme.candidate.inline_gap
        );
    }

    #[test]
    fn no_fontconfig_bold_uses_bold_ttc_when_present() {
        let regular_path = "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc";
        let bold_path = "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc";
        if !std::path::Path::new(regular_path).exists() || !std::path::Path::new(bold_path).exists()
        {
            return;
        }
        // Simulate load_font() falling back to PATHS when fontconfig is absent.
        let source = load_font_source(regular_path, None).expect("load regular Noto CJK");
        assert!(!source.allow_weight_lookup);
        let renderer = PanelRenderer::with_scale(source, 2.0).expect("build renderer");
        let loaded = renderer
            .load_default_face_for_weight(FontWeight::Bold)
            .expect("bold face");
        assert_eq!(
            loaded.embolden_strength, 0.0,
            "without fontconfig, Bold should load NotoSansCJK-Bold.ttc instead of synthetically emboldening Regular (style={:?})",
            loaded.face.style_name()
        );
        assert_eq!(loaded.face.style_name().as_deref(), Some("Bold"));
    }

    #[test]
    fn direct_path_collection_recognizes_source_han_and_noto_sans_sc() {
        let noto_path = "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc";
        if !std::path::Path::new(noto_path).exists() {
            return;
        }
        // Build temporary TTC copies where the SC face is named "Noto Sans SC" or
        // "Source Han Sans SC" (preserving exact byte length inside the OpenType
        // name table by replacing same-length ASCII/UTF-16BE names).
        let orig = std::fs::read(noto_path).expect("read NotoSansCJK-Regular.ttc");
        let patch_name = |data: &[u8], from: &str, to: &str| -> Vec<u8> {
            assert_eq!(from.len(), to.len(), "in-place patch needs equal ASCII length");
            let mut out = data.to_vec();
            let from_b = from.as_bytes();
            let to_b = to.as_bytes();
            let mut i = 0;
            while i + from_b.len() <= out.len() {
                if &out[i..i + from_b.len()] == from_b {
                    out[i..i + from_b.len()].copy_from_slice(to_b);
                    i += from_b.len();
                } else {
                    i += 1;
                }
            }
            let from_u16: Vec<u8> = from.encode_utf16().flat_map(u16::to_be_bytes).collect();
            let to_u16: Vec<u8> = to.encode_utf16().flat_map(u16::to_be_bytes).collect();
            let mut j = 0;
            while j + from_u16.len() <= out.len() {
                if &out[j..j + from_u16.len()] == from_u16.as_slice() {
                    out[j..j + from_u16.len()].copy_from_slice(&to_u16);
                    j += from_u16.len();
                } else {
                    j += 1;
                }
            }
            out
        };
        let lib = Library::init().expect("freetype");
        let dir = std::env::temp_dir().join(format!("keytao-sc-name-test-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);

        // Rename "Noto Sans CJK SC" (16) -> "    Noto Sans SC" (16, trimmed = "Noto Sans SC")
        // and "Noto Sans Mono CJK SC" (21) -> "   Source Han Sans SC" (21, trimmed = "Source Han Sans SC")
        // while renaming face 2 in the second test so only "Source Han Sans SC" matches SC!
        let noto_sc_bytes = patch_name(&orig, "Noto Sans CJK SC", "    Noto Sans SC");
        let noto_sc_bytes = patch_name(&noto_sc_bytes, "Noto Sans Mono CJK SC", "Noto Sans Mono CJK XX");
        let noto_sc_file = dir.join("NotoSansSC-Test.ttc");
        std::fs::write(&noto_sc_file, &noto_sc_bytes).unwrap();
        let src1 = load_font_source(noto_sc_file.to_str().unwrap(), None).expect("load Noto Sans SC");
        let f1 = lib.new_face(&src1.path, src1.index).unwrap();
        assert_eq!(
            f1.family_name().as_deref().map(str::trim),
            Some("Noto Sans SC"),
            "direct path must select Noto Sans SC instead of JP face 0 (got index={} family={:?})",
            src1.index,
            f1.family_name()
        );

        let shs_bytes = patch_name(&orig, "Noto Sans CJK SC", "Noto Sans CJK XX");
        let shs_bytes = patch_name(&shs_bytes, "Noto Sans Mono CJK SC", "   Source Han Sans SC");
        let shs_file = dir.join("SourceHanSansSC-Test.ttc");
        std::fs::write(&shs_file, &shs_bytes).unwrap();
        let src2 = load_font_source(shs_file.to_str().unwrap(), None).expect("load Source Han Sans SC");
        let f2 = lib.new_face(&src2.path, src2.index).unwrap();
        assert_eq!(
            f2.family_name().as_deref().map(str::trim),
            Some("Source Han Sans SC"),
            "direct path must select Source Han Sans SC instead of JP face 0 (got index={} family={:?})",
            src2.index,
            f2.family_name()
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn x11_available_panel_body_height_respects_screen_margin() {
        let monitor = MonitorRect {
            x: 0,
            y: 0,
            width: 1920,
            height: 1080,
        };
        // Caret at [500..540], caret_gap=8, shadow_inset=0, screen_margin=16.
        // Below room inside margin: (1080 - 16) - 540 - 8 - 0 = 516.
        // Without subtracting screen_margin it would return 532, touching the bottom edge.
        let avail = x11_available_panel_body_height(500, 540, monitor, 8, 0, 16);
        assert_eq!(avail, 516.0);
        // Symmetric check above caret: caret at [540..580], above = 540 - 16 - 8 - 0 = 516.
        let avail_above = x11_available_panel_body_height(540, 580, monitor, 8, 0, 16);
        assert_eq!(avail_above, 516.0);
    }

    #[test]
    fn x11_voice_shape_restricts_input_region_to_buttons_only() {
        let body = PanelRect {
            x: 10.0,
            y: 10.0,
            width: 240.0,
            height: 38.0,
        };
        let btn = PanelRect {
            x: 180.0,
            y: 16.0,
            width: 58.0,
            height: 26.0,
        };

        // Composited (supports_alpha = true), no buttons: 1 request (INPUT only, 0 rects = click-through).
        let mut sent = Vec::new();
        apply_x11_voice_shape_with(Some(129), 42, true, &[], body, |buf| sent.push(buf.to_vec()));
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0][0], 129);
        assert_eq!(sent[0][5], X11_SHAPE_KIND_INPUT);
        assert_eq!(u32::from_ne_bytes(sent[0][8..12].try_into().unwrap()), 42);
        assert_eq!(sent[0].len(), 16);

        // Non-composited (supports_alpha = false), 1 button: 2 requests (INPUT=button, BOUNDING=body).
        let mut sent_no_alpha = Vec::new();
        apply_x11_voice_shape_with(Some(129), 42, false, &[btn], body, |buf| {
            sent_no_alpha.push(buf.to_vec())
        });
        assert_eq!(sent_no_alpha.len(), 2);
        assert_eq!(sent_no_alpha[0][5], X11_SHAPE_KIND_INPUT);
        assert_eq!(sent_no_alpha[0].len(), 16 + 8);
        assert_eq!(i16::from_ne_bytes(sent_no_alpha[0][16..18].try_into().unwrap()), 180);
        assert_eq!(i16::from_ne_bytes(sent_no_alpha[0][18..20].try_into().unwrap()), 16);
        assert_eq!(u16::from_ne_bytes(sent_no_alpha[0][20..22].try_into().unwrap()), 58);
        assert_eq!(u16::from_ne_bytes(sent_no_alpha[0][22..24].try_into().unwrap()), 26);

        assert_eq!(sent_no_alpha[1][5], X11_SHAPE_KIND_BOUNDING);
        assert_eq!(sent_no_alpha[1].len(), 16 + 8);
        assert_eq!(i16::from_ne_bytes(sent_no_alpha[1][16..18].try_into().unwrap()), 10);
        assert_eq!(i16::from_ne_bytes(sent_no_alpha[1][18..20].try_into().unwrap()), 10);
        assert_eq!(u16::from_ne_bytes(sent_no_alpha[1][20..22].try_into().unwrap()), 240);
        assert_eq!(u16::from_ne_bytes(sent_no_alpha[1][22..24].try_into().unwrap()), 38);
    }

    #[test]
    fn place_x11_voice_bar_flips_above_caret_and_clamps_to_monitor_work_area() {
        let monitor = MonitorRect {
            x: 0,
            y: 0,
            width: 1280,
            height: 720,
        };
        // Normal placement: 8 px below caret (caret bottom = 200 + 24 = 224 => body_y = 232),
        // minus shadow_inset (10) => window_y = 222.
        let (x, y) = place_x11_voice_bar((100, 200), 24, (240.0, 38.0), 10, 0.0, 1.0, monitor, 12);
        assert_eq!((x, y), (90, 222));

        // Near bottom edge: flips 8 px above caret (200 - 8 - 38 = 154, minus inset 10).
        let (x2, y2) =
            place_x11_voice_bar((1150, 680), 24, (240.0, 38.0), 10, 0.0, 1.0, monitor, 12);
        assert_eq!(x2, 1280 - 12 - 240 - 10);
        assert_eq!(y2, 680 - 8 - 38 - 10);
    }

    #[test]
    fn panel_renderer_renders_voice_bar_and_wayland_voice_bar_with_scaled_buttons() {
        let Some(source) = load_font() else {
            return;
        };
        let mut renderer = PanelRenderer::new_x11(source, true).expect("build X11 PanelRenderer");
        let theme = renderer.theme_resolver.current();
        let no_model = crate::voice::VoiceBarFrame {
            dictation: 1,
            phase: keytao_theme::voice_bar::VoiceBarPhase::NoModel,
            text: String::new(),
            level: 0.0,
            anim_time: Duration::ZERO,
            opacity: 1.0,
            offset_y: 0.0,
            reduce_motion: false,
        };
        let x11_rendered = renderer.render_voice_bar(&no_model);
        assert!(x11_rendered.width > 0 && x11_rendered.height > 0);
        assert_eq!(x11_rendered.buttons.len(), 1);
        assert_eq!(
            x11_rendered.buttons[0].1,
            keytao_theme::voice_bar::VoiceBarButtonAction::OpenModelDownload
        );
        let xb = x11_rendered.buttons[0].0;
        assert!(xb.x >= 0.0 && xb.y >= 0.0 && xb.width > 0.0 && xb.height > 0.0);
        assert!(xb.x + xb.width <= x11_rendered.width as f32 + 0.5);
        assert!(xb.y + xb.height <= x11_rendered.height as f32 + 0.5);

        let wl_rendered = renderer.render_wayland_voice_bar(&no_model, 2.0, &theme);
        assert_eq!(
            wl_rendered.logical_width,
            (wl_rendered.width as f64 / 2.0).ceil() as u32
        );
        assert_eq!(
            wl_rendered.logical_height,
            (wl_rendered.height as f64 / 2.0).ceil() as u32
        );
        assert_eq!(wl_rendered.buttons.len(), 1);
        let wb = wl_rendered.buttons[0].0;
        assert!(wb.x >= 0.0 && wb.y >= 0.0 && wb.width > 0.0 && wb.height > 0.0);
        assert!(wb.x + wb.width <= wl_rendered.logical_width as f32 + 0.5);
        assert!(wb.y + wb.height <= wl_rendered.logical_height as f32 + 0.5);

        let no_perm = crate::voice::VoiceBarFrame {
            dictation: 2,
            phase: keytao_theme::voice_bar::VoiceBarPhase::NoPermission,
            text: String::new(),
            level: 0.0,
            anim_time: Duration::ZERO,
            opacity: 1.0,
            offset_y: 0.0,
            reduce_motion: false,
        };
        assert!(renderer.render_voice_bar(&no_perm).buttons.is_empty());

        // Finding 8: voice-only background image is released when voice bar hides,
        // while a panel-loaded background image is preserved for typing.
        let mut themed_bg = theme.clone();
        themed_bg.panel.background_image = Some("test-bg-id".into());
        let _ = renderer.render_voice_bar_themed(&no_model, &themed_bg, true);
        assert!(renderer.background_loaded_by_voice);
        assert!(!renderer.background_loaded_by_panel);
        renderer.release_voice_background();
        assert!(!renderer.background_loaded_by_voice);

        renderer.note_panel_background_use(themed_bg.panel.background_image.as_deref());
        assert!(renderer.background_loaded_by_panel);
        let _ = renderer.render_voice_bar_themed(&no_model, &themed_bg, true);
        assert!(!renderer.background_loaded_by_voice);
        renderer.release_voice_background();
        assert!(renderer.background_loaded_by_panel);

        let after_release = renderer.render_voice_bar(&no_model);
        assert!(after_release.width > 0 && after_release.height > 0);
    }

    #[test]
    fn first_look_uses_gnome_even_on_kde_and_mode_hint_follows_panel_rule() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-linux-first-look-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let missing = dir.join("theme.yaml");
        let unreadable = dir.join("broken.yaml");
        std::fs::write(&unreadable, ":::not valid yaml[[[").unwrap();

        let prev_desktop = std::env::var_os("XDG_CURRENT_DESKTOP");
        std::env::set_var("XDG_CURRENT_DESKTOP", "KDE");
        assert_eq!(
            keytao_theme::theme_store::default_theme_id(None),
            "keytao.gnome"
        );
        for scheme in [
            keytao_theme::EffectiveColorScheme::Light,
            keytao_theme::EffectiveColorScheme::Dark,
        ] {
            let compiled = dir.join(format!("compiled-{scheme:?}.yaml"));
            keytao_theme::theme_store::apply_theme(&compiled, "keytao.gnome").unwrap();
            let expected = keytao_theme::resolve_theme_from_paths_with_system_scheme(
                None,
                Some(&compiled),
                scheme,
            );
            for path in [&missing, &unreadable] {
                let resolver = ThemeResolver::with_system_scheme(
                    None,
                    Some(path.clone()),
                    Some(scheme),
                );
                let actual = resolver.current();
                assert_eq!(actual.panel.background, expected.panel.background);
                assert_eq!(
                    actual.candidate.selected_background,
                    expected.candidate.selected_background
                );
            }
        }
        if let Some(value) = prev_desktop {
            std::env::set_var("XDG_CURRENT_DESKTOP", value);
        } else {
            std::env::remove_var("XDG_CURRENT_DESKTOP");
        }

        let Some(source) = load_font() else {
            let _ = std::fs::remove_dir_all(&dir);
            return;
        };
        let bg_dir = dir.join("theme-backgrounds");
        std::fs::create_dir_all(&bg_dir).unwrap();
        let mut green = Pixmap::new(8, 8).unwrap();
        green.fill(Color::from_rgba8(10, 230, 30, 255));
        let png = green.encode_png().unwrap();
        std::fs::write(bg_dir.join("ridge-day-panel.png"), &png).unwrap();
        std::fs::write(bg_dir.join("sky-day-panel.png"), &png).unwrap();

        let prev_env = std::env::var_os("KEYTAO_IME_THEME_PATH");
        std::env::set_var("KEYTAO_IME_THEME_PATH", &missing);
        let mut renderer = PanelRenderer::with_scale(source, 1.0).unwrap();

        keytao_theme::theme_store::apply_theme(&missing, "keytao.ridge").unwrap();
        let mut ridge = keytao_theme::resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&missing),
            keytao_theme::EffectiveColorScheme::Light,
        );
        ridge.mode_hint.shadow = false;
        let (pixels, w, h) = renderer.render_text_hint_with_shadow("", &ridge, false);
        let center = ((h / 2 * w + w / 2) * 4) as usize;
        // BGRA: ridge light modeHint is cinnabar #A92C1D, NOT the bright green PNG.
        assert!(
            pixels[center + 2] > 140 && pixels[center + 1] < 80,
            "ridge mode hint must stay solid cinnabar, got BGRA {:?}",
            &pixels[center..center + 4]
        );

        keytao_theme::theme_store::apply_theme(&missing, "keytao.sky").unwrap();
        let mut sky = keytao_theme::resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&missing),
            keytao_theme::EffectiveColorScheme::Light,
        );
        sky.mode_hint.shadow = false;
        let (pixels, w, h) = renderer.render_text_hint_with_shadow("", &sky, false);
        let center = ((h / 2 * w + w / 2) * 4) as usize;
        assert!(
            pixels[center + 1] > 200 && pixels[center + 2] < 40,
            "sky mode hint follows panel and must draw sky-day-panel, got BGRA {:?}",
            &pixels[center..center + 4]
        );

        if let Some(value) = prev_env {
            std::env::set_var("KEYTAO_IME_THEME_PATH", value);
        } else {
            std::env::remove_var("KEYTAO_IME_THEME_PATH");
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn habit_panel_pictures() {
        let Some(source) = load_font() else {
            eprintln!("skipping habit_panel_pictures: no CJK font found");
            return;
        };
        let out_dir = std::env::var_os("KEYTAO_HABIT_PANEL_SHOTS")
            .filter(|value| !value.is_empty())
            .map(std::path::PathBuf::from);
        if let Some(dir) = &out_dir {
            std::fs::create_dir_all(dir).expect("create KEYTAO_HABIT_PANEL_SHOTS directory");
        }
        let dir = std::env::temp_dir().join(format!(
            "keytao-linux-habit-pictures-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let theme_file = dir.join("theme.yaml");
        keytao_theme::theme_store::apply_theme(
            &theme_file,
            keytao_theme::theme_store::GNOME_THEME_ID,
        )
        .expect("apply keytao.gnome theme");

        let mut unfocused_state = ImeState::empty();
        unfocused_state.prediction = true;
        unfocused_state.prediction_source = Some(keytao_core::PredictionSource::Habit);
        unfocused_state.cloud_focused = false;
        unfocused_state.candidates = ["下午", "开会", "见"]
            .into_iter()
            .map(|text| Candidate {
                text: text.into(),
                ..Candidate::default()
            })
            .collect();
        unfocused_state.page_size = unfocused_state.candidates.len();

        let mut focused_state = unfocused_state.clone();
        focused_state.cloud_focused = true;
        focused_state.select_keys = Some("123".into());

        let scale = 2.0_f32;
        let mut renderer = PanelRenderer::with_scale(source, scale).expect("build PanelRenderer");

        for (scheme, scheme_name) in [
            (keytao_theme::EffectiveColorScheme::Light, "light"),
            (keytao_theme::EffectiveColorScheme::Dark, "dark"),
        ] {
            let base_theme = keytao_theme::resolve_theme_from_paths_with_system_scheme(
                None,
                Some(&theme_file),
                scheme,
            );
            for (orientation, orient_name) in [
                (PanelOrientation::Horizontal, "horizontal"),
                (PanelOrientation::Vertical, "vertical"),
            ] {
                let mut theme = base_theme.clone();
                theme.panel.orientation = orientation;
                let (u_pixels, uw, uh, _) =
                    renderer.render_themed(&unfocused_state, 1920.0 * scale, &theme, true);
                let (f_pixels, fw, fh, _) =
                    renderer.render_themed(&focused_state, 1920.0 * scale, &theme, true);
                assert!(uw > 0 && uh > 0 && !u_pixels.is_empty());
                assert!(fw > 0 && fh > 0 && !f_pixels.is_empty());
                assert_ne!(
                    u_pixels, f_pixels,
                    "unfocused and focused habit panel must differ ({orient_name}-{scheme_name})"
                );
                if let Some(out) = &out_dir {
                    for (tag, mut pixels, w, h) in
                        [("unfocused", u_pixels, uw, uh), ("focused", f_pixels, fw, fh)]
                    {
                        for px in pixels.chunks_exact_mut(4) {
                            px.swap(0, 2);
                        }
                        let pixmap = Pixmap::from_vec(
                            pixels,
                            IntSize::from_wh(w, h).expect("valid pixmap size"),
                        )
                        .expect("wrap rendered buffer");
                        let path = out.join(format!(
                            "linux-habit-{tag}-{orient_name}-{scheme_name}.png"
                        ));
                        pixmap.save_png(&path).expect("save Linux habit PNG");
                    }
                }
            }
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}
