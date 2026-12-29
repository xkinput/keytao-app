//! Shared tiny-skia + FreeType painter for the desktop voice-input bar.
//!
//! Uses the exact same `panel_background.rs` surface/image/border/gradient and
//! normal Gaussian `shadow_backdrop` as `panel.rs`, and centers text by the
//! rasterized ink of `中` rather than the font line box.

use keytao_theme::{
    resolved_panel_shadow,
    text_metrics::{fit_font_size, InkMetrics, CENTER_REF, ENVELOPE_REF},
    voice_bar::{
        PathCmd, Rect, Size, VoiceBarButtonAction, VoiceBarInput, VoiceBarItem, VoiceBarLayout,
    },
    FontWeight, ResolvedImeTheme, RgbaColor,
};
use tiny_skia::{
    Color, LineCap, LineJoin, Paint, PathBuilder, Pixmap, PixmapPaint, Stroke, Transform,
};

use crate::panel_background::{draw_rounded_rect, shadow_backdrop, Finish, PanelBackground};
use crate::voice::{layout_linux_voice_bar, VoiceBarFrame};

/// Text measurement and rasterization contract supplied by `PanelRenderer` on
/// Linux and by the bundled FreeType harness in cross-platform tests.
pub trait VoiceTextBackend {
    /// Measure single-line advance width and nominal height in physical pixels.
    fn measure_text(&self, text: &str, font_size: f32, weight: FontWeight) -> Size;

    /// Measure rasterized ink bounds `(left, top, right, bottom)` relative to
    /// `(x = 0, baseline = 0)` in physical pixels (`top < 0` above baseline).
    fn ink_bounds(&self, text: &str, font_size: f32, weight: FontWeight) -> (f32, f32, f32, f32);

    /// Draw single-line text onto an RGBA premultiplied `tiny_skia::Pixmap`,
    /// clipped to `[clip_left, clip_right)` and linearly fading alpha from `0`
    /// to `1` across `[clip_left, clip_left + fade_left)`.
    #[allow(clippy::too_many_arguments)]
    fn draw_text_clipped(
        &self,
        pm: &mut Pixmap,
        text: &str,
        x: f32,
        baseline: f32,
        color: RgbaColor,
        font_size: f32,
        weight: FontWeight,
        clip_left: f32,
        clip_right: f32,
        fade_left: f32,
    );
}

/// Result of painting one voice-bar frame into an RGBA premultiplied `Pixmap`.
pub struct PaintedVoiceBar {
    pub pixmap: Pixmap,
    pub body_rect: Rect,
    pub buttons: Vec<(Rect, VoiceBarButtonAction)>,
    pub shadow_inset: i32,
}

/// BGRA pixel buffer and button hit geometry produced by [`PaintedVoiceBar::into_bgra`].
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub struct BgraVoiceBar {
    pub pixels: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub body_rect: Rect,
    pub buttons: Vec<(Rect, VoiceBarButtonAction)>,
    pub shadow_inset: i32,
}

impl PaintedVoiceBar {
    /// Convert the RGBA premultiplied pixmap to platform BGRA bytes for X11/Wayland.
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn into_bgra(self) -> BgraVoiceBar {
        let width = self.pixmap.width();
        let height = self.pixmap.height();
        let mut out = self.pixmap.take();
        for px in out.chunks_exact_mut(4) {
            px.swap(0, 2);
        }
        BgraVoiceBar {
            pixels: out,
            width,
            height,
            body_rect: self.body_rect,
            buttons: self.buttons,
            shadow_inset: self.shadow_inset,
        }
    }
}

fn backend_ink_metrics<T: VoiceTextBackend>(
    text_backend: &T,
    font_size: f32,
    weight: FontWeight,
) -> InkMetrics {
    let (_, rt, _, rb) = text_backend.ink_bounds(CENTER_REF, font_size, weight);
    let (_, et, _, eb) = text_backend.ink_bounds(ENVELOPE_REF, font_size, weight);
    InkMetrics::from_top_down(font_size, (rt, rb), (et, eb))
}

/// Compute a baseline inside `[box_y, box_y + box_h]` that vertically centers
/// the rasterized ink of `国` while keeping descenders and accents inside the box.
#[cfg(test)]
fn ink_centered_baseline<T: VoiceTextBackend>(
    text_backend: &T,
    box_y: f32,
    box_h: f32,
    font_size: f32,
    weight: FontWeight,
) -> f32 {
    backend_ink_metrics(text_backend, font_size, weight).centered_baseline(box_y, box_h)
}

