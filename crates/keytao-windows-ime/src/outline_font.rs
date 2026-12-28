//! Font face that keeps only the file bytes and outlines one glyph per request.
//!
//! Lookup, flattening and rounding follow fontdue 0.9, which expands every glyph
//! of a face on load: hundreds of megabytes for a CJK font, in every host process.

use std::{num::NonZeroU16, sync::Arc};

use ab_glyph_rasterizer::{point, Point, Rasterizer};
use ttf_parser::{cmap::Format, Face, GlyphId, OutlineBuilder, Tag};

pub type FontData = Arc<dyn AsRef<[u8]> + Send + Sync>;

/// Far above any real glyph; stops a corrupt font from exhausting the host.
const MAX_GLYPH_PIXELS: f32 = 4_194_304.0;
/// Cap flattened segments per glyph so hostile curves or composites cannot OOM the host.
const MAX_GLYPH_SEGMENTS: usize = 32_768;
/// Cap total composite component visits so binary composite DAG bombs fail in microseconds.
const MAX_COMPOSITE_VISITS: usize = 256;
/// Reject advances or outlines far beyond any real glyph relative to the requested font size.
const MAX_GLYPH_EXTENT_FACTOR: f32 = 8.0;
const MIN_GLYPH_EXTENT_PX: f32 = 64.0;
const MAX_COLLECTION_FACES: u32 = 128;
const WEIGHT_AXIS: Tag = Tag::from_bytes(b"wght");
const WIDTH_AXIS: Tag = Tag::from_bytes(b"wdth");
const NORMAL_WIDTH_CLASS: u16 = 5;

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Metrics {
    pub xmin: i32,
    pub ymin: i32,
    pub width: usize,
    pub height: usize,
    pub advance_width: f32,
}

pub struct LineMetrics {
    pub new_line_size: f32,
}

pub struct OutlineFont {
    data: FontData,
    index: u32,
    units_per_em: f32,
    line_units: f32,
    effective_weight: u16,
    weight_variation: Option<f32>,
    default_width: Option<f32>,
    embolden_strength: f32,
}

/// CSS Fonts Module Level 3/4 weight match rank (smaller tuple wins).
pub fn css_weight_rank(wanted: u16, candidate: u16) -> (u8, u16) {
    if candidate == wanted {
        (0, 0)
    } else if (400..450).contains(&wanted) && candidate == 500 {
        (1, 0)
    } else if (450..=500).contains(&wanted) && candidate == 400 {
        (1, 0)
    } else if wanted <= 500 {
        if candidate <= wanted {
            (2, wanted - candidate)
        } else {
            (3, candidate - wanted)
        }
    } else if candidate >= wanted {
        (2, candidate - wanted)
    } else {
        (3, wanted - candidate)
    }
}

/// Synthetic thickening factor when a font family lacks an intermediate or bold
/// weight:
/// - `1.0` (bold simulation): wanted >= 600 and no face within 150 below it
///   (e.g. SimSun/SimHei Regular 400 when SemiBold 600 or Bold 700 is asked).
/// - `0.45` (gentle medium): wanted in 500..600 (e.g. default theme's Medium
///   500) and the closest CSS match is still > 50 lighter (e.g. Microsoft YaHei
///   only ships Light 290, Regular 400, Bold 700 — no Medium 500).
/// - `0.0`: real face is close enough; no thickening.
pub fn synthetic_bold_strength(wanted_weight: u16, face_weight: u16) -> f32 {
    if wanted_weight >= 600 && face_weight.saturating_add(150) < wanted_weight {
        1.0
    } else if (500..600).contains(&wanted_weight)
        && face_weight.saturating_add(50) < wanted_weight
    {
        0.45
    } else {
        0.0
    }
}

/// Only full bold simulation triggers when wanted >= 600 and no face within 150.
#[allow(dead_code)]
pub fn needs_synthetic_bold(wanted_weight: u16, face_weight: u16) -> bool {
    synthetic_bold_strength(wanted_weight, face_weight) >= 0.99
}

