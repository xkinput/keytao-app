//! Shared by the Windows and Linux raster panels, which both use tiny-skia.

use keytao_theme::{PanelMaterial, PanelShadow, ResolvedImeTheme, RgbaColor};
use std::{
    fs,
    io::Read,
    path::{Path as FilePath, PathBuf},
    time::{Duration, Instant, SystemTime},
};
use tiny_skia::*;

#[derive(Default)]
pub(super) struct PanelBackground {
    id: String,
    stamp: Option<(u64, SystemTime)>,
    checked: Option<Instant>,
    image: Option<Pixmap>,
}

/// What a surface has beyond its solid color. Without stops the color stays.
#[derive(Clone, Copy, Default)]
pub(super) struct Finish<'a> {
    stops: &'a [RgbaColor],
    angle: f32,
    /// A light line inside the top border, with its width.
    highlight: Option<(RgbaColor, f32)>,
}

impl<'a> Finish<'a> {
    pub(super) fn panel(theme: &'a ResolvedImeTheme, scale: f32) -> Self {
        let panel = &theme.panel;
        Self {
            stops: &panel.background_gradient,
            angle: panel.background_gradient_angle.unwrap_or(180.0),
            highlight: panel.highlight_color.map(|color| (color, scale)),
        }
    }

    pub(super) fn mode_hint(theme: &'a ResolvedImeTheme, scale: f32) -> Self {
        if theme.mode_hint_follows_panel() {
            Self::panel(theme, scale)
        } else {
            Self::default()
        }
    }

    pub(super) fn selection(theme: &'a ResolvedImeTheme) -> Self {
        let candidate = &theme.candidate;
        Self {
            stops: &candidate.selected_background_gradient,
            angle: candidate.selected_background_gradient_angle.unwrap_or(180.0),
            highlight: None,
        }
    }

    /// The CSS geometry of a linear gradient: 180 runs down, 90 to the right.
    fn shader(&self, x: f32, y: f32, width: f32, height: f32) -> Option<Shader<'static>> {
        if self.stops.len() < 2 {
            return None;
        }
        let (sin, cos) = self.angle.to_radians().sin_cos();
        let half = ((width * sin).abs() + (height * cos).abs()) * 0.5;
        let (center_x, center_y) = (x + width * 0.5, y + height * 0.5);
        let last = (self.stops.len() - 1) as f32;
        LinearGradient::new(
            Point::from_xy(center_x - sin * half, center_y + cos * half),
            Point::from_xy(center_x + sin * half, center_y - cos * half),
            self.stops
                .iter()
                .enumerate()
                .map(|(index, color)| GradientStop::new(index as f32 / last, tiny_color(*color)))
                .collect(),
            SpreadMode::Pad,
            Transform::identity(),
        )
    }
}

impl PanelBackground {
    #[allow(clippy::too_many_arguments)]
    pub(super) fn draw(
        &mut self,
        pm: &mut Pixmap,
        id: Option<&str>,
        radius: f32,
        fill: RgbaColor,
        border: RgbaColor,
        border_width: f32,
        image_scale: Option<f32>,
        material: PanelMaterial,
        finish: Finish,
    ) {
        let width = pm.width() as f32;
        let height = pm.height() as f32;
        let image = self.image(id, keytao_theme::default_user_theme_path);
        draw_surface(
            pm,
            0.5,
            0.5,
            width - 1.0,
            height - 1.0,
            radius,
            fill,
            border,
            border_width,
            image.map(|image| (image, image_scale)),
            material,
            finish,
        );
    }

