//! Portable tiny-skia voice bar painter shared by Windows (`PanelRenderer`) and
//! macOS visual-verification tests.
//!
//! Uses the candidate panel's exact surface painter (`PanelBackground`),
//! normal shadow (`shadow_backdrop`), and ink-centered text positioning
//! (measuring `中` instead of the line box).

use std::time::Duration;

use keytao_theme::{
    resolved_panel_shadow,
    text_metrics::{fit_font_size, InkMetrics, CENTER_REF, ENVELOPE_REF},
    voice_bar::{
        layout_voice_bar, PathCmd, Rect as BarRect, Size as BarSize, VoiceBarButtonAction,
        VoiceBarInput, VoiceBarItem, VoiceBarPhase,
    },
    FontWeight, ResolvedImeTheme, RgbaColor,
};
use tiny_skia::{
    BlendMode, Color, LineCap, LineJoin, Paint, Path, PathBuilder, Pixmap, PixmapPaint, Stroke,
    Transform,
};

#[allow(dead_code, clippy::duplicate_mod)]
#[path = "../../keytao-theme/src/panel_background.rs"]
mod panel_background;

use panel_background::{draw_rounded_rect, shadow_backdrop, Finish, PanelBackground};

#[derive(Default)]
pub(crate) struct VoiceBarBackground(PanelBackground);

impl VoiceBarBackground {
    pub(crate) fn clear(&mut self) {
        self.0.clear();
    }
}

pub(crate) trait VoiceTextPainter {
    fn text_width(&self, text: &str, size: f32, weight: FontWeight) -> f32;
    fn text_bounds(&self, text: &str, size: f32, weight: FontWeight) -> (f32, f32, f32, f32);
    #[allow(clippy::too_many_arguments)]
    fn draw_text(
        &self,
        pm: &mut Pixmap,
        text: &str,
        x: f32,
        baseline: f32,
        color_bgra: [u8; 4],
        size: f32,
        weight: FontWeight,
    );
}

#[derive(Clone, Debug)]
pub(crate) struct RenderedVoiceBar {
    pub pixels_bgra: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub shadow_inset: u32,
    pub body_width: u32,
    pub body_height: u32,
    pub button_hit: Option<(BarRect, VoiceBarButtonAction)>,
    pub next_frame: Option<Duration>,
}

fn bgra(c: RgbaColor) -> [u8; 4] {
    [c.blue, c.green, c.red, c.alpha]
}

fn tiny_color(c: RgbaColor) -> Color {
    Color::from_rgba8(c.red, c.green, c.blue, c.alpha)
}