/// Select the best face index for `wanted_weight` inside a single font file or
/// TTC collection, following macOS's imported-font selection rules: keep faces
/// of the same family, prefer upright and normal width, then match weight by
/// CSS rules, breaking ties in favour of `requested_index`.
pub fn select_collection_face(
    data: &[u8],
    requested_family: Option<&str>,
    requested_index: u32,
    wanted_weight: u16,
) -> Option<u32> {
    let requested_face = Face::parse(data, requested_index).ok()?;
    let face_count = ttf_parser::fonts_in_collection(data).unwrap_or(1);
    if face_count <= 1 {
        return Some(requested_index);
    }
    let limit = face_count.min(MAX_COLLECTION_FACES);
    let requested_family = requested_family
        .map(str::trim)
        .filter(|name| !name.is_empty());

    let mut candidates = Vec::new();
    if let Some(target) = requested_family {
        for idx in 0..limit {
            if let Ok(face) = Face::parse(data, idx) {
                if face_matches_family(&face, target) {
                    candidates.push((idx, face));
                }
            }
        }
    }
    if candidates.is_empty() {
        let base_families = face_family_names(&requested_face);
        if !base_families.is_empty() {
            for idx in 0..limit {
                if let Ok(face) = Face::parse(data, idx) {
                    if base_families
                        .iter()
                        .any(|target| face_matches_family(&face, target))
                    {
                        candidates.push((idx, face));
                    }
                }
            }
        }
    }
    if candidates.is_empty() {
        return Some(requested_index);
    }

    let has_upright = candidates
        .iter()
        .any(|(_, face)| !face.is_italic() && !face.is_oblique());
    candidates
        .into_iter()
        .filter(|(_, face)| !has_upright || (!face.is_italic() && !face.is_oblique()))
        .min_by_key(|(idx, face)| {
            let width_dist = face.width().to_number().abs_diff(NORMAL_WIDTH_CLASS);
            let eff_weight = effective_face_weight(face, wanted_weight);
            let weight_rank = css_weight_rank(wanted_weight, eff_weight);
            (width_dist, weight_rank, *idx != requested_index, *idx)
        })
        .map(|(idx, _)| idx)
}

fn face_family_names(face: &Face<'_>) -> Vec<String> {
    let mut names = Vec::new();
    for preferred_id in [
        ttf_parser::name_id::TYPOGRAPHIC_FAMILY,
        ttf_parser::name_id::FAMILY,
    ] {
        for record in face.names() {
            if record.name_id != preferred_id {
                continue;
            }
            if let Some(name) = record.to_string() {
                let trimmed = name.trim();
                if !trimmed.is_empty()
                    && !names
                        .iter()
                        .any(|existing: &String| existing.eq_ignore_ascii_case(trimmed))
                {
                    names.push(trimmed.to_owned());
                }
            }
        }
        if !names.is_empty() {
            break;
        }
    }
    names
}

fn face_matches_family(face: &Face<'_>, target: &str) -> bool {
    face.names().into_iter().any(|record| {
        matches!(
            record.name_id,
            ttf_parser::name_id::FAMILY | ttf_parser::name_id::TYPOGRAPHIC_FAMILY
        ) && record
            .to_string()
            .is_some_and(|name| name.trim().eq_ignore_ascii_case(target))
    })
}

fn variation_axes_for_weight(face: &Face<'_>, wanted_weight: u16) -> (Option<f32>, Option<f32>) {
    let mut weight_var = None;
    let mut default_width = None;
    for axis in face.variation_axes() {
        if axis.tag == WEIGHT_AXIS && axis.min_value <= axis.max_value {
            weight_var = Some((wanted_weight as f32).clamp(axis.min_value, axis.max_value));
        } else if axis.tag == WIDTH_AXIS {
            default_width = Some(axis.def_value);
        }
    }
    (weight_var, default_width)
}

fn static_face_weight(face: &Face<'_>) -> u16 {
    match face.weight().to_number() {
        0 => 400,
        weight => weight,
    }
}

fn effective_face_weight(face: &Face<'_>, wanted_weight: u16) -> u16 {
    let (weight_var, _) = variation_axes_for_weight(face, wanted_weight);
    match weight_var {
        Some(value) => value.round().clamp(1.0, 1000.0) as u16,
        None => static_face_weight(face),
    }
}