    fn image(
        &mut self,
        id: Option<&str>,
        theme_path: impl FnOnce() -> Option<PathBuf>,
    ) -> Option<&Pixmap> {
        let Some(id) = id.filter(|id| keytao_theme::is_theme_background_id(id)) else {
            if !self.id.is_empty() {
                *self = Self::default();
            }
            return None;
        };
        let changed = self.id != id;
        if changed
            || self
                .checked
                .is_none_or(|checked| checked.elapsed() >= Duration::from_secs(2))
        {
            let path = theme_path()?
                .with_file_name("theme-backgrounds")
                .join(format!("{id}.png"));
            let stamp = fs::symlink_metadata(&path)
                .ok()
                .filter(|m| m.is_file())
                .and_then(|m| Some((m.len(), m.modified().ok()?)));
            if changed || stamp != self.stamp {
                self.image = stamp.and_then(|(len, _)| load_png(&path, len));
                self.stamp = stamp;
                self.id = id.to_owned();
            }
            self.checked = Some(Instant::now());
        }
        self.image.as_ref()
    }
}

fn load_png(path: &FilePath, len: u64) -> Option<Pixmap> {
    const MAX_BYTES: u64 = 16 * 1024 * 1024;
    if !(24..=MAX_BYTES).contains(&len) {
        return None;
    }
    let mut bytes = Vec::with_capacity(len as usize);
    fs::File::open(path)
        .ok()?
        .take(MAX_BYTES + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.len() as u64 != len || bytes.get(..16)? != b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR" {
        return None;
    }
    let width = u32::from_be_bytes(bytes[16..20].try_into().ok()?);
    let height = u32::from_be_bytes(bytes[20..24].try_into().ok()?);
    if !(1..=1600).contains(&width) || !(1..=1600).contains(&height) {
        return None;
    }
    Pixmap::decode_png(&bytes).ok()
}

#[allow(clippy::too_many_arguments)]
pub(super) fn draw_rounded_rect(
    pm: &mut Pixmap,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    radius: f32,
    fill: RgbaColor,
    border: RgbaColor,
    border_width: f32,
) {
    let finish = Finish::default();
    draw_finished_rect(pm, x, y, width, height, radius, fill, border, border_width, finish);
}

#[allow(clippy::too_many_arguments)]
pub(super) fn draw_finished_rect(
    pm: &mut Pixmap,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    radius: f32,
    fill: RgbaColor,
    border: RgbaColor,
    border_width: f32,
    finish: Finish,
) {
    draw_surface(
        pm,
        x,
        y,
        width,
        height,
        radius,
        fill,
        border,
        border_width,
        None,
        PanelMaterial::Flat,
        finish,
    );
}

