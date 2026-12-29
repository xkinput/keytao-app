//! Shared glyph-ink vertical layout helpers for desktop renderers.
//!
//! All coordinates use top-down pixels relative to the alphabetic baseline
//! (`y = 0`): negative values extend above the baseline, positive values below.
//! Using actual outline/rasterized ink bounds of [`CENTER_REF`] (`"国"`) and
//! [`ENVELOPE_REF`] (`"国AgypÉ"`) guarantees that arbitrary font-file `hhea` /
//! `OS/2` ascent, descent, or line-gap values can never clip or mis-center text.

/// Reference CJK character whose ink midpoint is centered in one-line boxes.
pub const CENTER_REF: &str = "国";

/// Reference string covering CJK height, Latin ascenders, descenders (`g`, `y`,
/// `p`), and uppercase accents (`É`).
pub const ENVELOPE_REF: &str = "国AgypÉ";

/// Cached vertical ink metrics for one `(typeface, weight, font_size)` entry.
/// Coordinates are top-down pixels relative to the alphabetic baseline (`0.0`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct InkMetrics {
    pub font_size: f32,
    /// Top of [`CENTER_REF`] ink relative to baseline (negative).
    pub ref_top: f32,
    /// Bottom of [`CENTER_REF`] ink relative to baseline (near zero / positive).
    pub ref_bottom: f32,
    /// Top of [`ENVELOPE_REF`] ink relative to baseline (negative).
    pub ink_top: f32,
    /// Bottom of [`ENVELOPE_REF`] ink relative to baseline (positive for descenders).
    pub ink_bottom: f32,
}

impl InkMetrics {
    /// Build metrics from top-down ink spans `(top, bottom)` where `top < 0`
    /// above baseline and `bottom > 0` below baseline (e.g. FreeType).
    pub fn from_top_down(font_size: f32, ref_span: (f32, f32), env_span: (f32, f32)) -> Self {
        let size = if font_size.is_finite() && font_size > 0.0 {
            font_size
        } else {
            14.0
        };
        let (ref_top, ref_bottom) = if ref_span.0.is_finite()
            && ref_span.1.is_finite()
            && ref_span.1 > ref_span.0
        {
            ref_span
        } else {
            (-size * 0.78, size * 0.12)
        };
        let (ink_top, ink_bottom) = if env_span.0.is_finite()
            && env_span.1.is_finite()
            && env_span.1 > env_span.0
        {
            (ref_top.min(env_span.0), ref_bottom.max(env_span.1))
        } else {
            (ref_top.min(-size * 0.92), ref_bottom.max(size * 0.24))
        };
        Self {
            font_size: size,
            ref_top,
            ref_bottom,
            ink_top,
            ink_bottom,
        }
    }

    /// Build metrics from bottom-up ink spans `(ymin, ymax)` where `ymax > 0`
    /// above baseline and `ymin < 0` below baseline (e.g. Windows `OutlineFont`).
    pub fn from_bottom_up(font_size: f32, ref_ymin_ymax: (f32, f32), env_ymin_ymax: (f32, f32)) -> Self {
        Self::from_top_down(
            font_size,
            (-ref_ymin_ymax.1, -ref_ymin_ymax.0),
            (-env_ymin_ymax.1, -env_ymin_ymax.0),
        )
    }

    /// Keep `self`'s centering reference (`"国"`) and `font_size`, while expanding
    /// the ink envelope to include `other` (e.g. label or inline comment sharing
    /// the same baseline).
    pub fn merge_envelope(self, other: Self) -> Self {
        Self {
            ink_top: self.ink_top.min(other.ink_top),
            ink_bottom: self.ink_bottom.max(other.ink_bottom),
            ..self
        }
    }

    /// Midpoint of `"国"` ink relative to baseline (typically around `-0.36 * em`).
    pub fn ref_mid(self) -> f32 {
        (self.ref_top + self.ref_bottom) * 0.5
    }

    /// Total vertical ink span of `"国AgypÉ"`.
    pub fn ink_height(self) -> f32 {
        (self.ink_bottom - self.ink_top).max(1.0)
    }

    /// Clean single-line content height sized purely from real glyph ink.
    pub fn line_height(self) -> f32 {
        let pad = (self.font_size * 0.08).max(1.5);
        (self.ink_height() + pad).max(self.font_size * 1.12).ceil()
    }

    /// Clean multi-line baseline step sized purely from real glyph ink.
    pub fn line_advance(self) -> f32 {
        let pad = (self.font_size * 0.20).max(3.0);
        (self.ink_height() + pad).max(self.font_size * 1.25).ceil()
    }

    /// Baseline Y inside a top-down box `[box_y, box_y + box_h]` that places
    /// `"国"` at the vertical center while keeping `[ink_top, ink_bottom]` inside
    /// the box whenever it fits.
    pub fn centered_baseline(self, box_y: f32, box_h: f32) -> f32 {
        let ideal = box_y + box_h * 0.5 - self.ref_mid();
        let min_base = box_y - self.ink_top;
        let max_base = box_y + box_h - self.ink_bottom;
        let y = if min_base <= max_base {
            ideal.clamp(min_base, max_base)
        } else {
            box_y + box_h * 0.5 - (self.ink_top + self.ink_bottom) * 0.5
        };
        y.round()
    }