impl OutlineFont {
    #[allow(dead_code)]
    pub fn new(data: FontData, index: u32) -> Option<Self> {
        let face = Face::parse((*data).as_ref(), index).ok()?;
        let units_per_em = f32::from(face.units_per_em());
        if units_per_em <= 0.0 {
            return None;
        }
        let line_units =
            i32::from(face.ascender()) - i32::from(face.descender()) + i32::from(face.line_gap());
        let effective_weight = static_face_weight(&face);
        Some(Self {
            data,
            index,
            units_per_em,
            line_units: line_units as f32,
            effective_weight,
            weight_variation: None,
            default_width: None,
            embolden_strength: 0.0,
        })
    }

    /// Build a face configured for `wanted_weight`: applies the `wght` axis
    /// (and default `wdth`) on variable fonts, and enables proportional
    /// synthetic thickening when `allow_synthetic_bold` is true and the family
    /// lacks a real face close to the requested Medium/SemiBold/Bold weight.
    pub fn with_weight(
        data: FontData,
        index: u32,
        wanted_weight: u16,
        allow_synthetic_bold: bool,
    ) -> Option<Self> {
        let face = Face::parse((*data).as_ref(), index).ok()?;
        let units_per_em = f32::from(face.units_per_em());
        if units_per_em <= 0.0 {
            return None;
        }
        let line_units =
            i32::from(face.ascender()) - i32::from(face.descender()) + i32::from(face.line_gap());
        let (weight_variation, default_width) = variation_axes_for_weight(&face, wanted_weight);
        let effective_weight = match weight_variation {
            Some(value) => value.round().clamp(1.0, 1000.0) as u16,
            None => static_face_weight(&face),
        };
        let embolden_strength = if allow_synthetic_bold {
            synthetic_bold_strength(wanted_weight, effective_weight)
        } else {
            0.0
        };
        Some(Self {
            data,
            index,
            units_per_em,
            line_units: line_units as f32,
            effective_weight,
            weight_variation,
            default_width,
            embolden_strength,
        })
    }

    #[allow(dead_code)]
    pub fn effective_weight(&self) -> u16 {
        self.effective_weight
    }

    #[allow(dead_code)]
    pub fn collection_index(&self) -> u32 {
        self.index
    }

    #[allow(dead_code)]
    pub fn embolden_strength(&self) -> f32 {
        self.embolden_strength
    }

    #[allow(dead_code)]
    pub fn is_emboldened(&self) -> bool {
        self.embolden_strength > 0.0
    }