fn build_icon_path(commands: &[PathCmd]) -> Option<Path> {
    let mut pb = PathBuilder::new();
    for &cmd in commands {
        match cmd {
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
    pb.finish()
}

fn clip_and_fade_text_layer(pm: &mut Pixmap, clip: BarRect, fade_left: f32) {
    let width = pm.width() as usize;
    let height = pm.height() as usize;
    let clip_left = clip.x;
    let clip_right = clip.right();
    let data = pm.data_mut();
    for y in 0..height {
        let row_off = y * width * 4;
        for x in 0..width {
            let cx = x as f32 + 0.5;
            let off = row_off + x * 4;
            if cx < clip_left || cx > clip_right {
                data[off] = 0;
                data[off + 1] = 0;
                data[off + 2] = 0;
                data[off + 3] = 0;
            } else if fade_left > 0.0 && cx < clip_left + fade_left {
                let factor = ((cx - clip_left) / fade_left).clamp(0.0, 1.0);
                data[off] = (data[off] as f32 * factor).round() as u8;
                data[off + 1] = (data[off + 1] as f32 * factor).round() as u8;
                data[off + 2] = (data[off + 2] as f32 * factor).round() as u8;
                data[off + 3] = (data[off + 3] as f32 * factor).round() as u8;
            }
        }
    }
}

/// Render the desktop voice bar to a premultiplied BGRA buffer (ready for Win32
/// `UpdateLayeredWindow`). Returns `None` when `phase == VoiceBarPhase::Hidden`.
#[allow(clippy::too_many_arguments)]
pub(crate) fn render_voice_bar(
    painter: &impl VoiceTextPainter,
    background: &mut VoiceBarBackground,
    theme: &ResolvedImeTheme,
    scale: f32,
    phase: VoiceBarPhase,
    text: &str,
    level: f32,
    time: Duration,
    reduce_motion: bool,
) -> Option<RenderedVoiceBar> {
    let input = VoiceBarInput {
        theme,
        scale,
        phase,
        text,
        level,
        time,
        reduce_motion,
    };
    let measure_ink = |font_size: f32, weight: FontWeight| -> InkMetrics {
        let (_, rb, _, rt) = painter.text_bounds(CENTER_REF, font_size, weight);
        let (_, eb, _, et) = painter.text_bounds(ENVELOPE_REF, font_size, weight);
        InkMetrics::from_bottom_up(font_size, (rb, rt), (eb, et))
    };
    let layout = layout_voice_bar(&input, |sample, font_size, weight| {
        let width = painter.text_width(sample, font_size, weight);
        BarSize {
            width,
            height: measure_ink(font_size, weight).line_height(),
        }
    })?;

    let body_w = (layout.size.width.ceil() as u32).max(1);
    let body_h = (layout.size.height.ceil() as u32).max(1);
    let mut body = Pixmap::new(body_w, body_h)?;
    body.fill(Color::TRANSPARENT);

    background.0.draw(
        &mut body,
        theme.panel.background_image.as_deref(),
        layout.corner_radius,
        layout.background,
        layout.border_color,
        layout.border_width,
        None,
        theme.panel.material,
        Finish::panel(theme, scale),
    );

    let mut button_hit = None;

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
                if let Some(path) = build_icon_path(commands) {
                    let sx = rect.width / *view_box;
                    let sy = rect.height / *view_box;
                    let mut transform = Transform::from_scale(sx, sy).post_translate(rect.x, rect.y);
                    if rotation_rad.abs() > 1e-5 {
                        let cx = rect.x + rect.width * 0.5;
                        let cy = rect.y + rect.height * 0.5;
                        transform = transform.post_concat(Transform::from_rotate_at(
                            rotation_rad.to_degrees(),
                            cx,
                            cy,
                        ));
                    }
                    let mut paint = Paint {
                        anti_alias: true,
                        ..Paint::default()
                    };
                    paint.set_color(tiny_color(*color));
                    let stroke = Stroke {
                        width: *stroke_width,
                        line_cap: LineCap::Round,
                        line_join: LineJoin::Round,
                        ..Stroke::default()
                    };
                    body.stroke_path(&path, &paint, &stroke, transform, None);
                }
            }
            VoiceBarItem::LevelBars {
                rects,
                corner_radius,
                color,
            } => {
                for rect in rects {
                    draw_rounded_rect(
                        &mut body,
                        rect.x,
                        rect.y,
                        rect.width,
                        rect.height,
                        *corner_radius,
                        *color,
                        *color,
                        0.0,
                    );
                }
            }
            VoiceBarItem::Text {
                text,
                x,
                clip,
                fade_left,
                font_size,
                weight,
                color,
                ..
            } => {
                if let Some(mut text_pm) = Pixmap::new(body_w, body_h) {
                    text_pm.fill(Color::TRANSPARENT);
                    let (fitted_size, _, baseline) = fit_font_size(
                        *font_size,
                        0.0,
                        layout.size.height,
                        1.5 * scale,
                        |s| measure_ink(s, *weight),
                    );
                    painter.draw_text(
                        &mut text_pm,
                        text,
                        *x,
                        baseline,
                        bgra(*color),
                        fitted_size,
                        *weight,
                    );
                    clip_and_fade_text_layer(&mut text_pm, *clip, *fade_left);
                    body.draw_pixmap(
                        0,
                        0,
                        text_pm.as_ref(),
                        &PixmapPaint {
                            blend_mode: BlendMode::SourceOver,
                            ..PixmapPaint::default()
                        },
                        Transform::identity(),
                        None,
                    );
                }
            }
            VoiceBarItem::Button {
                label,
                rect,
                corner_radius,
                background: btn_bg,
                foreground: btn_fg,
                font_size,
                weight,
                action,
                ..
            } => {
                draw_rounded_rect(
                    &mut body,
                    rect.x,
                    rect.y,
                    rect.width,
                    rect.height,
                    *corner_radius,
                    *btn_bg,
                    *btn_bg,
                    0.0,
                );
                let (fitted_size, _, baseline) = fit_font_size(
                    *font_size,
                    rect.y,
                    rect.height,
                    1.5 * scale,
                    |s| measure_ink(s, *weight),
                );
                let (btn_left, _, btn_right, _) =
                    painter.text_bounds(label, fitted_size, *weight);
                let text_x = rect.x + (rect.width - (btn_right - btn_left)) * 0.5 - btn_left;
                painter.draw_text(
                    &mut body,
                    label,
                    text_x,
                    baseline,
                    bgra(*btn_fg),
                    fitted_size,
                    *weight,
                );
                button_hit = Some((*rect, *action));
            }
        }
    }

    // Apply the panel's NORMAL shadow (pass unscaled PanelShadow + scale so
    // shadow_backdrop does not double-scale).
    let shadow = resolved_panel_shadow(theme.panel.shadow, &theme.panel.shadow_layers);
    let (final_pm, shadow_inset) = match shadow
        .and_then(|sh| shadow_backdrop(body_w, body_h, layout.corner_radius, &sh, scale))
    {
        Some((mut backdrop, inset)) => {
            backdrop.draw_pixmap(
                inset as i32,
                inset as i32,
                body.as_ref(),
                &PixmapPaint::default(),
                Transform::identity(),
                None,
            );
            (backdrop, inset)
        }
        None => (body, 0),
    };

    let button_hit = button_hit.map(|(rect, action)| {
        (
            BarRect::new(
                rect.x + shadow_inset as f32,
                rect.y + shadow_inset as f32,
                rect.width,
                rect.height,
            ),
            action,
        )
    });

    let width = final_pm.width();
    let height = final_pm.height();
    let mut pixels_bgra = final_pm.data().to_vec();
    for px in pixels_bgra.as_chunks_mut::<4>().0 {
        px.swap(0, 2);
    }

    Some(RenderedVoiceBar {
        pixels_bgra,
        width,
        height,
        shadow_inset,
        body_width: body_w,
        body_height: body_h,
        button_hit,
        next_frame: layout.next_frame,
    })
}
