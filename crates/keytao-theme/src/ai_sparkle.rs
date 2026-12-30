//! Shared AI 3-star sparkle badge & Scheme B twinkle animation for Linux and Windows tiny-skia panels.

use keytao_theme::RgbaColor;
use std::{
    f32::consts::TAU,
    sync::OnceLock,
    time::Instant,
};
use tiny_skia::{Color, FillRule, LineCap, LineJoin, Paint, PathBuilder, Pixmap, Stroke, Transform};

const CYCLE_SECS: f32 = 1.3;

pub(super) fn ai_sparkle_phase() -> f32 {
    static EPOCH: OnceLock<Instant> = OnceLock::new();
    let elapsed = EPOCH.get_or_init(Instant::now).elapsed().as_secs_f32();
    (elapsed / CYCLE_SECS).fract()
}

fn wave(phase: f32) -> f32 {
    0.5 - 0.5 * (phase * TAU).cos()
}

fn four_point_star(cx: f32, cy: f32, radius: f32, inset_ratio: f32) -> Option<tiny_skia::Path> {
    if radius <= 0.1 {
        return None;
    }
    let inset = radius * inset_ratio;
    let mut pb = PathBuilder::new();
    pb.move_to(cx, cy - radius);
    pb.line_to(cx + inset, cy - inset);
    pb.line_to(cx + radius, cy);
    pb.line_to(cx + inset, cy + inset);
    pb.line_to(cx, cy + radius);
    pb.line_to(cx - inset, cy + inset);
    pb.line_to(cx - radius, cy);
    pb.line_to(cx - inset, cy - inset);
    pb.close();
    pb.finish()
}

fn paint_color(color: RgbaColor, opacity: f32) -> Paint<'static> {
    let mut paint = Paint::default();
    paint.anti_alias = true;
    let alpha = ((color.alpha as f32 / 255.0) * opacity.clamp(0.0, 1.0) * 255.0).round() as u8;
    paint.set_color(Color::from_rgba8(color.red, color.green, color.blue, alpha));
    paint
}

/// Draws the unified 3-star AI sparkle icon centered at `(cx, cy)` inside a `size × size` box.
///
/// - When `loading_phase` is `Some(phase)` (`0.0..1.0`), renders the Scheme B twinkle animation:
///   soft glow halo + main star breathing + two sub-stars alternating twinkle.
/// - When `loading_phase` is `None`, renders the crisp static AI indicator for AI-provided results.
pub(super) fn draw_ai_sparkle(
    pm: &mut Pixmap,
    cx: f32,
    cy: f32,
    size: f32,
    color: RgbaColor,
    loading_phase: Option<f32>,
) {
    let unit = size / 24.0;
    let left = cx - size * 0.5;
    let top = cy - size * 0.5;

    let (glow_alpha, main_scale, main_alpha, sub1_scale, sub1_alpha, sub2_scale, sub2_alpha) =
        if let Some(phase) = loading_phase {
            let main_w = wave(phase);
            let sub1_w = wave((phase * 1.18).fract());
            let sub2_w = wave((phase * 1.18 + 0.5).fract());
            (
                0.08 + 0.18 * main_w,
                0.90 + 0.16 * main_w,
                0.55 + 0.45 * main_w,
                0.45 + 0.77 * sub1_w,
                0.14 + 0.86 * sub1_w,
                0.45 + 0.77 * sub2_w,
                0.14 + 0.86 * sub2_w,
            )
        } else {
            (0.0, 1.0, 1.0, 1.0, 0.78, 1.0, 0.55)
        };

    if glow_alpha > 0.005 {
        let glow_radius = size * (0.46 + 0.08 * wave(loading_phase.unwrap_or(0.0)));
        if let Some(circle) = PathBuilder::from_circle(cx, cy, glow_radius) {
            let paint = paint_color(color, glow_alpha);
            pm.fill_path(
                &circle,
                &paint,
                FillRule::Winding,
                Transform::identity(),
                None,
            );
        }
    }

    let stars = [
        (10.5_f32, 11.5_f32, 8.0_f32, 0.28_f32, main_scale, main_alpha),
        (18.5, 5.5, 3.2, 0.30, sub1_scale, sub1_alpha),
        (18.0, 18.0, 2.7, 0.30, sub2_scale, sub2_alpha),
    ];

    for (sx, sy, base_r, inset_ratio, scale, alpha) in stars {
        if let Some(path) = four_point_star(
            left + sx * unit,
            top + sy * unit,
            base_r * unit * scale,
            inset_ratio,
        ) {
            let paint = paint_color(color, alpha);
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

/// Draws the Tabler `history` icon (`M12 8v4l2 2 M3.05 11a9 9 0 1 1 .5 4 m-.5 5v-5h5`)
/// centered at `(cx, cy)` inside a `size × size` box. Static (never animated).
pub(super) fn draw_habit_history(
    pm: &mut Pixmap,
    cx: f32,
    cy: f32,
    size: f32,
    color: RgbaColor,
) {
    if size <= 1.0 {
        return;
    }
    let unit = size / 24.0;
    let left = cx - size * 0.5;
    let top = cy - size * 0.5;
    let px = |x: f32| left + x * unit;
    let py = |y: f32| top + y * unit;

    let mut pb = PathBuilder::new();

    // Clock hands: M 12 8 L 12 12 L 14 14
    pb.move_to(px(12.0), py(8.0));
    pb.line_to(px(12.0), py(12.0));
    pb.line_to(px(14.0), py(14.0));

    // Arc: M 3.05 11 A 9 9 0 1 1 3.55 15 (clockwise around (12, 12), radius 9)
    let start_angle = (-1.0_f32).atan2(-8.95);
    let mut end_angle = (3.0_f32).atan2(-8.45);
    if end_angle <= start_angle {
        end_angle += TAU;
    }
    let steps = 48;
    let r = 9.0_f32;
    for i in 0..=steps {
        let t = i as f32 / steps as f32;
        let angle = start_angle + (end_angle - start_angle) * t;
        let x = px(12.0 + r * angle.cos());
        let y = py(12.0 + r * angle.sin());
        if i == 0 {
            pb.move_to(x, y);
        } else {
            pb.line_to(x, y);
        }
    }

    // Counterclockwise arrowhead: M 3.05 20 L 3.05 15 L 8.05 15
    pb.move_to(px(3.05), py(20.0));
    pb.line_to(px(3.05), py(15.0));
    pb.line_to(px(8.05), py(15.0));

    if let Some(path) = pb.finish() {
        let paint = paint_color(color, 1.0);
        let stroke = Stroke {
            width: (2.0 * unit).max(1.25),
            line_cap: LineCap::Round,
            line_join: LineJoin::Round,
            ..Stroke::default()
        };
        pm.stroke_path(&path, &paint, &stroke, Transform::identity(), None);
    }
}