    /// Baseline Y for the first line of an `n`-line block vertically centered in
    /// `[box_y, box_y + box_h]` with baseline stride `line_step`.
    pub fn centered_multiline_first_baseline(
        self,
        box_y: f32,
        box_h: f32,
        line_count: usize,
        line_step: f32,
    ) -> f32 {
        if line_count <= 1 {
            return self.centered_baseline(box_y, box_h);
        }
        let span_top = self.ink_top;
        let span_bottom = self.ink_bottom + (line_count - 1) as f32 * line_step;
        let ideal = box_y + box_h * 0.5 - (span_top + span_bottom) * 0.5;
        let min_base = box_y - span_top;
        let max_base = box_y + box_h - span_bottom;
        let y = if min_base <= max_base {
            ideal.clamp(min_base, max_base)
        } else {
            ideal
        };
        y.round()
    }

    /// Minimum box height so `"国"` stays centered within `<= 6%` of `font_size`
    /// and the entire `"国AgypÉ"` ink stays inside `[min_pad, box_h - min_pad]`.
    pub fn required_centered_height(self, min_pad: f32) -> f32 {
        let max_shift = self.font_size * 0.055;
        let upper = (self.ref_mid() - self.ink_top - max_shift).max(0.0);
        let lower = (self.ink_bottom - self.ref_mid() - max_shift).max(0.0);
        self.ink_height().max(upper.max(lower) * 2.0) + min_pad * 2.0
    }
}

/// Fit `desired_size` inside a fixed-height box `[box_y, box_y + box_h]` so
/// descenders and accents stay inside `[box_y + min_pad, box_y + box_h - min_pad]`
/// and `"国"` stays centered within `<= 6%`.
///
/// Leaves `desired_size` unchanged whenever it already fits.
pub fn fit_font_size<F>(
    desired_size: f32,
    box_y: f32,
    box_h: f32,
    min_pad: f32,
    mut measure: F,
) -> (f32, InkMetrics, f32)
where
    F: FnMut(f32) -> InkMetrics,
{
    let initial = measure(desired_size);
    if !box_h.is_finite() || box_h <= 0.0 || desired_size <= 8.0 {
        let base = initial.centered_baseline(box_y, box_h);
        return (desired_size, initial, base);
    }
    let needed = initial.required_centered_height(min_pad);
    if needed <= box_h + 0.5 {
        let base = initial.centered_baseline(box_y, box_h);
        return (desired_size, initial, base);
    }
    let avail = (box_h - min_pad * 2.0).max(4.0);
    let ratio = avail / (needed - min_pad * 2.0).max(1.0);
    let mut size = ((desired_size * ratio * 2.0).floor() / 2.0).max(8.0);
    let mut current = measure(size);
    while current.required_centered_height(min_pad) > box_h + 0.5 && size > 8.0 {
        size = (size - 0.5).max(8.0);
        current = measure(size);
    }
    let base = current.centered_baseline(box_y, box_h);
    (size, current, base)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn centered_baseline_centers_guo_and_contains_descenders_and_accents() {
        let m = InkMetrics::from_top_down(20.0, (-15.5, 2.0), (-19.0, 5.0));
        let box_h = m.line_height() + 6.0;
        let base = m.centered_baseline(0.0, box_h);
        assert!(base + m.ink_top >= 0.0, "top clipped: {}", base + m.ink_top);
        assert!(
            base + m.ink_bottom <= box_h,
            "bottom clipped: {} > {box_h}",
            base + m.ink_bottom
        );
        let guo_mid = base + m.ref_mid();
        let err_pct = (guo_mid - box_h * 0.5).abs() / m.font_size * 100.0;
        assert!(err_pct <= 6.0, "center err {err_pct:.2}% > 6%");
    }

    #[test]
    fn fit_font_size_keeps_normal_size_and_shrinks_oversized_text() {
        let measure = |sz: f32| InkMetrics::from_top_down(sz, (-0.78 * sz, 0.10 * sz), (-0.95 * sz, 0.24 * sz));
        // 16px inside 38px voice bar: unchanged
        let (fitted, _, _) = fit_font_size(16.0, 0.0, 38.0, 1.5, measure);
        assert_eq!(fitted, 16.0);
        // 32px inside 28px button: must shrink so full ink fits inside [1.5, 26.5]
        let (fitted_small, m, base) = fit_font_size(32.0, 0.0, 28.0, 1.5, measure);
        assert!(fitted_small < 32.0);
        assert!(base + m.ink_top >= 0.0);
        assert!(base + m.ink_bottom <= 28.0);
        let err_pct = ((base + m.ref_mid()) - 14.0).abs() / fitted_small * 100.0;
        assert!(err_pct <= 6.0, "err_pct={err_pct}");
    }
}