#[allow(clippy::too_many_arguments)]
fn draw_surface(
    pm: &mut Pixmap,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    radius: f32,
    fill: RgbaColor,
    border: RgbaColor,
    border_width: f32,
    image: Option<(&Pixmap, Option<f32>)>,
    material: PanelMaterial,
    finish: Finish,
) {
    let stroke_width = if border_width > 0.0 && border.alpha > 0 {
        border_width
    } else {
        0.0
    };
    let stroke_inset = ((stroke_width - 1.0) * 0.5).max(0.0);
    let path_x = x + stroke_inset;
    let path_y = y + stroke_inset;
    let path_width = (width - stroke_inset * 2.0).max(1.0);
    let path_height = (height - stroke_inset * 2.0).max(1.0);
    let path_radius = (radius - stroke_inset).max(0.0);
    let Some(path) = rounded_rect_path(path_x, path_y, path_width, path_height, path_radius) else {
        return;
    };
    let mut paint = Paint::default();
    paint.anti_alias = true;
    if fill.alpha > 0 {
        if let Some((image, scale)) = image {
            let scale = scale.unwrap_or_else(|| {
                (path_width / image.width() as f32).max(path_height / image.height() as f32)
            });
            let tx = path_x + (path_width - image.width() as f32 * scale) / 2.0;
            let ty = path_y + (path_height - image.height() as f32 * scale) / 2.0;
            paint.shader = Pattern::new(
                image.as_ref(),
                SpreadMode::Pad,
                FilterQuality::Bilinear,
                f32::from(fill.alpha) / 255.0,
                Transform::from_row(scale, 0.0, 0.0, scale, tx, ty),
            );
        } else if let Some(gradient) = finish.shader(path_x, path_y, path_width, path_height) {
            paint.shader = gradient;
        } else {
            paint.set_color(tiny_color(fill));
        }
        pm.fill_path(
            &path,
            &paint,
            FillRule::Winding,
            Transform::identity(),
            None,
        );
        if material != PanelMaterial::Flat {
            let (highlight, end) = match material {
                PanelMaterial::Liquid => (58, 0.36),
                _ => (27, 0.8),
            };
            if let Some(gradient) = LinearGradient::new(
                Point::from_xy(path_x, path_y),
                Point::from_xy(path_x, path_y + path_height),
                vec![
                    GradientStop::new(0.0, Color::from_rgba8(255, 255, 255, highlight)),
                    GradientStop::new(end, Color::TRANSPARENT),
                    GradientStop::new(1.0, Color::TRANSPARENT),
                ],
                SpreadMode::Pad,
                Transform::identity(),
            ) {
                paint.shader = gradient;
                paint.blend_mode = BlendMode::SourceAtop;
                pm.fill_path(&path, &paint, FillRule::Winding, Transform::identity(), None);
                paint.blend_mode = BlendMode::SourceOver;
            }
        }
    }
    if let Some((color, line)) = finish.highlight {
        // It follows the corners and fades out on them, like an inset shadow of one pixel.
        let inset = (stroke_width.max(1.0) + line) * 0.5;
        let (inner, top) = ((path_radius - inset).max(0.0), path_y + inset);
        let width = path_width - inset * 2.0;
        let height = path_height - inset * 2.0;
        if let Some(path) = rounded_rect_path(path_x + inset, top, width, height, inner) {
            let color = tiny_color(color);
            let mut clear = color;
            clear.set_alpha(0.0);
            if let Some(fade) = LinearGradient::new(
                Point::from_xy(0.0, top),
                Point::from_xy(0.0, top + inner.max(line)),
                vec![GradientStop::new(0.0, color), GradientStop::new(1.0, clear)],
                SpreadMode::Pad,
                Transform::identity(),
            ) {
                paint.shader = fade;
                let mut stroke = Stroke::default();
                stroke.width = line;
                pm.stroke_path(&path, &paint, &stroke, Transform::identity(), None);
            }
        }
    }
    if stroke_width > 0.0 {
        paint.set_color(tiny_color(border));
        let mut stroke = Stroke::default();
        stroke.width = stroke_width;
        pm.stroke_path(&path, &paint, &stroke, Transform::identity(), None);
    }
}

/// The shadow around a body of this size and its margin. The body itself stays clear, so the
/// shadow does not tint a translucent panel.
pub(super) fn shadow_backdrop(
    body_width: u32,
    body_height: u32,
    radius: f32,
    shadow: &PanelShadow,
    scale: f32,
) -> Option<(Pixmap, u32)> {
    let inset = (shadow.margin * scale).ceil() as u32;
    let mut result = Pixmap::new(body_width + inset * 2, body_height + inset * 2)?;
    let half_width = body_width as f32 * 0.5;
    let half_height = body_height as f32 * 0.5;
    let radius = radius.min(half_width).min(half_height);
    let inset_f = inset as f32;
    let inner = |start: f32, length: f32| {
        (start + radius).ceil() as usize..(start + length - radius).floor().max(0.0) as usize
    };
    let inner_x = inner(inset_f, body_width as f32);
    let inner_y = inner(inset_f, body_height as f32);
    // (color, offset, standard deviation), the widest first.
    let far = (shadow.color, shadow.offset_y * scale, shadow.blur_radius * scale * 0.5);
    let near = shadow
        .contact
        .map(|layer| (layer.color, layer.offset_y * scale, layer.blur_radius * scale * 0.5));
    let width = result.width() as usize;
    for (index, pixel) in result.data_mut().chunks_exact_mut(4).enumerate() {
        let (px, py) = (index % width, index / width);
        if inner_x.contains(&px) && inner_y.contains(&py) {
            continue;
        }
        let dx = (px as f32 + 0.5 - inset_f - half_width).abs() - half_width + radius;
        let y = py as f32 + 0.5 - inset_f - half_height;
        let distance = |offset: f32| {
            let dy = (y - offset).abs() - half_height + radius;
            dx.max(0.0).hypot(dy.max(0.0)) + dx.max(dy).min(0.0) - radius
        };
        if distance(0.0) <= 0.0 {
            continue;
        }
        let alpha = |(color, offset, sigma): (RgbaColor, f32, f32)| {
            let distance = distance(offset);
            let coverage = if shadow.themed {
                // Half at the edge, like a blurred box.
                1.0 / (1.0 + (1.7 * distance / sigma.max(0.1)).exp())
            } else if distance <= 0.0 {
                1.0
            } else {
                (-0.5 * (distance / sigma).powi(2)).exp()
            };
            color.alpha as f32 * coverage / 255.0
        };
        let below = alpha(far);
        let above = near.map_or(0.0, alpha);
        let near_color = near.map_or(far.0, |near| near.0);
        let mixed = |far: u8, near: u8| {
            (far as f32 * below * (1.0 - above) + near as f32 * above).round() as u8
        };
        pixel.copy_from_slice(&[
            mixed(far.0.red, near_color.red),
            mixed(far.0.green, near_color.green),
            mixed(far.0.blue, near_color.blue),
            mixed(255, 255),
        ]);
    }
    Some((result, inset))
}