    fn face(&self) -> Option<Face<'_>> {
        let mut face = Face::parse((*self.data).as_ref(), self.index).ok()?;
        if let Some(width) = self.default_width {
            let _ = face.set_variation(WIDTH_AXIS, width);
        }
        if let Some(weight) = self.weight_variation {
            let _ = face.set_variation(WEIGHT_AXIS, weight);
        }
        Some(face)
    }

    pub fn has_glyph(&self, ch: char) -> bool {
        self.face().is_some_and(|face| glyph_id(&face, ch).0 != 0)
    }

    pub fn horizontal_line_metrics(&self, px: f32) -> LineMetrics {
        LineMetrics {
            new_line_size: self.line_units * (px / self.units_per_em),
        }
    }

    /// Coverage rows run top to bottom. A missing character yields glyph 0.
    pub fn rasterize(&self, ch: char, px: f32) -> (Metrics, Vec<u8>) {
        let Some(face) = self.face().filter(|_| px.is_finite() && px > 0.0) else {
            return Default::default();
        };
        let id = glyph_id(&face, ch);
        let scale = px / self.units_per_em;
        let max_extent = (px * MAX_GLYPH_EXTENT_FACTOR).max(MIN_GLYPH_EXTENT_PX);
        let advance_width = scale * f32::from(face.glyph_hor_advance(id).unwrap_or(0));
        if !advance_width.is_finite() || advance_width < 0.0 || advance_width > max_extent {
            return Default::default();
        }
        if !composite_within_budget(&face, id) {
            return Default::default();
        }
        let mut outline = Outline::new(self.units_per_em);
        face.outline_glyph(id, &mut outline);
        if outline.overflowed {
            return Default::default();
        }

        let (min, max) = (outline.min, outline.max);
        let xmin = min.x * scale;
        let ymin = min.y * scale;
        let outline_width = (max.x - min.x) * scale;
        let outline_height = (max.y - min.y) * scale;
        if !xmin.is_finite()
            || !ymin.is_finite()
            || !outline_width.is_finite()
            || !outline_height.is_finite()
            || xmin.abs() > max_extent
            || ymin.abs() > max_extent
            || outline_width > max_extent
            || outline_height > max_extent
        {
            return Default::default();
        }
        let offset_x = positive_fract(xmin);
        let offset_y = positive_fract(1.0 - outline_height.fract() - ymin.fract());
        let pixels = (outline_width + 2.0) * (outline_height + 2.0);
        if pixels.is_nan() || pixels > MAX_GLYPH_PIXELS {
            return Default::default();
        }
        let width = (outline_width + offset_x).ceil() as usize;
        let height = (outline_height + offset_y).ceil() as usize;

        // The rasterizer drops a top-row segment whose x rounds below zero, which
        // smears the whole glyph. A spare left column keeps x positive.
        let stride = width + 1;
        let mut raster = Rasterizer::new(stride, height);
        let place = |p: Point| {
            point(
                (p.x - min.x) * scale + offset_x + 1.0,
                (p.y - max.y).abs() * scale + offset_y,
            )
        };
        for (start, end) in outline.lines {
            raster.draw_line(place(start), place(end));
        }
        let mut coverage = Vec::with_capacity(width * height);
        raster.for_each_pixel(|index, alpha| {
            if index % stride != 0 {
                coverage.push((alpha * 255.9) as u8);
            }
        });
        let metrics = Metrics {
            xmin: xmin.floor() as i32,
            ymin: ymin.floor() as i32,
            width,
            height,
            advance_width,
        };
        if self.embolden_strength > 0.0 && metrics.width > 0 && metrics.height > 0 {
            let strength = effective_embolden_strength(ch, self.embolden_strength);
            embolden_coverage(metrics, coverage, px, strength)
        } else {
            (metrics, coverage)
        }
    }
}

/// ASCII digits in static CJK fonts like Microsoft YaHei have noticeably thinner
/// stems at small label sizes than macOS SF Pro Medium, where the optical-size
/// axis thickens 10-12 pt digits. Boost gentle Medium thickening linearly on
/// ASCII digits so candidate numbers match macOS ink mass without affecting CJK
/// text or full bold simulation.
pub fn effective_embolden_strength(ch: char, base_strength: f32) -> f32 {
    if ch.is_ascii_digit() && base_strength > 0.0 && base_strength < 0.99 {
        (base_strength * 2.2).min(1.0)
    } else {
        base_strength
    }
}

fn blend_over_u8(a: u8, b: u8) -> u8 {
    a + (((255 - a) as u16 * b as u16 + 127) / 255) as u8
}

