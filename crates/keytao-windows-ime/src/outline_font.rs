//! Font face that keeps only the file bytes and outlines one glyph per request.
//!
//! Lookup, flattening and rounding follow fontdue 0.9, which expands every glyph
//! of a face on load: hundreds of megabytes for a CJK font, in every host process.

use std::sync::Arc;

use ab_glyph_rasterizer::{point, Point, Rasterizer};
use ttf_parser::{cmap::Format, Face, GlyphId, OutlineBuilder};

pub type FontData = Arc<dyn AsRef<[u8]> + Send + Sync>;

/// Far above any real glyph; stops a corrupt font from exhausting the host.
const MAX_GLYPH_PIXELS: f32 = 4_194_304.0;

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
}

impl OutlineFont {
    pub fn new(data: FontData, index: u32) -> Option<Self> {
        let face = Face::parse((*data).as_ref(), index).ok()?;
        let units_per_em = f32::from(face.units_per_em());
        let line_units =
            i32::from(face.ascender()) - i32::from(face.descender()) + i32::from(face.line_gap());
        Some(Self {
            data,
            index,
            units_per_em,
            line_units: line_units as f32,
        })
    }

    fn face(&self) -> Option<Face<'_>> {
        Face::parse((*self.data).as_ref(), self.index).ok()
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
        let Some(face) = self.face().filter(|_| px > 0.0) else {
            return Default::default();
        };
        let id = glyph_id(&face, ch);
        let mut outline = Outline::new(self.units_per_em);
        face.outline_glyph(id, &mut outline);

        let scale = px / self.units_per_em;
        let (min, max) = (outline.min, outline.max);
        let xmin = min.x * scale;
        let ymin = min.y * scale;
        let outline_width = (max.x - min.x) * scale;
        let outline_height = (max.y - min.y) * scale;
        let offset_x = positive_fract(xmin);
        let offset_y = positive_fract(1.0 - outline_height.fract() - ymin.fract());
        let advance_width = scale * f32::from(face.glyph_hor_advance(id).unwrap_or(0));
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
        (metrics, coverage)
    }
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

/// Flattened outline in font units. The bounds cover the flattened segments,
/// not the control points, and skip horizontal ones.
struct Outline {
    lines: Vec<(Point, Point)>,
    min: Point,
    max: Point,
    start: Point,
    previous: Point,
    max_area: f32,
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
        }
    }

    fn push(&mut self, start: Point, end: Point) {
        if start.y.to_bits() == end.y.to_bits() {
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
        // Real curves need about 32 segments; the limit only stops corrupt outlines.
        const MIN_STEP: f32 = 1.0 / 1024.0;
        let mut stack = vec![(self.previous, 0.0, end, 1.0)];
        while let Some((a, at, c, ct)) = stack.pop() {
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
        self.start = point(x, y);
        self.previous = self.start;
    }

    fn line_to(&mut self, x: f32, y: f32) {
        let end = point(x, y);
        self.push(self.previous, end);
        self.previous = end;
    }

    fn quad_to(&mut self, x1: f32, y1: f32, x: f32, y: f32) {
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
        if self.start != self.previous {
            self.push(self.previous, self.start);
        }
        self.previous = self.start;
    }
}