fn tiny_color(color: RgbaColor) -> Color {
    Color::from_rgba8(color.red, color.green, color.blue, color.alpha)
}

fn rounded_rect_path(x: f32, y: f32, w: f32, h: f32, r: f32) -> Option<Path> {
    let r = r.min(w * 0.5).min(h * 0.5);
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn aspect_fill_crops_the_center_and_composites_highlight_alpha() {
        let mut source = Pixmap::new(6, 2).unwrap();
        source.fill(Color::from_rgba8(0, 0, 255, 255));
        for y in 0..2 {
            for x in 2..4 {
                source.pixels_mut()[y * 6 + x] =
                    PremultipliedColorU8::from_rgba(255, 0, 0, 255).unwrap();
            }
        }
        let transparent = RgbaColor {
            red: 0,
            green: 0,
            blue: 0,
            alpha: 0,
        };
        let tint = RgbaColor {
            green: 255,
            alpha: 128,
            ..transparent
        };
        let mut panel = Pixmap::new(2, 2).unwrap();
        draw_surface(
            &mut panel,
            0.0,
            0.0,
            2.0,
            2.0,
            0.0,
            tint,
            transparent,
            0.0,
            Some((&source, None)),
            PanelMaterial::Flat,
            Finish::default(),
        );
        let image = panel.pixel(0, 0).unwrap();
        assert_eq!(
            (image.red(), image.green(), image.blue(), image.alpha()),
            (128, 0, 0, 128)
        );
        draw_rounded_rect(&mut panel, 0.0, 0.0, 2.0, 2.0, 0.0, tint, transparent, 0.0);
        let selected = panel.pixel(0, 0).unwrap();
        assert_eq!(
            (
                selected.red(),
                selected.green(),
                selected.blue(),
                selected.alpha()
            ),
            (64, 128, 0, 192)
        );
    }

    #[test]
    fn center_crop_preserves_image_scale_when_the_hint_width_changes() {
        let mut source = Pixmap::new(12, 6).unwrap();
        source.fill(Color::from_rgba8(0, 0, 255, 255));
        for y in 0..6 {
            for x in 5..7 {
                source.pixels_mut()[y * 12 + x] =
                    PremultipliedColorU8::from_rgba(255, 0, 0, 255).unwrap();
            }
        }
        let fill = RgbaColor {
            red: 0,
            green: 0,
            blue: 0,
            alpha: 255,
        };
        for width in [4, 8] {
            let mut hint = Pixmap::new(width, 2).unwrap();
            draw_surface(
                &mut hint, 0.0, 0.0, width as f32, 2.0, 0.0, fill, fill, 0.0,
                Some((&source, Some(1.0))),
                PanelMaterial::Flat,
                Finish::default(),
            );
            let colors: Vec<_> = (0..width).map(|x| hint.pixel(x, 0).unwrap().red()).collect();
            assert_eq!(&colors[width as usize / 2 - 1..width as usize / 2 + 1], &[255, 255]);
            assert_eq!(colors.iter().filter(|byte| **byte != 0).count(), 2);
        }
    }

    #[test]
    fn material_highlight_preserves_opacity_and_stays_inside_the_surface() {
        let fill = RgbaColor { red: 20, green: 40, blue: 60, alpha: 128 };
        let mut panel = Pixmap::new(40, 40).unwrap();
        PanelBackground::default().draw(&mut panel, None, 10.0, fill, fill, 0.0, None, PanelMaterial::Liquid, Finish::default());
        let highlight = panel.pixel(20, 3).unwrap();
        let base = panel.pixel(20, 30).unwrap();
        assert_eq!((highlight.alpha(), base.alpha()), (128, 128));
        assert!(highlight.red() > base.red());
        assert_eq!(panel.pixel(0, 0).unwrap().alpha(), 0);
    }

    #[test]
    fn a_theme_gradient_and_its_top_light_are_drawn_over_the_solid_color() {
        let color = |red, green, blue| RgbaColor { red, green, blue, alpha: 255 };
        let mut theme = ResolvedImeTheme::default();
        let row = |theme: &ResolvedImeTheme, y| {
            let mut panel = Pixmap::new(60, 40).unwrap();
            let fill = color(0, 0, 255);
            let finish = Finish::panel(theme, 1.0);
            PanelBackground::default()
                .draw(&mut panel, None, 6.0, fill, fill, 0.0, None, PanelMaterial::Flat, finish);
            let pixel = panel.pixel(30, y).unwrap();
            (pixel.red(), pixel.green(), pixel.blue())
        };
        assert_eq!(row(&theme, 20), (0, 0, 255));
        theme.panel.background_gradient = vec![color(200, 0, 0), color(0, 200, 0)];
        let (top, bottom) = (row(&theme, 4), row(&theme, 36));
        assert!(top.0 > 160 && top.1 < 40 && bottom.0 < 40 && bottom.1 > 160, "{top:?} {bottom:?}");
        theme.panel.background_gradient_angle = Some(0.0);
        assert!(row(&theme, 4).1 > 160);
        theme.panel.highlight_color = Some(color(255, 255, 255));
        assert!(row(&theme, 1).2 > 200 && row(&theme, 4).2 == 0);
    }

    #[test]
    fn a_shadow_leaves_the_body_clear_and_shows_both_layers() {
        let layer = |alpha, offset_y, blur_radius| keytao_theme::ShadowLayer {
            color: RgbaColor { red: 0, green: 0, blue: 0, alpha },
            offset_y,
            blur_radius,
        };
        let draw = |layers: &[keytao_theme::ShadowLayer]| {
            let shadow = keytao_theme::resolved_panel_shadow(true, layers).unwrap();
            shadow_backdrop(60, 40, 8.0, &shadow, 1.0).unwrap()
        };
        let (shared, inset) = draw(&[]);
        assert_eq!((inset, shared.width(), shared.height()), (24, 108, 88));
        assert_eq!(shared.pixel(54, 44).unwrap().alpha(), 0);
        assert_eq!(shared.pixel(54, 64).unwrap().alpha(), 40);
        let far = layer(100, 12.0, 32.0);
        let (one, inset) = draw(&[far]);
        let (two, _) = draw(&[far, layer(100, 2.0, 6.0)]);
        assert_eq!(inset, 44);
        let below = |pixmap: &Pixmap, y: u32| pixmap.pixel(74, 44 + 40 + y).unwrap().alpha();
        assert!(below(&two, 0) > below(&one, 0) + 20);
        assert_eq!(below(&two, 30), below(&one, 30));
        assert!(below(&one, 43) <= 3);
    }
}