/// Proportional horizontal + upward stroke thickening used when a font family
/// lacks a real Medium (500) or Bold (>=600) face.
fn embolden_coverage(
    metrics: Metrics,
    coverage: Vec<u8>,
    px: f32,
    strength: f32,
) -> (Metrics, Vec<u8>) {
    let sx = (px / 26.0 * strength).clamp(0.2, 3.0);
    let sy = (px / 42.0 * strength).clamp(0.15, 2.0);
    let pad_x = sx.ceil() as usize;
    let pad_y = sy.ceil() as usize;
    let old_w = metrics.width;
    let old_h = metrics.height;
    let new_w = old_w + pad_x;
    let new_h = old_h + pad_y;
    if (new_w as f32) * (new_h as f32) > MAX_GLYPH_PIXELS {
        return (metrics, coverage);
    }

    let whole_x = sx.floor() as usize;
    let frac_x = sx - whole_x as f32;
    let mut horiz = vec![0u8; new_w * old_h];
    for row in 0..old_h {
        let src_row = &coverage[row * old_w..(row + 1) * old_w];
        let dst_row = &mut horiz[row * new_w..(row + 1) * new_w];
        for (x, out) in dst_row.iter_mut().enumerate() {
            let mut acc = 0u8;
            let k_end = whole_x.min(x);
            for k in 0..=k_end {
                let sx_idx = x - k;
                if sx_idx < old_w {
                    acc = acc.max(src_row[sx_idx]);
                }
            }
            if frac_x > 1e-4 && x > whole_x {
                let sx_idx = x - whole_x - 1;
                if sx_idx < old_w {
                    let extra = (src_row[sx_idx] as f32 * frac_x).round().clamp(0.0, 255.0) as u8;
                    acc = blend_over_u8(acc, extra);
                }
            }
            *out = acc;
        }
    }

    let whole_y = sy.floor() as usize;
    let frac_y = sy - whole_y as f32;
    let mut out = vec![0u8; new_w * new_h];
    for y in 0..new_h {
        let base = y as isize - pad_y as isize;
        let dst_row = &mut out[y * new_w..(y + 1) * new_w];
        for (x, pixel) in dst_row.iter_mut().enumerate() {
            let mut acc = 0u8;
            for k in 0..=whole_y {
                let src_y = base + k as isize;
                if src_y >= 0 && (src_y as usize) < old_h {
                    acc = acc.max(horiz[src_y as usize * new_w + x]);
                }
            }
            if frac_y > 1e-4 {
                let src_y = base + (whole_y + 1) as isize;
                if src_y >= 0 && (src_y as usize) < old_h {
                    let extra = (horiz[src_y as usize * new_w + x] as f32 * frac_y)
                        .round()
                        .clamp(0.0, 255.0) as u8;
                    acc = blend_over_u8(acc, extra);
                }
            }
            *pixel = acc;
        }
    }

    (
        Metrics {
            xmin: metrics.xmin,
            ymin: metrics.ymin,
            width: new_w,
            height: new_h,
            advance_width: metrics.advance_width + sx,
        },
        out,
    )
}

/// Every cmap subtable counts, and the last mapping wins.
fn glyph_id(face: &Face, ch: char) -> GlyphId {
    let code = u32::from(ch);
    let glyphs = 1..face.number_of_glyphs();
    face.tables()
        .cmap
        .into_iter()
        .flat_map(|cmap| cmap.subtables)
        .filter(|subtable| {
            // Format 2 also answers for codes that it does not list.
            let mut listed = true;
            if matches!(subtable.format, Format::HighByteMappingThroughTable(_)) {
                listed = false;
                subtable.codepoints(|listed_code| listed |= listed_code == code);
            }
            listed
        })
        .filter_map(|subtable| subtable.glyph_index(code))
        .filter(|id| glyphs.contains(&id.0))
        .last()
        .unwrap_or_default()
}

fn positive_fract(value: f32) -> f32 {
    let fract = value.fract();
    if fract.is_sign_negative() {
        fract + 1.0
    } else {
        fract
    }
}