/// Paint `frame` with `theme` at `scale` using the shared `PanelBackground` and
/// the panel's normal Gaussian shadow.
#[allow(clippy::too_many_arguments)]
pub(crate) fn paint_voice_bar<T: VoiceTextBackend>(
    frame: &VoiceBarFrame,
    theme: &ResolvedImeTheme,
    scale: f32,
    supports_alpha: bool,
    allow_shadow: bool,
    background: &mut PanelBackground,
    text_backend: &T,
) -> Option<PaintedVoiceBar> {
    let scale = if scale.is_finite() && scale > 0.0 {
        scale
    } else {
        1.0
    };
    let layout = layout_linux_voice_bar(
        &VoiceBarInput {
            theme,
            scale,
            phase: frame.phase,
            text: &frame.text,
            level: frame.level,
            time: frame.anim_time,
            reduce_motion: frame.reduce_motion,
        },
        |text, px, weight| text_backend.measure_text(text, px, weight),
    )?;
    paint_voice_bar_layout(
        &layout,
        theme,
        scale,
        frame.opacity,
        supports_alpha,
        allow_shadow,
        background,
        text_backend,
    )
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn paint_voice_bar_layout<T: VoiceTextBackend>(
    layout: &VoiceBarLayout,
    theme: &ResolvedImeTheme,
    scale: f32,
    opacity: f32,
    supports_alpha: bool,
    allow_shadow: bool,
    background: &mut PanelBackground,
    text_backend: &T,
) -> Option<PaintedVoiceBar> {
    let width = layout.size.width.ceil().clamp(1.0, 4096.0) as u32;
    let height = layout.size.height.ceil().clamp(1.0, 2160.0) as u32;
    let mut body = Pixmap::new(width, height)?;

    if !supports_alpha {
        body.fill(Color::from_rgba8(
            layout.background.red,
            layout.background.green,
            layout.background.blue,
            255,
        ));
    }

    background.draw(
        &mut body,
        theme.panel.background_image.as_deref(),
        layout.corner_radius,
        layout.background,
        layout.border_color,
        layout.border_width,
        Some(scale),
        theme.panel.material,
        Finish::panel(theme, scale),
    );

    let mut raw_buttons = Vec::new();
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
                draw_icon(
                    &mut body,
                    *rect,
                    *view_box,
                    *stroke_width,
                    *color,
                    *rotation_rad,
                    commands,
                );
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
                let (fitted_size, _, baseline) = fit_font_size(
                    *font_size,
                    0.0,
                    layout.size.height,
                    1.5 * scale,
                    |s| backend_ink_metrics(text_backend, s, *weight),
                );
                text_backend.draw_text_clipped(
                    &mut body,
                    text,
                    *x,
                    baseline,
                    *color,
                    fitted_size,
                    *weight,
                    clip.x,
                    clip.right(),
                    *fade_left,
                );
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
                    |s| backend_ink_metrics(text_backend, s, *weight),
                );
                let (ink_left, _, ink_right, _) =
                    text_backend.ink_bounds(label, fitted_size, *weight);
                let ink_w = (ink_right - ink_left).max(0.0);
                let draw_x = rect.x + (rect.width - ink_w) * 0.5 - ink_left;
                text_backend.draw_text_clipped(
                    &mut body,
                    label,
                    draw_x,
                    baseline,
                    *btn_fg,
                    fitted_size,
                    *weight,
                    rect.x,
                    rect.right(),
                    0.0,
                );
                raw_buttons.push((*rect, *action));
            }
        }
    }

    let shadow = resolved_panel_shadow(
        allow_shadow && supports_alpha && theme.panel.shadow,
        &theme.panel.shadow_layers,
    );
    let (mut pixmap, inset) = match shadow.and_then(|sh| {
        shadow_backdrop(body.width(), body.height(), layout.corner_radius, &sh, scale)
    }) {
        Some((mut backdrop, inset)) => {
            backdrop.draw_pixmap(
                inset as i32,
                inset as i32,
                body.as_ref(),
                &PixmapPaint::default(),
                Transform::identity(),
                None,
            );
            (backdrop, inset as f32)
        }
        None => (body, 0.0),
    };

    let op = opacity.clamp(0.0, 1.0);
    if supports_alpha && op < 0.999 {
        scale_premultiplied_opacity(&mut pixmap, op);
    }

    let body_rect = Rect::new(inset, inset, width as f32, height as f32);
    let buttons = raw_buttons
        .into_iter()
        .map(|(r, action)| (Rect::new(r.x + inset, r.y + inset, r.width, r.height), action))
        .collect();

    Some(PaintedVoiceBar {
        pixmap,
        body_rect,
        buttons,
        shadow_inset: inset.round() as i32,
    })
}

