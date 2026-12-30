#[allow(dead_code)]
#[path = "../src/outline_font.rs"]
mod outline_font;
#[allow(dead_code)]
#[path = "../src/voice_bar_paint.rs"]
mod voice_bar_paint;

use std::{
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use keytao_theme::{
    resolve_theme_from_paths_with_system_scheme,
    theme_store::apply_theme,
    voice_bar::{VoiceBarButtonAction, VoiceBarPhase},
    EffectiveColorScheme, FontWeight, ResolvedImeTheme, RgbaColor,
};
use outline_font::OutlineFont;
use tiny_skia::{Color, Pixmap, PixmapPaint, Transform};
use voice_bar_paint::{render_voice_bar, RenderedVoiceBar, VoiceBarBackground, VoiceTextPainter};

const SYSTEM_FONTS: &[&str] = &[
    r"C:\Windows\Fonts\msyh.ttc",
    r"C:\Windows\Fonts\simsun.ttc",
    "/System/Library/Fonts/PingFang.ttc",
    "/System/Library/Fonts/Hiragino Sans GB.ttc",
    "/System/Library/Fonts/STHeiti Light.ttc",
    "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
];

struct TestFontPainter {
    font: OutlineFont,
}

impl TestFontPainter {
    fn load() -> Option<Self> {
        for path in SYSTEM_FONTS {
            if let Ok(data) = std::fs::read(path) {
                if let Some(font) = OutlineFont::new(Arc::new(data), 0) {
                    if font.has_glyph('中') {
                        return Some(Self { font });
                    }
                }
            }
        }
        None
    }
}

fn lerp_u8(dst: u8, src: u8, a: f32) -> u8 {
    (dst as f32 * (1.0 - a) + src as f32 * a).round() as u8
}

impl VoiceTextPainter for TestFontPainter {
    fn text_width(&self, text: &str, size: f32, _weight: FontWeight) -> f32 {
        text.chars()
            .map(|ch| {
                if self.font.has_glyph(ch) {
                    self.font.rasterize(ch, size).0.advance_width
                } else {
                    size * 0.6
                }
            })
            .sum()
    }

    fn text_bounds(&self, text: &str, size: f32, _weight: FontWeight) -> (f32, f32, f32, f32) {
        let mut advance = 0.0_f32;
        let mut left = 0.0_f32;
        let mut right = 0.0_f32;
        let mut bottom = f32::INFINITY;
        let mut top = f32::NEG_INFINITY;
        for ch in text.chars() {
            if self.font.has_glyph(ch) {
                let (m, _) = self.font.rasterize(ch, size);
                if m.width > 0 && m.height > 0 {
                    left = left.min(advance + m.xmin as f32);
                    right = right.max(advance + m.xmin as f32 + m.width as f32);
                    bottom = bottom.min(m.ymin as f32);
                    top = top.max(m.ymin as f32 + m.height as f32);
                }
                advance += m.advance_width;
            } else {
                advance += size * 0.6;
            }
        }
        if !bottom.is_finite() {
            bottom = 0.0;
            top = size;
        }
        (left, bottom, right.max(advance), top)
    }

    fn draw_text(
        &self,
        pm: &mut Pixmap,
        text: &str,
        mut x: f32,
        baseline: f32,
        color_bgra: [u8; 4],
        size: f32,
        _weight: FontWeight,
    ) {
        for ch in text.chars() {
            if !self.font.has_glyph(ch) {
                x += size * 0.6;
                continue;
            }
            let (metrics, bitmap) = self.font.rasterize(ch, size);
            let gx = (x + metrics.xmin as f32) as i32;
            let gy = (baseline - metrics.height as f32 - metrics.ymin as f32) as i32;
            let w = pm.width() as i32;
            let h = pm.height() as i32;
            for row in 0..metrics.height {
                for col in 0..metrics.width {
                    let alpha = bitmap[row * metrics.width + col];
                    if alpha == 0 {
                        continue;
                    }
                    let px = gx + col as i32;
                    let py = gy + row as i32;
                    if px < 0 || py < 0 || px >= w || py >= h {
                        continue;
                    }
                    let a = alpha as f32 / 255.0 * color_bgra[3] as f32 / 255.0;
                    let off = (py as usize * w as usize + px as usize) * 4;
                    let d = pm.data_mut();
                    d[off] = lerp_u8(d[off], color_bgra[2], a);
                    d[off + 1] = lerp_u8(d[off + 1], color_bgra[1], a);
                    d[off + 2] = lerp_u8(d[off + 2], color_bgra[0], a);
                    d[off + 3] = (255.0 * a + d[off + 3] as f32 * (1.0 - a)).round() as u8;
                }
            }
            x += metrics.advance_width;
        }
    }
}

fn resolve_preset(theme_id: &str, scheme: EffectiveColorScheme) -> ResolvedImeTheme {
    let dir = std::env::temp_dir().join(format!(
        "keytao-win-voice-theme-{}-{}",
        std::process::id(),
        theme_id.replace('.', "-")
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let theme_file = dir.join("theme.yaml");
    apply_theme(&theme_file, theme_id).unwrap();
    let resolved = resolve_theme_from_paths_with_system_scheme(None, Some(&theme_file), scheme);
    let _ = std::fs::remove_dir_all(&dir);
    resolved
}

fn create_test_background_png(dir: &Path, id: &str, dark: bool) {
    let bg_dir = dir.join("theme-backgrounds");
    std::fs::create_dir_all(&bg_dir).unwrap();
    let w = 480u32;
    let h = 120u32;
    let mut pm = Pixmap::new(w, h).unwrap();
    let data = pm.data_mut();
    for y in 0..h {
        let ty = y as f32 / h as f32;
        for x in 0..w {
            let tx = x as f32 / w as f32;
            let wave = ((tx * 6.0 + ty * 2.5).sin() * 0.5 + 0.5) * 18.0;
            let (r, g, b) = if dark {
                (
                    (28.0 + tx * 24.0 + wave) as u8,
                    (36.0 + ty * 30.0 + wave * 0.7) as u8,
                    (58.0 + (1.0 - tx) * 32.0 + wave) as u8,
                )
            } else {
                (
                    (218.0 + tx * 26.0 - wave * 0.5) as u8,
                    (230.0 + ty * 18.0 - wave * 0.3) as u8,
                    (248.0 - tx * 14.0) as u8,
                )
            };
            let off = (y as usize * w as usize + x as usize) * 4;
            data[off] = r;
            data[off + 1] = g;
            data[off + 2] = b;
            data[off + 3] = 255;
        }
    }
    pm.save_png(bg_dir.join(format!("{id}.png"))).unwrap();
}

fn bgra_to_rgba_pixmap(rendered: &RenderedVoiceBar) -> Pixmap {
    let mut rgba = rendered.pixels_bgra.clone();
    for px in rgba.as_chunks_mut::<4>().0 {
        px.swap(0, 2);
    }
    Pixmap::from_vec(
        rgba,
        tiny_skia::IntSize::from_wh(rendered.width, rendered.height).unwrap(),
    )
    .unwrap()
}

fn fill_rect(pm: &mut Pixmap, x: u32, y: u32, w: u32, h: u32, color: [u8; 4]) {
    let pw = pm.width() as usize;
    let ph = pm.height() as usize;
    let data = pm.data_mut();
    let x1 = (x + w).min(pw as u32) as usize;
    let y1 = (y + h).min(ph as u32) as usize;
    for py in (y as usize)..y1 {
        let row = py * pw * 4;
        for px in (x as usize)..x1 {
            let off = row + px * 4;
            data[off..off + 4].copy_from_slice(&color);
        }
    }
}

#[test]
fn windows_voice_bar_renders_all_states_and_optional_contact_sheet() {
    let Some(painter) = TestFontPainter::load() else {
        eprintln!("skipping voice_bar_pictures: no CJK system font available");
        return;
    };

    let tmp_bg_dir = std::env::temp_dir().join(format!(
        "keytao-win-voice-bg-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&tmp_bg_dir);
    std::fs::create_dir_all(&tmp_bg_dir).unwrap();
    let fake_theme_yaml = tmp_bg_dir.join("theme.yaml");
    std::fs::write(&fake_theme_yaml, "").unwrap();
    let light_bg_id = format!("custom-{}", "a".repeat(64));
    let dark_bg_id = format!("custom-{}", "b".repeat(64));
    create_test_background_png(&tmp_bg_dir, &light_bg_id, false);
    create_test_background_png(&tmp_bg_dir, &dark_bg_id, true);
    let prev_theme_env = std::env::var_os("KEYTAO_IME_THEME_PATH");
    std::env::set_var("KEYTAO_IME_THEME_PATH", &fake_theme_yaml);

    let states: &[(&str, VoiceBarPhase, &str, f32, Duration)] = &[
        (
            "starting",
            VoiceBarPhase::Converting,
            "",
            0.0,
            Duration::from_millis(240),
        ),
        (
            "listening-empty",
            VoiceBarPhase::Listening,
            "",
            0.65,
            Duration::from_millis(240),
        ),
        (
            "listening-short",
            VoiceBarPhase::Listening,
            "我这边大概七点",
            0.72,
            Duration::from_millis(320),
        ),
        (
            "listening-long",
            VoiceBarPhase::Listening,
            "对了，明天的会改到下午三点，地点不变，资料我晚上发到群里。",
            0.80,
            Duration::from_millis(410),
        ),
        (
            "converting",
            VoiceBarPhase::Converting,
            "我这边大概七点到",
            0.0,
            Duration::from_millis(180),
        ),
        (
            "no-permission",
            VoiceBarPhase::NoPermission,
            "",
            0.0,
            Duration::ZERO,
        ),
        ("no-model", VoiceBarPhase::NoModel, "", 0.0, Duration::ZERO),
        (
            "no-microphone",
            VoiceBarPhase::NoMicrophone,
            "",
            0.0,
            Duration::ZERO,
        ),
        ("failed", VoiceBarPhase::Failed, "", 0.0, Duration::ZERO),
        (
            "start-failed",
            VoiceBarPhase::StartFailed,
            "",
            0.0,
            Duration::ZERO,
        ),
    ];

    let build_themes = |scheme: EffectiveColorScheme| -> Vec<(&'static str, ResolvedImeTheme)> {
        let win_default = resolve_preset("keytao.windows", scheme);

        let mut picture = win_default.clone();
        picture.panel.background_image = Some(if scheme == EffectiveColorScheme::Dark {
            dark_bg_id.clone()
        } else {
            light_bg_id.clone()
        });
        picture.panel.background.alpha = 230;
        picture.panel.corner_radius = 12.0;

        let mut big_corners = resolve_preset("keytao.peach", scheme);
        big_corners.panel.corner_radius = 28.0; // capped at height/2 = 19.0
        big_corners.ui.accent_color = Some(if scheme == EffectiveColorScheme::Dark {
            RgbaColor {
                red: 112,
                green: 214,
                blue: 184,
                alpha: 255,
            }
        } else {
            RgbaColor {
                red: 28,
                green: 132,
                blue: 108,
                alpha: 255,
            }
        });

        vec![
            ("win-default", win_default),
            ("picture-bg", picture),
            ("big-corners", big_corners),
        ]
    };

    let scale = 2.0_f32;
    let light_themes = build_themes(EffectiveColorScheme::Light);
    let dark_themes = build_themes(EffectiveColorScheme::Dark);

    let out_dir = std::env::var_os("KEYTAO_VOICE_SHOTS")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from);
    if let Some(dir) = &out_dir {
        std::fs::create_dir_all(dir).unwrap();
    }

    let mut bg = VoiceBarBackground::default();
    let mut rows: Vec<(bool, Pixmap, Option<Pixmap>)> = Vec::new();

    for ((theme_name, light_theme), (_, dark_theme)) in light_themes.iter().zip(dark_themes.iter())
    {
        for &(state_name, phase, text, level, time) in states {
            let light = render_voice_bar(
                &painter,
                &mut bg,
                light_theme,
                scale,
                phase,
                text,
                level,
                time,
                false,
            )
            .expect("light render");
            let dark = render_voice_bar(
                &painter,
                &mut bg,
                dark_theme,
                scale,
                phase,
                text,
                level,
                time,
                false,
            )
            .expect("dark render");

            for (scheme_name, rendered) in [("light", &light), ("dark", &dark)] {
                assert_eq!(rendered.body_height, 76, "{theme_name}/{state_name}/{scheme_name}");
                assert!(
                    rendered.body_width <= 840,
                    "{theme_name}/{state_name}/{scheme_name} width {}",
                    rendered.body_width
                );
                match phase {
                    VoiceBarPhase::NoPermission => {
                        assert_eq!(
                            rendered.button_hit.map(|(_, a)| a),
                            Some(VoiceBarButtonAction::OpenMicrophoneSettings)
                        );
                    }
                    VoiceBarPhase::NoModel => {
                        assert_eq!(
                            rendered.button_hit.map(|(_, a)| a),
                            Some(VoiceBarButtonAction::OpenModelDownload)
                        );
                    }
                    _ => assert!(rendered.button_hit.is_none()),
                }
            }

            let light_pm = bgra_to_rgba_pixmap(&light);
            let dark_pm = bgra_to_rgba_pixmap(&dark);

            if *theme_name == "picture-bg" && state_name == "failed" {
                let mut solid_theme = light_theme.clone();
                solid_theme.panel.background_image = None;
                let solid = render_voice_bar(
                    &painter,
                    &mut bg,
                    &solid_theme,
                    scale,
                    phase,
                    text,
                    level,
                    time,
                    false,
                )
                .expect("solid comparison render");
                assert_ne!(
                    light.pixels_bgra, solid.pixels_bgra,
                    "picture-bg theme must actually composite its background image"
                );
            }

            if let Some(dir) = &out_dir {
                light_pm
                    .save_png(dir.join(format!("{theme_name}-{state_name}-light-2x.png")))
                    .unwrap();
                dark_pm
                    .save_png(dir.join(format!("{theme_name}-{state_name}-dark-2x.png")))
                    .unwrap();
            }

            if light_pm.width() > 740 || dark_pm.width() > 740 {
                rows.push((false, light_pm, None));
                rows.push((true, dark_pm, None));
            } else {
                rows.push((false, light_pm, Some(dark_pm)));
            }
        }
    }

    if let Some(dir) = &out_dir {
        let sheet_w = 1560u32;
        let pad = 20u32;
        let row_gap = 12u32;
        let total_h: u32 = pad * 2
            + rows
                .iter()
                .map(|(_, a, b)| a.height().max(b.as_ref().map_or(0, Pixmap::height)) + row_gap)
                .sum::<u32>();
        let mut sheet = Pixmap::new(sheet_w, total_h).unwrap();
        sheet.fill(Color::from_rgba8(233, 237, 246, 255));
        let half = sheet_w / 2;
        let light_bg = [233, 237, 246, 255];
        let dark_bg = [22, 24, 31, 255];
        let mut y = pad;
        for (single_is_dark, first, second) in &rows {
            let row_h = first
                .height()
                .max(second.as_ref().map_or(0, Pixmap::height));
            if let Some(dark_pm) = second {
                fill_rect(&mut sheet, 0, y, half, row_h + row_gap, light_bg);
                fill_rect(&mut sheet, half, y, sheet_w - half, row_h + row_gap, dark_bg);
                let lx = ((half - first.width()) / 2) as i32;
                let rx = (half + (sheet_w - half - dark_pm.width()) / 2) as i32;
                sheet.draw_pixmap(
                    lx,
                    y as i32,
                    first.as_ref(),
                    &PixmapPaint::default(),
                    Transform::identity(),
                    None,
                );
                sheet.draw_pixmap(
                    rx,
                    y as i32,
                    dark_pm.as_ref(),
                    &PixmapPaint::default(),
                    Transform::identity(),
                    None,
                );
            } else {
                let bg_color = if *single_is_dark { dark_bg } else { light_bg };
                fill_rect(&mut sheet, 0, y, sheet_w, row_h + row_gap, bg_color);
                let cx = ((sheet_w - first.width()) / 2) as i32;
                sheet.draw_pixmap(
                    cx,
                    y as i32,
                    first.as_ref(),
                    &PixmapPaint::default(),
                    Transform::identity(),
                    None,
                );
            }
            y += row_h + row_gap;
        }
        assert!(sheet.width() <= 1600);
        sheet.save_png(dir.join("contact-sheet.png")).unwrap();
    }

    match prev_theme_env {
        Some(v) => std::env::set_var("KEYTAO_IME_THEME_PATH", v),
        None => std::env::remove_var("KEYTAO_IME_THEME_PATH"),
    }
    let _ = std::fs::remove_dir_all(&tmp_bg_dir);
}
