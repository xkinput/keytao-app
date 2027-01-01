//! Pure-Rust anti-aliased stroke rasterizer for PP-OCRv6 recognition.
//!
//! Renders ink strokes in writing-area coordinates onto a 48 px-tall grayscale
//! canvas with white background (`+1.0`), black ink (`-1.0`), analytical
//! signed-distance anti-aliasing (round caps & round joints), and right
//! zero-padding (`0.0`) to at least `MIN_INPUT_WIDTH` (160 px), matching
//! PaddleOCR `RecResizeImg` normalization.

pub const INPUT_HEIGHT: usize = 48;
pub const MIN_INPUT_WIDTH: usize = 160;
pub const MAX_INPUT_WIDTH: usize = 480;

const PAD_RATIO: f32 = 0.12;
const STROKE_THICKNESS_RATIO: f32 = 0.055;

/// Rasterized `(width, nchw_data)` where `nchw_data` has shape `[1, 3, 48, width]`.
pub struct RasterizedInput {
    pub width: usize,
    pub data: Vec<f32>,
}

/// Rasterize strokes into a `[1, 3, 48, width]` NCHW float tensor ready for PP-OCRv6.
///
/// Returns `None` if there are no finite stroke points.
pub fn rasterize_strokes(
    strokes: &[&[(f32, f32)]],
    area_width: f32,
    area_height: f32,
) -> Option<RasterizedInput> {
    let mut x0 = f32::INFINITY;
    let mut y0 = f32::INFINITY;
    let mut x1 = f32::NEG_INFINITY;
    let mut y1 = f32::NEG_INFINITY;
    let mut any_point = false;

    for stroke in strokes {
        for &(x, y) in *stroke {
            if x.is_finite() && y.is_finite() {
                any_point = true;
                x0 = x0.min(x);
                y0 = y0.min(y);
                x1 = x1.max(x);
                y1 = y1.max(y);
            }
        }
    }
    if !any_point {
        return None;
    }

    let bw = (x1 - x0).max(0.0);
    let bh = (y1 - y0).max(0.0);

    // Preserve natural character height for flat strokes (e.g. "一") or single
    // dots while keeping multi-character lines compact and legible. In tall
    // writing areas (full-screen or taller pad), cap the reference height to
    // 0.7 × area width so normal characters are not shrunk too small.
    let area_h = if area_height.is_finite() && area_height > 0.0 {
        if area_width.is_finite() && area_width > 0.0 {
            area_height.min(0.7 * area_width)
        } else {
            area_height
        }
    } else if area_width.is_finite() && area_width > 0.0 {
        area_width
    } else {
        bw.max(bh).max(1.0)
    };
    let min_h_ratio = if bw <= 1.2 * area_h { 0.45 } else { 0.25 };
    let eff_h = bh.max(area_h * min_h_ratio).max(1e-3);

    let h_f = INPUT_HEIGHT as f32;
    let pad_px = h_f * PAD_RATIO;
    let usable_h = h_f * (1.0 - 2.0 * PAD_RATIO);
    let mut scale = usable_h / eff_h;

    let mut content_w = (bw * scale + 2.0 * pad_px).ceil();
    if content_w > MAX_INPUT_WIDTH as f32 {
        let shrink = (MAX_INPUT_WIDTH as f32 - 2.0 * pad_px) / bw.max(1e-3);
        scale = scale.min(shrink);
        content_w = MAX_INPUT_WIDTH as f32;
    }

    let drawn_w = (content_w as usize).clamp(INPUT_HEIGHT / 2, MAX_INPUT_WIDTH);
    let width = drawn_w.max(MIN_INPUT_WIDTH);
    let oy = (h_f - bh * scale) * 0.5;
    let ox = if (bw * scale + 2.0 * pad_px) < drawn_w as f32 {
        (drawn_w as f32 - bw * scale) * 0.5
    } else {
        pad_px
    };

    // Ink coverage in [0.0, 1.0]: 0.0 = white paper, 1.0 = full black ink.
    let mut ink = vec![0.0f32; INPUT_HEIGHT * drawn_w];
    let radius = (STROKE_THICKNESS_RATIO * h_f * 0.5).max(1.0);

    for stroke in strokes {
        let mut prev: Option<(f32, f32)> = None;
        let mut had_segment = false;
        for &(raw_x, raw_y) in *stroke {
            if !raw_x.is_finite() || !raw_y.is_finite() {
                prev = None;
                continue;
            }
            let p = ((raw_x - x0) * scale + ox, (raw_y - y0) * scale + oy);
            if let Some(a) = prev {
                draw_capsule(&mut ink, drawn_w, INPUT_HEIGHT, a, p, radius);
                had_segment = true;
            }
            prev = Some(p);
        }
        if !had_segment {
            if let Some(p) = prev {
                draw_capsule(&mut ink, drawn_w, INPUT_HEIGHT, p, p, radius);
            }
        }
    }

    // Build NCHW [1, 3, 48, width] tensor:
    // drawn region: white (0 ink) -> +1.0, black (1 ink) -> -1.0
    // right padding (x >= drawn_w): 0.0 (matching PaddleOCR RecResizeImg)
    let plane = INPUT_HEIGHT * width;
    let mut data = vec![0.0f32; 3 * plane];
    for y in 0..INPUT_HEIGHT {
        let src_row = y * drawn_w;
        let dst_row = y * width;
        for x in 0..drawn_w {
            let v = 1.0 - 2.0 * ink[src_row + x];
            data[dst_row + x] = v;
            data[plane + dst_row + x] = v;
            data[2 * plane + dst_row + x] = v;
        }
    }

    Some(RasterizedInput { width, data })
}