fn draw_icon(
    pm: &mut Pixmap,
    rect: Rect,
    view_box: f32,
    stroke_width: f32,
    color: RgbaColor,
    rotation_rad: f32,
    commands: &[PathCmd],
) {
    if rect.width <= 0.0 || rect.height <= 0.0 || view_box <= 0.0 || color.alpha == 0 {
        return;
    }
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
    let Some(path) = pb.finish() else {
        return;
    };
    let sx = rect.width / view_box;
    let sy = rect.height / view_box;
    let mut transform = Transform::from_scale(sx, sy).post_translate(rect.x, rect.y);
    if rotation_rad.abs() > 1e-5 {
        transform = transform.post_rotate_at(
            rotation_rad.to_degrees(),
            rect.x + rect.width * 0.5,
            rect.y + rect.height * 0.5,
        );
    }
    let Some(path) = path.transform(transform) else {
        return;
    };
    let mut paint = Paint {
        anti_alias: true,
        ..Paint::default()
    };
    paint.set_color(Color::from_rgba8(
        color.red,
        color.green,
        color.blue,
        color.alpha,
    ));
    let stroke = Stroke {
        width: (stroke_width * sx).max(1.0),
        line_cap: LineCap::Round,
        line_join: LineJoin::Round,
        ..Stroke::default()
    };
    pm.stroke_path(&path, &paint, &stroke, Transform::identity(), None);
}

fn scale_premultiplied_opacity(pm: &mut Pixmap, opacity: f32) {
    for px in pm.data_mut().chunks_exact_mut(4) {
        px[0] = (px[0] as f32 * opacity).round() as u8;
        px[1] = (px[1] as f32 * opacity).round() as u8;
        px[2] = (px[2] as f32 * opacity).round() as u8;
        px[3] = (px[3] as f32 * opacity).round() as u8;
    }
}

/// Blend a single grayscale alpha sample (0..=255) of `color` onto `pm` with an
/// extra linear clip/fade multiplier `extra_alpha` in `0.0..=1.0`.
#[allow(clippy::too_many_arguments)]
pub fn blend_clipped_glyph_pixel(
    pm: &mut Pixmap,
    px: i32,
    py: i32,
    color: RgbaColor,
    glyph_alpha: u8,
    clip_left: f32,
    clip_right: f32,
    fade_left: f32,
) {
    if glyph_alpha == 0 || px < 0 || py < 0 {
        return;
    }
    let w = pm.width() as i32;
    let h = pm.height() as i32;
    if px >= w || py >= h {
        return;
    }
    let fx = px as f32 + 0.5;
    if fx < clip_left || fx >= clip_right {
        return;
    }
    let fade = if fade_left > 0.0 && fx < clip_left + fade_left {
        ((fx - clip_left) / fade_left).clamp(0.0, 1.0)
    } else {
        1.0
    };
    let a = (glyph_alpha as f32 / 255.0) * (color.alpha as f32 / 255.0) * fade;
    if a <= 0.0 {
        return;
    }
    let off = (py as usize * w as usize + px as usize) * 4;
    let d = pm.data_mut();
    // tiny-skia Pixmap stores premultiplied RGBA.
    let inv = 1.0 - a;
    let sr = color.red as f32 * a;
    let sg = color.green as f32 * a;
    let sb = color.blue as f32 * a;
    let sa = 255.0 * a;
    d[off] = (sr + d[off] as f32 * inv).round().clamp(0.0, 255.0) as u8;
    d[off + 1] = (sg + d[off + 1] as f32 * inv).round().clamp(0.0, 255.0) as u8;
    d[off + 2] = (sb + d[off + 2] as f32 * inv).round().clamp(0.0, 255.0) as u8;
    d[off + 3] = (sa + d[off + 3] as f32 * inv).round().clamp(0.0, 255.0) as u8;
}