/// Reject TrueType composite DAG bombs before `ttf_parser::Face::outline_glyph`
/// walks them exponentially (ttf-parser caps depth at 32 but not total visits).
// ponytail: CFF/OTF subroutine DAG bombs are not pre-scanned here (accepted risk:
// themes carry no fonts, the user must choose the file on purpose, and a
// system-installed OTF has the same effect).
fn composite_within_budget(face: &Face, id: GlyphId) -> bool {
    let raw = face.raw_face();
    let (Some(glyf), Some(loca_bytes)) = (
        raw.table(Tag::from_bytes(b"glyf")),
        raw.table(Tag::from_bytes(b"loca")),
    ) else {
        return true;
    };
    let Some(num_glyphs) = NonZeroU16::new(face.number_of_glyphs()) else {
        return false;
    };
    let Some(loca) = ttf_parser::loca::Table::parse(
        num_glyphs,
        face.tables().head.index_to_location_format,
        loca_bytes,
    ) else {
        return true;
    };

    let mut stack = vec![(id, 0u8)];
    let mut visits = 0usize;
    while let Some((glyph_id, depth)) = stack.pop() {
        if depth >= 32 {
            return false;
        }
        visits += 1;
        if visits > MAX_COMPOSITE_VISITS {
            return false;
        }
        let Some(range) = loca.glyph_range(glyph_id) else {
            continue;
        };
        let Some(data) = glyf.get(range) else {
            continue;
        };
        if data.len() < 10 {
            continue;
        }
        let contours = i16::from_be_bytes([data[0], data[1]]);
        if contours >= 0 {
            continue;
        }
        let mut cursor = 10usize;
        loop {
            if cursor + 4 > data.len() {
                return false;
            }
            let flags = u16::from_be_bytes([data[cursor], data[cursor + 1]]);
            let component_id = GlyphId(u16::from_be_bytes([data[cursor + 2], data[cursor + 3]]));
            cursor += 4;
            cursor += if flags & 0x0001 != 0 { 4 } else { 2 };
            if flags & 0x0008 != 0 {
                cursor += 2;
            } else if flags & 0x0040 != 0 {
                cursor += 4;
            } else if flags & 0x0080 != 0 {
                cursor += 8;
            }
            if cursor > data.len() {
                return false;
            }
            stack.push((component_id, depth + 1));
            if flags & 0x0020 == 0 {
                break;
            }
        }
    }
    true
}

/// Flattened outline in font units. The bounds cover the flattened segments,
/// not the control points, and skip horizontal ones.
struct Outline {
    lines: Vec<(Point, Point)>,
    min: Point,
    max: Point,
    start: Point,
    previous: Point,
    max_area: f32,
    overflowed: bool,
}

impl Outline {
    fn new(units_per_em: f32) -> Self {
        let origin = point(0.0, 0.0);
        Self {
            lines: Vec::new(),
            min: origin,
            max: origin,
            start: origin,
            previous: origin,
            // fontdue: 3 px of error at its default 40 px scale.
            max_area: 3.0 * 2.0 * (units_per_em / 40.0),
            overflowed: false,
        }
    }

    fn push(&mut self, start: Point, end: Point) {
        if self.overflowed {
            return;
        }
        if start.y.to_bits() == end.y.to_bits() {
            return;
        }
        if self.lines.len() >= MAX_GLYPH_SEGMENTS {
            self.overflowed = true;
            return;
        }
        if self.lines.is_empty() {
            (self.min, self.max) = (start, start);
        }
        for p in [start, end] {
            self.min = point(self.min.x.min(p.x), self.min.y.min(p.y));
            self.max = point(self.max.x.max(p.x), self.max.y.max(p.y));
        }
        self.lines.push((start, end));
    }

    fn flatten(&mut self, end: Point, curve: impl Fn(f32) -> Point) {
        if self.overflowed {
            return;
        }
        // Real curves need about 32 segments; the limit only stops corrupt outlines.
        const MIN_STEP: f32 = 1.0 / 1024.0;
        let mut stack = vec![(self.previous, 0.0, end, 1.0)];
        while let Some((a, at, c, ct)) = stack.pop() {
            if self.overflowed {
                return;
            }
            let bt = (at + ct) * 0.5;
            let b = curve(bt);
            let area = (b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y);
            if area.abs() > self.max_area && ct - at > MIN_STEP {
                stack.push((a, at, b, bt));
                stack.push((b, bt, c, ct));
            } else {
                self.push(a, c);
            }
        }
        self.previous = end;
    }
}

impl OutlineBuilder for Outline {
    fn move_to(&mut self, x: f32, y: f32) {
        if self.overflowed {
            return;
        }
        self.start = point(x, y);
        self.previous = self.start;
    }

    fn line_to(&mut self, x: f32, y: f32) {
        if self.overflowed {
            return;
        }
        let end = point(x, y);
        self.push(self.previous, end);
        self.previous = end;
    }