#[inline]
fn draw_capsule(
    ink: &mut [f32],
    width: usize,
    height: usize,
    a: (f32, f32),
    b: (f32, f32),
    radius: f32,
) {
    let margin = radius + 1.0;
    let min_x = (a.0.min(b.0) - margin).floor().max(0.0) as usize;
    let max_x = ((a.0.max(b.0) + margin).ceil() as isize)
        .clamp(0, width as isize - 1) as usize;
    let min_y = (a.1.min(b.1) - margin).floor().max(0.0) as usize;
    let max_y = ((a.1.max(b.1) + margin).ceil() as isize)
        .clamp(0, height as isize - 1) as usize;

    let abx = b.0 - a.0;
    let aby = b.1 - a.1;
    let ab_len_sq = abx * abx + aby * aby;
    let inv_len_sq = if ab_len_sq > 1e-8 {
        1.0 / ab_len_sq
    } else {
        0.0
    };

    for y in min_y..=max_y {
        let py = y as f32 + 0.5;
        let row = y * width;
        for x in min_x..=max_x {
            let px = x as f32 + 0.5;
            let t = if inv_len_sq > 0.0 {
                (((px - a.0) * abx + (py - a.1) * aby) * inv_len_sq).clamp(0.0, 1.0)
            } else {
                0.0
            };
            let cx = a.0 + t * abx;
            let cy = a.1 + t * aby;
            let dist = ((px - cx) * (px - cx) + (py - cy) * (py - cy)).sqrt();
            let cov = (radius + 0.5 - dist).clamp(0.0, 1.0);
            if cov > ink[row + x] {
                ink[row + x] = cov;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_strokes_return_none() {
        assert!(rasterize_strokes(&[], 300.0, 180.0).is_none());
        let empty: &[(f32, f32)] = &[];
        assert!(rasterize_strokes(&[empty], 300.0, 180.0).is_none());
    }

    #[test]
    fn single_stroke_pads_to_min_width_with_zero_right_pad() {
        let stroke = [(100.0f32, 40.0), (100.0, 140.0)];
        let out = rasterize_strokes(&[&stroke], 300.0, 180.0).unwrap();
        assert_eq!(out.width, MIN_INPUT_WIDTH);
        assert_eq!(out.data.len(), 3 * INPUT_HEIGHT * MIN_INPUT_WIDTH);
        // Rightmost column should be 0.0 (zero-padded).
        assert_eq!(out.data[MIN_INPUT_WIDTH - 1], 0.0);
        // Drawn area should have dark ink pixels (< 0.0) and white background (+1.0).
        let plane = &out.data[..INPUT_HEIGHT * MIN_INPUT_WIDTH];
        assert!(plane.iter().any(|&v| v < -0.5));
        assert!(plane.iter().any(|&v| v > 0.9));
    }

    #[test]
    fn single_dot_stroke_draws_ink() {
        let dot = [(150.0f32, 90.0)];
        let out = rasterize_strokes(&[&dot], 300.0, 180.0).unwrap();
        let plane = &out.data[..INPUT_HEIGHT * out.width];
        assert!(plane.iter().any(|&v| v < -0.5));
    }

    #[test]
    fn wide_line_grows_beyond_min_width_and_caps_at_max() {
        let wide = [(0.0f32, 50.0), (2000.0, 120.0)];
        let out = rasterize_strokes(&[&wide], 2000.0, 180.0).unwrap();
        assert!(out.width > MIN_INPUT_WIDTH);
        assert!(out.width <= MAX_INPUT_WIDTH);
    }

    #[test]
    fn tall_area_clamps_reference_height_to_seventy_percent_of_width() {
        // Horizontal character stroke ("一") drawn across ~110 dp on a 390×700 full-screen area.
        let stroke = [(140.0f32, 300.0), (250.0, 305.0)];
        let tall = rasterize_strokes(&[&stroke], 390.0, 700.0).unwrap();
        let capped = rasterize_strokes(&[&stroke], 390.0, 390.0 * 0.7).unwrap();
        assert_eq!(tall.width, capped.width);
        assert_eq!(tall.data, capped.data);

        // Count ink pixels in the first plane; without the 0.7*width cap, a 700-tall area
        // would shrink this 110-wide stroke down to ~13 px wide instead of ~34 px wide.
        let plane = &tall.data[..INPUT_HEIGHT * tall.width];
        let mut min_x = tall.width;
        let mut max_x = 0usize;
        for y in 0..INPUT_HEIGHT {
            for x in 0..tall.width {
                if plane[y * tall.width + x] < -0.5 {
                    min_x = min_x.min(x);
                    max_x = max_x.max(x);
                }
            }
        }
        let ink_span_px = max_x.saturating_sub(min_x);
        assert!(
            ink_span_px >= 28,
            "expected clamped ink span >= 28 px on tall 390x700 area, got {ink_span_px} px"
        );

        // Today's normal pad (300×180 where 180 <= 0.7×300 = 210) is unaffected.
        let pad_stroke = [(80.0f32, 90.0), (190.0, 95.0)];
        let pad = rasterize_strokes(&[&pad_stroke], 300.0, 180.0).unwrap();
        let wider_pad = rasterize_strokes(&[&pad_stroke], 400.0, 180.0).unwrap();
        assert_eq!(pad.width, wider_pad.width);
        assert_eq!(pad.data, wider_pad.data);
    }
}