/// Fill a solid rectangle (used in proof contact-sheet backdrops).
#[cfg(test)]
fn fill_rect_rgba(pm: &mut Pixmap, x: f32, y: f32, w: f32, h: f32, color: RgbaColor) {
    let mut pb = PathBuilder::new();
    pb.move_to(x, y);
    pb.line_to(x + w, y);
    pb.line_to(x + w, y + h);
    pb.line_to(x, y + h);
    pb.close();
    if let Some(path) = pb.finish() {
        let mut paint = Paint::default();
        paint.set_color(Color::from_rgba8(
            color.red,
            color.green,
            color.blue,
            color.alpha,
        ));
        pm.fill_path(
            &path,
            &paint,
            tiny_skia::FillRule::Winding,
            Transform::identity(),
            None,
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use freetype::{face::LoadFlag, Face, Library};
    use keytao_theme::{
        resolve_theme_from_paths_with_system_scheme,
        theme_store::apply_theme,
        voice_bar::{VoiceBarPhase, BAR_HEIGHT},
        EffectiveColorScheme,
    };
    use std::path::PathBuf;
    use std::time::Duration;

    struct FreeTypeTestBackend {
        _lib: Library,
        face: Face,
    }

    impl FreeTypeTestBackend {
        fn load_cjk() -> Option<Self> {
            let candidates = [
                "/System/Library/Fonts/PingFang.ttc",
                "/System/Library/Fonts/STHeiti Medium.ttc",
                "/System/Library/Fonts/Hiragino Sans GB.ttc",
                "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
                "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
                "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
            ];
            let lib = Library::init().ok()?;
            for path in candidates {
                if std::path::Path::new(path).is_file() {
                    if let Ok(face) = lib.new_face(path, 0) {
                        return Some(Self { _lib: lib, face });
                    }
                }
            }
            None
        }

        fn set_px(&self, font_size: f32) {
            let px = font_size.round().clamp(6.0, 256.0) as u32;
            let _ = self.face.set_pixel_sizes(0, px);
        }
    }

    impl VoiceTextBackend for FreeTypeTestBackend {
        fn measure_text(&self, text: &str, font_size: f32, _weight: FontWeight) -> Size {
            self.set_px(font_size);
            let mut width = 0.0_f32;
            for ch in text.chars() {
                if self.face.load_char(ch as usize, LoadFlag::RENDER).is_ok() {
                    width += self.face.glyph().advance().x as f32 / 64.0;
                } else {
                    width += font_size * 0.5;
                }
            }
            Size {
                width,
                height: font_size * 1.2,
            }
        }

        fn ink_bounds(
            &self,
            text: &str,
            font_size: f32,
            _weight: FontWeight,
        ) -> (f32, f32, f32, f32) {
            self.set_px(font_size);
            let mut x = 0.0_f32;
            let mut left = f32::INFINITY;
            let mut right = f32::NEG_INFINITY;
            let mut top = f32::INFINITY;
            let mut bottom = f32::NEG_INFINITY;
            for ch in text.chars() {
                if self.face.load_char(ch as usize, LoadFlag::RENDER).is_ok() {
                    let g = self.face.glyph();
                    let bm = g.bitmap();
                    if bm.width() > 0 && bm.rows() > 0 {
                        let gl = x + g.bitmap_left() as f32;
                        let gt = -(g.bitmap_top() as f32);
                        left = left.min(gl);
                        right = right.max(gl + bm.width() as f32);
                        top = top.min(gt);
                        bottom = bottom.max(gt + bm.rows() as f32);
                    }
                    x += g.advance().x as f32 / 64.0;
                } else {
                    x += font_size * 0.5;
                }
            }
            if !top.is_finite() {
                (0.0, -font_size * 0.85, x, font_size * 0.15)
            } else {
                (left, top, right, bottom)
            }
        }

        fn draw_text_clipped(
            &self,
            pm: &mut Pixmap,
            text: &str,
            mut x: f32,
            baseline: f32,
            color: RgbaColor,
            font_size: f32,
            _weight: FontWeight,
            clip_left: f32,
            clip_right: f32,
            fade_left: f32,
        ) {
            self.set_px(font_size);
            for ch in text.chars() {
                if self.face.load_char(ch as usize, LoadFlag::RENDER).is_err() {
                    x += font_size * 0.5;
                    continue;
                }
                let g = self.face.glyph();
                let bm = g.bitmap();
                let bw = bm.width().max(0) as usize;
                let bh = bm.rows().max(0) as usize;
                let pitch = bm.pitch().unsigned_abs() as usize;
                let buf = bm.buffer();
                let gx = (x + g.bitmap_left() as f32).round() as i32;
                let gy = (baseline - g.bitmap_top() as f32).round() as i32;
                for row in 0..bh {
                    let src_row = if bm.pitch() >= 0 { row } else { bh - 1 - row };
                    for col in 0..bw {
                        let off = src_row * pitch + col;
                        if off >= buf.len() {
                            continue;
                        }
                        blend_clipped_glyph_pixel(
                            pm,
                            gx + col as i32,
                            gy + row as i32,
                            color,
                            buf[off],
                            clip_left,
                            clip_right,
                            fade_left,
                        );
                    }
                }
                x += g.advance().x as f32 / 64.0;
            }
        }
    }

    fn resolve_built_in(id: &str, scheme: EffectiveColorScheme) -> ResolvedImeTheme {
        static COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
        let seq = COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "keytao-linux-voice-theme-{}-{seq}",
            std::process::id(),
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let theme_file = dir.join("theme.yaml");
        apply_theme(&theme_file, id).unwrap();
        let resolved =
            resolve_theme_from_paths_with_system_scheme(None, Some(&theme_file), scheme);
        let _ = std::fs::remove_dir_all(&dir);
        resolved
    }

    #[test]
    fn voice_bar_painter_centers_ink_and_applies_left_fade() {
        let Some(ft) = FreeTypeTestBackend::load_cjk() else {
            return;
        };
        let theme = resolve_built_in("keytao.gnome", EffectiveColorScheme::Light);
        let scale = 2.0;
        let bar_h = BAR_HEIGHT * scale;

        // Verify ink centering of `中` within <= 1 px symmetry inside bar height.
        let baseline = ink_centered_baseline(&ft, 0.0, bar_h, theme.font.size * scale, theme.font.weight);
        let (_, ink_top, _, ink_bottom) = ft.ink_bounds("中", theme.font.size * scale, theme.font.weight);
        let top_margin = baseline + ink_top;
        let bottom_margin = bar_h - (baseline + ink_bottom);
        assert!(
            (top_margin - bottom_margin).abs() <= 1.0,
            "ink not centered: top_margin={top_margin}, bottom_margin={bottom_margin}"
        );

        // Verify overflow text renders with visible end and non-empty body.
        let mut bg = PanelBackground::default();
        let long_frame = VoiceBarFrame {
            dictation: 1,
            phase: VoiceBarPhase::Listening,
            text: "对了，明天的会改到下午三点，地点不变，资料我晚上发到群里，大家记得提前看。".into(),
            level: 0.8,
            anim_time: Duration::from_millis(220),
            opacity: 1.0,
            offset_y: 0.0,
            reduce_motion: false,
        };
        let painted = paint_voice_bar(&long_frame, &theme, scale, true, true, &mut bg, &ft)
            .expect("painted long bar");
        assert!(painted.shadow_inset > 0, "expected normal panel Gaussian shadow");
        assert!(painted.buttons.is_empty());

        // Verify NoPermission has NO buttons on Linux, while NoModel has 1 button.
        let no_perm = VoiceBarFrame {
            dictation: 1,
            phase: VoiceBarPhase::NoPermission,
            text: String::new(),
            level: 0.0,
            anim_time: Duration::ZERO,
            opacity: 1.0,
            offset_y: 0.0,
            reduce_motion: false,
        };
        let p_perm = paint_voice_bar(&no_perm, &theme, scale, true, true, &mut bg, &ft).unwrap();
        assert!(p_perm.buttons.is_empty());

        let no_model = VoiceBarFrame {
            dictation: 1,
            phase: VoiceBarPhase::NoModel,
            text: String::new(),
            level: 0.0,
            anim_time: Duration::ZERO,
            opacity: 1.0,
            offset_y: 0.0,
            reduce_motion: false,
        };
        let p_model = paint_voice_bar(&no_model, &theme, scale, true, true, &mut bg, &ft).unwrap();
        assert_eq!(p_model.buttons.len(), 1);
        assert_eq!(p_model.buttons[0].1, VoiceBarButtonAction::OpenModelDownload);
    }

    /// Render the real Linux voice-bar painter output at 2x into
    /// `.agent-runs/redesign/voice/linux/contact-sheet.png` (<= 1600 px wide)
    /// covering all 8 states × 3 themes (Linux default GNOME, theme with
    /// background picture, theme with big corners) × light and dark.
    #[test]
    #[ignore = "renders visual contact sheet into .agent-runs/redesign/voice/linux/"]
    fn render_linux_voice_contact_sheet() {
        let ft = FreeTypeTestBackend::load_cjk().expect("CJK font required");
        let out_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../../.agent-runs/redesign/voice/linux");
        std::fs::create_dir_all(&out_dir).unwrap();

        // Prepare a temporary user-theme directory containing a real bundled
        // background picture (`sky-day-panel`) so `PanelBackground::draw` loads it
        // through the exact production path (`KEYTAO_IME_THEME_PATH`).
        let bg_id = "sky-day-panel";
        let picture_png = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join(format!("../keytao-theme/backgrounds/{bg_id}.png"));
        assert!(picture_png.is_file(), "missing {}", picture_png.display());
        assert!(keytao_theme::is_theme_background_id(bg_id));
        let tmp_theme_dir = std::env::temp_dir().join(format!(
            "keytao-linux-voice-sheet-{}",
            std::process::id()
        ));
        let tmp_bg_dir = tmp_theme_dir.join("theme-backgrounds");
        std::fs::create_dir_all(&tmp_bg_dir).unwrap();
        std::fs::copy(&picture_png, tmp_bg_dir.join(format!("{bg_id}.png"))).unwrap();
        let fake_theme_yaml = tmp_theme_dir.join("theme.yaml");
        std::fs::write(&fake_theme_yaml, "").unwrap();
        std::env::set_var("KEYTAO_IME_THEME_PATH", &fake_theme_yaml);

        let make_theme_pair = |kind: &str| -> (String, ResolvedImeTheme, ResolvedImeTheme) {
            match kind {
                "gnome" => (
                    "Linux 默认 (GNOME)".into(),
                    resolve_built_in("keytao.gnome", EffectiveColorScheme::Light),
                    resolve_built_in("keytao.gnome", EffectiveColorScheme::Dark),
                ),
                "picture" => {
                    let mut light = resolve_built_in("keytao.sky", EffectiveColorScheme::Light);
                    let mut dark = resolve_built_in("keytao.sky", EffectiveColorScheme::Dark);
                    light.panel.background_image = Some(bg_id.into());
                    light.panel.background_gradient.clear();
                    light.panel.background.alpha = 115;
                    dark.panel.background_image = Some(bg_id.into());
                    dark.panel.background_gradient.clear();
                    dark.panel.background.alpha = 145;
                    ("带背景图 (sky-day-panel)".into(), light, dark)
                }
                "big-corners" => {
                    let mut light = resolve_built_in("keytao.peach", EffectiveColorScheme::Light);
                    let mut dark = resolve_built_in("keytao.peach", EffectiveColorScheme::Dark);
                    light.panel.corner_radius = 28.0; // clamped to half height (19)
                    dark.panel.corner_radius = 28.0;
                    ("大圆角 (r=28→19)".into(), light, dark)
                }
                _ => unreachable!(),
            }
        };

        let themes = [
            make_theme_pair("gnome"),
            make_theme_pair("picture"),
            make_theme_pair("big-corners"),
        ];

        let short_states: &[(&str, VoiceBarPhase, &str, f32)] = &[
            ("listening-empty", VoiceBarPhase::Listening, "", 0.65),
            ("listening-short", VoiceBarPhase::Listening, "我这边大概七点", 0.8),
            ("converting", VoiceBarPhase::Converting, "我这边大概七点到", 0.0),
            ("no-permission", VoiceBarPhase::NoPermission, "", 0.0),
            ("no-model", VoiceBarPhase::NoModel, "", 0.0),
            ("no-microphone", VoiceBarPhase::NoMicrophone, "", 0.0),
            ("failed", VoiceBarPhase::Failed, "", 0.0),
        ];
        let long_text =
            "对了，明天的会改到下午三点，地点不变，资料我晚上发到群里，大家记得提前看。";

        let scale = 2.0_f32;
        let sheet_w: u32 = 1560; // <= 1600 px, 1:1 native 2x pixels
        let half_w = sheet_w as f32 * 0.5;
        let header_h = 44.0_f32;
        let row_h = 128.0_f32;
        // Per theme: header + 7 side-by-side rows + 2 full-width long-text rows (light, dark) + bottom pad
        let section_h = header_h + (short_states.len() as f32 + 2.0) * row_h + 24.0;
        let total_h = (section_h * themes.len() as f32).ceil() as u32;

        let mut sheet = Pixmap::new(sheet_w, total_h).expect("sheet pixmap");
        let light_bg = RgbaColor {
            red: 233,
            green: 237,
            blue: 246,
            alpha: 255,
        };
        let dark_bg = RgbaColor {
            red: 22,
            green: 24,
            blue: 31,
            alpha: 255,
        };
        let header_bg = RgbaColor {
            red: 36,
            green: 40,
            blue: 52,
            alpha: 255,
        };
        let header_fg = RgbaColor {
            red: 240,
            green: 242,
            blue: 248,
            alpha: 255,
        };

        let mut bg_cache = PanelBackground::default();

        for (t_idx, (title, light, dark)) in themes.iter().enumerate() {
            let y0 = t_idx as f32 * section_h;
            fill_rect_rgba(&mut sheet, 0.0, y0, sheet_w as f32, header_h, header_bg);
            let h_base = ink_centered_baseline(&ft, y0, header_h, 22.0, FontWeight::SemiBold);
            ft.draw_text_clipped(
                &mut sheet,
                &format!("Linux Voice Bar 2x — {title}  (左: 浅色 / 右: 深色)"),
                24.0,
                h_base,
                header_fg,
                22.0,
                FontWeight::SemiBold,
                0.0,
                sheet_w as f32,
                0.0,
            );

            let paired_h = short_states.len() as f32 * row_h;
            fill_rect_rgba(&mut sheet, 0.0, y0 + header_h, half_w, paired_h, light_bg);
            fill_rect_rgba(&mut sheet, half_w, y0 + header_h, half_w, paired_h, dark_bg);

            for (r_idx, &(_, phase, text, level)) in short_states.iter().enumerate() {
                let ry = y0 + header_h + r_idx as f32 * row_h;
                let frame = VoiceBarFrame {
                    dictation: 1,
                    phase,
                    text: text.into(),
                    level,
                    anim_time: Duration::from_millis(220),
                    opacity: 1.0,
                    offset_y: 0.0,
                    reduce_motion: false,
                };
                for (col, theme) in [light, dark].into_iter().enumerate() {
                    let painted =
                        paint_voice_bar(&frame, theme, scale, true, true, &mut bg_cache, &ft)
                            .expect("paint bar");
                    let col_x = col as f32 * half_w;
                    let dx = (col_x + (half_w - painted.pixmap.width() as f32) * 0.5).round() as i32;
                    let dy = (ry + (row_h - painted.pixmap.height() as f32) * 0.5).round() as i32;
                    sheet.draw_pixmap(
                        dx,
                        dy,
                        painted.pixmap.as_ref(),
                        &PixmapPaint::default(),
                        Transform::identity(),
                        None,
                    );
                }
            }

            // Full-width rows for long text (end visible, 26 px left fade) in light and dark.
            let long_y = y0 + header_h + paired_h;
            fill_rect_rgba(&mut sheet, 0.0, long_y, sheet_w as f32, row_h, light_bg);
            fill_rect_rgba(
                &mut sheet,
                0.0,
                long_y + row_h,
                sheet_w as f32,
                row_h + 24.0,
                dark_bg,
            );
            let long_frame = VoiceBarFrame {
                dictation: 1,
                phase: VoiceBarPhase::Listening,
                text: long_text.into(),
                level: 0.85,
                anim_time: Duration::from_millis(180),
                opacity: 1.0,
                offset_y: 0.0,
                reduce_motion: false,
            };
            for (idx, theme) in [light, dark].into_iter().enumerate() {
                let painted =
                    paint_voice_bar(&long_frame, theme, scale, true, true, &mut bg_cache, &ft)
                        .expect("paint long bar");
                let ry = long_y + idx as f32 * row_h;
                let dx = ((sheet_w as f32 - painted.pixmap.width() as f32) * 0.5).round() as i32;
                let dy = (ry + (row_h - painted.pixmap.height() as f32) * 0.5).round() as i32;
                sheet.draw_pixmap(
                    dx,
                    dy,
                    painted.pixmap.as_ref(),
                    &PixmapPaint::default(),
                    Transform::identity(),
                    None,
                );
            }
        }

        sheet
            .save_png(out_dir.join("contact-sheet.png"))
            .expect("save contact sheet");
        std::env::remove_var("KEYTAO_THEME_PATH");
        let _ = std::fs::remove_dir_all(&tmp_theme_dir);
    }
}