    fn quad_to(&mut self, x1: f32, y1: f32, x: f32, y: f32) {
        if self.overflowed {
            return;
        }
        let (p0, p1, p2) = (self.previous, point(x1, y1), point(x, y));
        self.flatten(p2, |t| {
            let tm = 1.0 - t;
            let (a, b, c) = (tm * tm, 2.0 * tm * t, t * t);
            point(
                a * p0.x + b * p1.x + c * p2.x,
                a * p0.y + b * p1.y + c * p2.y,
            )
        });
    }

    fn curve_to(&mut self, x1: f32, y1: f32, x2: f32, y2: f32, x: f32, y: f32) {
        if self.overflowed {
            return;
        }
        let (p0, p1, p2, p3) = (self.previous, point(x1, y1), point(x2, y2), point(x, y));
        self.flatten(p3, |t| {
            let tm = 1.0 - t;
            let a = tm * tm * tm;
            let b = 3.0 * (tm * tm) * t;
            let c = 3.0 * tm * (t * t);
            let d = t * t * t;
            point(
                a * p0.x + b * p1.x + c * p2.x + d * p3.x,
                a * p0.y + b * p1.y + c * p2.y + d * p3.y,
            )
        });
    }

    fn close(&mut self) {
        if self.overflowed {
            return;
        }
        if self.start != self.previous {
            self.push(self.previous, self.start);
        }
        self.previous = self.start;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn css_weight_rules_match_microsoft_yahei_weights() {
        let yahei = [290u16, 400, 700];
        let best = |wanted| {
            yahei
                .into_iter()
                .min_by_key(|&w| css_weight_rank(wanted, w))
                .unwrap()
        };
        assert_eq!(best(100), 290);
        assert_eq!(best(300), 290);
        assert_eq!(best(400), 400);
        assert_eq!(best(500), 400);
        assert_eq!(best(600), 700);
        assert_eq!(best(700), 700);
        assert_eq!(best(800), 700);
        assert_eq!(best(900), 700);
    }

    #[test]
    fn synthetic_bold_triggers_only_when_no_face_within_150_of_600_plus() {
        // Single regular (400) face.
        assert_eq!(synthetic_bold_strength(300, 400), 0.0);
        assert_eq!(synthetic_bold_strength(400, 400), 0.0);
        assert!((synthetic_bold_strength(500, 400) - 0.45).abs() < 1e-5);
        assert!(!needs_synthetic_bold(500, 400));
        assert!(needs_synthetic_bold(600, 400));
        assert!(needs_synthetic_bold(700, 400));

        // Real Medium (500) face needs zero thickening for Medium or SemiBold.
        assert_eq!(synthetic_bold_strength(500, 500), 0.0);
        assert!(!needs_synthetic_bold(600, 500));
        assert!(needs_synthetic_bold(700, 500));

        // Bold (700) face satisfies SemiBold (600), Bold (700), Heavy (800).
        assert!(!needs_synthetic_bold(600, 700));
        assert!(!needs_synthetic_bold(700, 700));
        assert!(!needs_synthetic_bold(800, 700));
        assert!(needs_synthetic_bold(900, 700));

        // Already heavier face is never thickened.
        assert!(!needs_synthetic_bold(600, 800));
        assert!(!needs_synthetic_bold(600, 900));

        // Digits receive stronger Medium thickening to match macOS optical-size stems,
        // while CJK/Latin letters keep 0.45 and full bold / zero stay unchanged.
        assert!((effective_embolden_strength('5', 0.45) - 0.99).abs() < 1e-5);
        assert!((effective_embolden_strength('T', 0.45) - 0.45).abs() < 1e-5);
        assert!((effective_embolden_strength('好', 0.45) - 0.45).abs() < 1e-5);
        assert_eq!(effective_embolden_strength('5', 0.0), 0.0);
        assert_eq!(effective_embolden_strength('5', 1.0), 1.0);
    }

    #[test]
    fn embolden_thickens_glyph_and_preserves_baseline() {
        let candidates = [
            "/System/Library/Fonts/Hiragino Sans GB.ttc",
            "/System/Library/Fonts/STHeiti Light.ttc",
            "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
            r"C:\Windows\Fonts\msyh.ttc",
            r"C:\Windows\Fonts\simsun.ttc",
        ];
        let Some(data) = candidates.into_iter().find_map(|p| std::fs::read(p).ok()) else {
            return;
        };
        let shared: FontData = Arc::new(data);
        let regular = OutlineFont::with_weight(Arc::clone(&shared), 0, 400, true).unwrap();
        let medium = OutlineFont::with_weight(Arc::clone(&shared), 0, 500, true).unwrap();
        let bold = OutlineFont::with_weight(Arc::clone(&shared), 0, 700, true).unwrap();
        let no_fake = OutlineFont::with_weight(Arc::clone(&shared), 0, 700, false).unwrap();

        assert!(!regular.is_emboldened());
        assert!(!no_fake.is_emboldened());
        if regular.effective_weight() + 150 < 700 {
            assert!(medium.is_emboldened());
            assert!(bold.is_emboldened());
            let (m_reg, b_reg) = regular.rasterize('中', 34.0);
            let (m_med, b_med) = medium.rasterize('中', 34.0);
            let (m_bold, b_bold) = bold.rasterize('中', 34.0);
            let ink_reg: u64 = b_reg.iter().map(|&a| u64::from(a)).sum();
            let ink_med: u64 = b_med.iter().map(|&a| u64::from(a)).sum();
            let ink_bold: u64 = b_bold.iter().map(|&a| u64::from(a)).sum();
            assert!(
                ink_reg < ink_med && ink_med < ink_bold,
                "ink regular={ink_reg} medium={ink_med} bold={ink_bold}"
            );
            assert!(m_med.advance_width > m_reg.advance_width);
            assert!(m_bold.advance_width > m_med.advance_width);
            assert_eq!(m_bold.ymin, m_reg.ymin);
            assert_eq!(m_bold.xmin, m_reg.xmin);
        }
    }

    #[test]
    fn variable_font_weight_axis_scales_ink_without_synthetic_bold() {
        let candidates = [
            "/System/Library/Fonts/SFNSMono.ttf",
            "/System/Library/Fonts/SFNSRounded.ttf",
            "/System/Library/Fonts/Supplemental/Skia.ttf",
            r"C:\Windows\Fonts\bahnschrift.ttf",
        ];
        let Some(data) = candidates.into_iter().find_map(|p| std::fs::read(p).ok()) else {
            return;
        };
        let shared: FontData = Arc::new(data);
        let light = OutlineFont::with_weight(Arc::clone(&shared), 0, 300, false).unwrap();
        let regular = OutlineFont::with_weight(Arc::clone(&shared), 0, 400, false).unwrap();
        let bold = OutlineFont::with_weight(Arc::clone(&shared), 0, 700, false).unwrap();
        assert_eq!(light.effective_weight(), 300);
        assert_eq!(regular.effective_weight(), 400);
        assert_eq!(bold.effective_weight(), 700);
        assert!(!bold.is_emboldened());
        let ink = |font: &OutlineFont| -> u64 {
            font.rasterize('A', 28.0).1.iter().map(|&a| u64::from(a)).sum()
        };
        let (il, ir, ib) = (ink(&light), ink(&regular), ink(&bold));
        assert!(il > 0 && il < ir && ir < ib, "ink light={il} regular={ir} bold={ib}");
    }

    #[test]
    fn collection_face_selection_picks_weight_and_breaks_ties_with_requested_index() {
        let Ok(data) = std::fs::read("/System/Library/Fonts/PingFang.ttc") else {
            return;
        };
        let reg = select_collection_face(&data, Some("PingFang SC"), 0, 400).unwrap();
        let semi = select_collection_face(&data, Some("PingFang SC"), 0, 600).unwrap();
        let light = select_collection_face(&data, Some("PingFang SC"), 0, 300).unwrap();
        let reg_w = Face::parse(&data, reg).unwrap().weight().to_number();
        let semi_w = Face::parse(&data, semi).unwrap().weight().to_number();
        let light_w = Face::parse(&data, light).unwrap().weight().to_number();
        assert!(light_w < reg_w && reg_w < semi_w, "weights: {light_w}, {reg_w}, {semi_w}");
        assert!(select_collection_face(&data, Some("PingFang SC"), 9999, 400).is_none());
    }
}
