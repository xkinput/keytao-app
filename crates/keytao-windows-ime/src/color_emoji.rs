//! System color emoji segmentation and Direct2D/DirectWrite rasterization.
//!
//! `outline_font` only rasterizes single-channel grayscale bitmaps and does not shape
//! multi-codepoint emoji sequences or OpenType `COLR`/`CPAL` color tables. This
//! module segments emoji clusters (including ZWJ, skin-tone modifiers, flags,
//! keycaps, tags, and VS16) and renders them using Windows' `Segoe UI Emoji`
//! font via a premultiplied WIC bitmap + DirectWrite with
//! `D2D1_DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT`.

use std::{collections::HashMap, sync::Arc};

use tiny_skia::Pixmap;
use windows::{
    core::w,
    Win32::{
        Foundation::RPC_E_CHANGED_MODE,
        Graphics::{
            Direct2D::{
                Common::{
                    D2D1_ALPHA_MODE_PREMULTIPLIED, D2D1_COLOR_F, D2D1_PIXEL_FORMAT, D2D_POINT_2F,
                },
                D2D1CreateFactory, ID2D1Factory, ID2D1RenderTarget, ID2D1SolidColorBrush,
                D2D1_DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT, D2D1_FACTORY_TYPE_SINGLE_THREADED,
                D2D1_FEATURE_LEVEL_DEFAULT, D2D1_RENDER_TARGET_PROPERTIES,
                D2D1_RENDER_TARGET_TYPE_SOFTWARE, D2D1_RENDER_TARGET_USAGE_NONE,
                D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE,
            },
            DirectWrite::{
                DWriteCreateFactory, IDWriteFactory, IDWriteTextFormat, DWRITE_FACTORY_TYPE_SHARED,
                DWRITE_FONT_STRETCH_NORMAL, DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_WEIGHT_NORMAL,
                DWRITE_LINE_METRICS, DWRITE_TEXT_METRICS, DWRITE_WORD_WRAPPING_NO_WRAP,
            },
            Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM,
            Imaging::{
                CLSID_WICImagingFactory, GUID_WICPixelFormat32bppPBGRA, IWICBitmap,
                IWICImagingFactory, WICBitmapCacheOnLoad, WICRect,
            },
        },
        System::Com::{
            CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER,
            COINIT_APARTMENTTHREADED,
        },
    },
};

const MAX_CACHED_FORMATS: usize = 16;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct TextCluster<'a> {
    pub(crate) text: &'a str,
    pub(crate) byte_start: usize,
    pub(crate) byte_end: usize,
    pub(crate) char_start: usize,
    pub(crate) is_emoji: bool,
}

#[derive(Clone)]
pub(crate) struct ColorEmojiGlyph {
    pub(crate) xmin: i32,
    pub(crate) ymin: i32,
    pub(crate) width: usize,
    pub(crate) height: usize,
    pub(crate) advance_width: f32,
    /// Tightly cropped premultiplied RGBA pixels (`width * height * 4` bytes).
    pub(crate) rgba: Arc<[u8]>,
}

pub(crate) fn is_skin_tone_modifier(ch: char) -> bool {
    matches!(ch, '\u{1f3fb}'..='\u{1f3ff}')
}

fn is_regional_indicator(ch: char) -> bool {
    matches!(ch, '\u{1f1e6}'..='\u{1f1ff}')
}

fn is_keycap_base(ch: char) -> bool {
    matches!(ch, '0'..='9' | '#' | '*')
}

fn is_tag_spec_char(ch: char) -> bool {
    matches!(ch, '\u{e0020}'..='\u{e007e}')
}

/// Code points whose default Unicode presentation is `Emoji_Presentation=Yes`.
pub(crate) fn is_default_emoji_presentation(ch: char) -> bool {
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
            | 0x1F300..=0x1F320
            | 0x1F32D..=0x1F335
            | 0x1F337..=0x1F37C
            | 0x1F37E..=0x1F393
            | 0x1F3A0..=0x1F3CA
            | 0x1F3CF..=0x1F3D3
            | 0x1F3E0..=0x1F3F0
            | 0x1F3F4
            | 0x1F3F8..=0x1F3FA
            | 0x1F400..=0x1F43E
            | 0x1F440
            | 0x1F442..=0x1F4FC
            | 0x1F4FF..=0x1F53D
            | 0x1F54B..=0x1F54E
            | 0x1F550..=0x1F567
            | 0x1F57A
            | 0x1F595..=0x1F596
            | 0x1F5A4
            | 0x1F5FB..=0x1F64F
            | 0x1F680..=0x1F6C5
            | 0x1F6CC
            | 0x1F6D0..=0x1F6D2
            | 0x1F6D5..=0x1F6D7
            | 0x1F6DC..=0x1F6DF
            | 0x1F6EB..=0x1F6EC
            | 0x1F6F4..=0x1F6FC
            | 0x1F7E0..=0x1F7EB
            | 0x1F7F0
            | 0x1F90C..=0x1F93A
            | 0x1F93C..=0x1F945
            | 0x1F947..=0x1F9FF
            | 0x1FA70..=0x1FA7C
            | 0x1FA80..=0x1FA89
            | 0x1FA8F..=0x1FAC6
            | 0x1FACE..=0x1FADC
            | 0x1FADF..=0x1FAE9
            | 0x1FAF0..=0x1FAF8
    )
}

pub(crate) fn text_clusters(text: &str) -> TextClusters<'_> {
    TextClusters {
        text,
        chars: text.char_indices().collect(),
        pos: 0,
    }
}

pub(crate) struct TextClusters<'a> {
    text: &'a str,
    chars: Vec<(usize, char)>,
    pos: usize,
}

impl<'a> Iterator for TextClusters<'a> {
    type Item = TextCluster<'a>;

    fn next(&mut self) -> Option<Self::Item> {
        if self.pos >= self.chars.len() {
            return None;
        }
        let start_idx = self.pos;
        let (byte_start, first) = self.chars[start_idx];
        let mut end_idx = start_idx + 1;

        // Regional indicator pair (country/region flag, e.g. 🇨🇳).
        if is_regional_indicator(first)
            && end_idx < self.chars.len()
            && is_regional_indicator(self.chars[end_idx].1)
        {
            end_idx += 1;
            self.pos = end_idx;
            let byte_end = self.byte_end(end_idx);
            return Some(TextCluster {
                text: &self.text[byte_start..byte_end],
                byte_start,
                byte_end,
                char_start: start_idx,
                is_emoji: true,
            });
        }

        // Keycap sequence: [0-9#*] + optional VS16 + U+20E3.
        if is_keycap_base(first) {
            let mut probe = end_idx;
            if probe < self.chars.len() && self.chars[probe].1 == '\u{fe0f}' {
                probe += 1;
            }
            if probe < self.chars.len() && self.chars[probe].1 == '\u{20e3}' {
                end_idx = probe + 1;
                self.pos = end_idx;
                let byte_end = self.byte_end(end_idx);
                return Some(TextCluster {
                    text: &self.text[byte_start..byte_end],
                    byte_start,
                    byte_end,
                    char_start: start_idx,
                    is_emoji: true,
                });
            }
        }

        // Emoji tag sequence (subdivision flags: U+1F3F4 + tags + U+E007F).
        if first == '\u{1f3f4}' && end_idx < self.chars.len() && is_tag_spec_char(self.chars[end_idx].1)
        {
            let mut probe = end_idx;
            while probe < self.chars.len() && is_tag_spec_char(self.chars[probe].1) {
                probe += 1;
            }
            if probe < self.chars.len() && self.chars[probe].1 == '\u{e007f}' {
                end_idx = probe + 1;
                self.pos = end_idx;
                let byte_end = self.byte_end(end_idx);
                return Some(TextCluster {
                    text: &self.text[byte_start..byte_end],
                    byte_start,
                    byte_end,
                    char_start: start_idx,
                    is_emoji: true,
                });
            }
        }

        // Variation selector / skin-tone modifier / ZWJ chain.
        let mut saw_vs15 = false;
        let mut saw_emoji_modifier = false;
        let mut saw_zwj = false;
        loop {
            while end_idx < self.chars.len() {
                match self.chars[end_idx].1 {
                    '\u{fe0f}' => {
                        saw_emoji_modifier = true;
                        saw_vs15 = false;
                        end_idx += 1;
                    }
                    '\u{fe0e}' => {
                        saw_vs15 = true;
                        end_idx += 1;
                    }
                    ch if is_skin_tone_modifier(ch) => {
                        saw_emoji_modifier = true;
                        saw_vs15 = false;
                        end_idx += 1;
                    }
                    _ => break,
                }
            }
            if end_idx + 1 < self.chars.len() && self.chars[end_idx].1 == '\u{200d}' {
                saw_zwj = true;
                saw_vs15 = false;
                end_idx += 2; // consume ZWJ + joined base
            } else {
                break;
            }
        }

        self.pos = end_idx;
        let byte_end = self.byte_end(end_idx);
        let is_emoji = !saw_vs15
            && (saw_zwj || saw_emoji_modifier || is_default_emoji_presentation(first));
        Some(TextCluster {
            text: &self.text[byte_start..byte_end],
            byte_start,
            byte_end,
            char_start: start_idx,
            is_emoji,
        })
    }
}

impl TextClusters<'_> {
    fn byte_end(&self, end_idx: usize) -> usize {
        self.chars
            .get(end_idx)
            .map_or(self.text.len(), |(byte_offset, _)| *byte_offset)
    }
}

/// Software Direct2D + DirectWrite rasterizer for system color emoji.
pub(crate) struct ColorEmojiRasterizer {
    surface: Option<EmojiSurface>,
    d2d_factory: ID2D1Factory,
    dwrite_factory: IDWriteFactory,
    imaging_factory: IWICImagingFactory,
    formats: HashMap<u32, IDWriteTextFormat>,
    _apartment: ComApartment,
}

struct EmojiSurface {
    bitmap: IWICBitmap,
    target: ID2D1RenderTarget,
    brush: ID2D1SolidColorBrush,
    width: i32,
    height: i32,
}

struct ComApartment(bool);

impl Drop for ComApartment {
    fn drop(&mut self) {
        if self.0 {
            unsafe { CoUninitialize() };
        }
    }
}

impl ColorEmojiRasterizer {
    pub(crate) fn new() -> Option<Self> {
        unsafe {
            let initialized = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
            if initialized.is_err() && initialized != RPC_E_CHANGED_MODE {
                return None;
            }
            let apartment = ComApartment(initialized.is_ok());
            let imaging_factory =
                CoCreateInstance(&CLSID_WICImagingFactory, None, CLSCTX_INPROC_SERVER).ok()?;
            let d2d_factory: ID2D1Factory =
                D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, None).ok()?;
            let dwrite_factory: IDWriteFactory =
                DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED).ok()?;
            Some(Self {
                surface: None,
                d2d_factory,
                dwrite_factory,
                imaging_factory,
                formats: HashMap::new(),
                _apartment: apartment,
            })
        }
    }

    fn text_format(&mut self, size: f32) -> Option<IDWriteTextFormat> {
        let key = size.to_bits();
        if let Some(format) = self.formats.get(&key) {
            return Some(format.clone());
        }
        let format = unsafe {
            let format = self
                .dwrite_factory
                .CreateTextFormat(
                    w!("Segoe UI Emoji"),
                    None,
                    DWRITE_FONT_WEIGHT_NORMAL,
                    DWRITE_FONT_STYLE_NORMAL,
                    DWRITE_FONT_STRETCH_NORMAL,
                    size,
                    w!("en-US"),
                )
                .ok()?;
            let _ = format.SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
            format
        };
        if self.formats.len() >= MAX_CACHED_FORMATS {
            self.formats.clear();
        }
        self.formats.insert(key, format.clone());
        Some(format)
    }

    fn surface(&mut self, mut width: i32, mut height: i32) -> Option<&EmojiSurface> {
        if let Some(surface) = &self.surface {
            if surface.width >= width && surface.height >= height {
                return self.surface.as_ref();
            }
            width = width.max(surface.width);
            height = height.max(surface.height);
        }
        let width = width.max(64);
        let height = height.max(64);
        unsafe {
            // A DC render target copies through GDI, which can discard destination alpha.
            let bitmap = self
                .imaging_factory
                .CreateBitmap(
                    width as u32,
                    height as u32,
                    &GUID_WICPixelFormat32bppPBGRA,
                    WICBitmapCacheOnLoad,
                )
                .ok()?;
            let properties = D2D1_RENDER_TARGET_PROPERTIES {
                r#type: D2D1_RENDER_TARGET_TYPE_SOFTWARE,
                pixelFormat: D2D1_PIXEL_FORMAT {
                    format: DXGI_FORMAT_B8G8R8A8_UNORM,
                    alphaMode: D2D1_ALPHA_MODE_PREMULTIPLIED,
                },
                dpiX: 96.0,
                dpiY: 96.0,
                usage: D2D1_RENDER_TARGET_USAGE_NONE,
                minLevel: D2D1_FEATURE_LEVEL_DEFAULT,
            };
            let target = self
                .d2d_factory
                .CreateWicBitmapRenderTarget(&bitmap, &properties)
                .ok()?;
            target.SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
            let brush = target
                .CreateSolidColorBrush(
                    &D2D1_COLOR_F {
                        r: 0.0,
                        g: 0.0,
                        b: 0.0,
                        a: 1.0,
                    },
                    None,
                )
                .ok()?;
            self.surface = Some(EmojiSurface {
                bitmap,
                target,
                brush,
                width,
                height,
            });
        }
        self.surface.as_ref()
    }

    pub(crate) fn rasterize(&mut self, cluster: &str, size: f32) -> Option<ColorEmojiGlyph> {
        let size = size.max(1.0);
        let format = self.text_format(size)?;
        let utf16: Vec<u16> = cluster.encode_utf16().collect();
        if utf16.is_empty() {
            return None;
        }
        unsafe {
            let layout = self
                .dwrite_factory
                .CreateTextLayout(&utf16, &format, size * 4.0, size * 4.0)
                .ok()?;
            let mut metrics = DWRITE_TEXT_METRICS::default();
            layout.GetMetrics(&mut metrics).ok()?;
            let mut line_metrics = [DWRITE_LINE_METRICS::default(); 1];
            let mut line_count = 0u32;
            let baseline = if layout
                .GetLineMetrics(Some(&mut line_metrics), &mut line_count)
                .is_ok()
                && line_count > 0
                && line_metrics[0].baseline > 0.0
            {
                line_metrics[0].baseline
            } else {
                size * 0.85
            };

            let pad = (size * 0.5).ceil().max(8.0) as i32;
            let canvas_w = (metrics.widthIncludingTrailingWhitespace.ceil() as i32 + pad * 2)
                .clamp(16, 1024);
            let canvas_h = (metrics.height.ceil() as i32 + pad * 2).clamp(16, 1024);
            let surface = self.surface(canvas_w, canvas_h)?;
            surface.target.BeginDraw();
            surface.target.Clear(None);
            surface.target.DrawTextLayout(
                D2D_POINT_2F {
                    x: pad as f32,
                    y: pad as f32,
                },
                &layout,
                &surface.brush,
                D2D1_DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT,
            );
            if surface.target.EndDraw(None, None).is_err() {
                self.surface = None;
                return None;
            }

            let stride = canvas_w as usize * 4;
            let mut pixels = vec![0; stride * canvas_h as usize];
            surface
                .bitmap
                .CopyPixels(
                    &WICRect {
                        X: 0,
                        Y: 0,
                        Width: canvas_w,
                        Height: canvas_h,
                    },
                    stride as u32,
                    &mut pixels,
                )
                .ok()?;

            let mut min_x = canvas_w;
            let mut min_y = canvas_h;
            let mut max_x = -1_i32;
            let mut max_y = -1_i32;
            for y in 0..canvas_h {
                let row = &pixels[y as usize * stride..(y as usize + 1) * stride];
                for x in 0..canvas_w {
                    if row[x as usize * 4 + 3] != 0 {
                        min_x = min_x.min(x);
                        min_y = min_y.min(y);
                        max_x = max_x.max(x);
                        max_y = max_y.max(y);
                    }
                }
            }
            if max_x < min_x || max_y < min_y {
                return None;
            }

            let width = (max_x - min_x + 1) as usize;
            let height = (max_y - min_y + 1) as usize;
            let mut rgba = vec![0u8; width * height * 4];
            for y in 0..height {
                let offset = (min_y as usize + y) * stride + min_x as usize * 4;
                let src_row = &pixels[offset..offset + width * 4];
                let dst_row = &mut rgba[y * width * 4..(y + 1) * width * 4];
                for (src, dst) in src_row.chunks_exact(4).zip(dst_row.chunks_exact_mut(4)) {
                    // Direct2D premultiplied BGRA -> tiny-skia premultiplied RGBA.
                    dst[0] = src[2];
                    dst[1] = src[1];
                    dst[2] = src[0];
                    dst[3] = src[3];
                }
            }

            let xmin = min_x - pad;
            let baseline_y = (pad as f32 + baseline).round() as i32;
            let ymin = baseline_y - (max_y + 1);
            let advance_width = metrics
                .widthIncludingTrailingWhitespace
                .max(width as f32 + (size * 0.08).round());
            Some(ColorEmojiGlyph {
                xmin,
                ymin,
                width,
                height,
                advance_width,
                rgba: Arc::from(rgba),
            })
        }
    }
}

/// Composite a premultiplied RGBA color glyph onto a tiny-skia premultiplied RGBA pixmap.
pub(crate) fn composite_premultiplied_rgba(
    pm: &mut Pixmap,
    gx: i32,
    gy: i32,
    width: usize,
    height: usize,
    rgba: &[u8],
    opacity: u8,
) {
    if opacity == 0 || width == 0 || height == 0 {
        return;
    }
    let op = opacity as f32 / 255.0;
    let pm_w = pm.width() as i32;
    let pm_h = pm.height() as i32;
    let dst = pm.data_mut();
    for row in 0..height {
        let py = gy + row as i32;
        if py < 0 || py >= pm_h {
            continue;
        }
        for col in 0..width {
            let px = gx + col as i32;
            if px < 0 || px >= pm_w {
                continue;
            }
            let src_off = (row * width + col) * 4;
            let src_a_raw = rgba[src_off + 3];
            if src_a_raw == 0 {
                continue;
            }
            let sr = rgba[src_off] as f32 * op;
            let sg = rgba[src_off + 1] as f32 * op;
            let sb = rgba[src_off + 2] as f32 * op;
            let sa = src_a_raw as f32 * op;
            let inv_sa = 1.0 - (sa / 255.0);
            let dst_off = (py as usize * pm_w as usize + px as usize) * 4;
            dst[dst_off] = (sr + dst[dst_off] as f32 * inv_sa)
                .round()
                .clamp(0.0, 255.0) as u8;
            dst[dst_off + 1] = (sg + dst[dst_off + 1] as f32 * inv_sa)
                .round()
                .clamp(0.0, 255.0) as u8;
            dst[dst_off + 2] = (sb + dst[dst_off + 2] as f32 * inv_sa)
                .round()
                .clamp(0.0, 255.0) as u8;
            dst[dst_off + 3] = (sa + dst[dst_off + 3] as f32 * inv_sa)
                .round()
                .clamp(0.0, 255.0) as u8;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{composite_premultiplied_rgba, text_clusters, ColorEmojiRasterizer};
    use tiny_skia::{Color, Pixmap};

    #[test]
    fn segments_zwj_skin_tone_flag_keycap_and_presentation_selectors() {
        let clusters: Vec<_> = text_clusters("a😀👍🏽👨‍👩‍👧‍👦🇨🇳1️⃣❤️♥\u{fe0e}中")
            .map(|c| (c.text, c.is_emoji, c.char_start))
            .collect();
        assert_eq!(
            clusters,
            vec![
                ("a", false, 0),
                ("😀", true, 1),
                ("👍🏽", true, 2),
                ("👨‍👩‍👧‍👦", true, 4),
                ("🇨🇳", true, 11),
                ("1️⃣", true, 13),
                ("❤️", true, 16),
                ("♥\u{fe0e}", false, 18),
                ("中", false, 20),
            ]
        );
    }

    #[test]
    fn premultiplied_rgba_compositing_preserves_color_without_darkening_edges() {
        let mut pm = Pixmap::new(2, 1).unwrap();
        pm.fill(Color::from_rgba8(255, 255, 255, 255));
        // Half-alpha red premultiplied (128, 0, 0, 128) + opaque green (0, 255, 0, 255).
        let glyph = [128, 0, 0, 128, 0, 255, 0, 255];
        composite_premultiplied_rgba(&mut pm, 0, 0, 2, 1, &glyph, 255);
        let data = pm.data();
        assert_eq!(&data[0..4], &[255, 127, 127, 255]);
        assert_eq!(&data[4..8], &[0, 255, 0, 255]);
    }

    #[test]
    fn windows_directwrite_renders_color_emoji_clusters() {
        let mut rasterizer =
            ColorEmojiRasterizer::new().expect("Direct2D/DirectWrite emoji rasterizer");
        for emoji in ["😀", "🚫", "👨‍👩‍👧‍👦", "1️⃣", "🐔", "🐓"] {
            let glyph = rasterizer
                .rasterize(emoji, 24.0)
                .unwrap_or_else(|| panic!("failed to rasterize color emoji {emoji}"));
            assert!(glyph.width > 0 && glyph.height > 0);
            assert!(glyph.advance_width > 0.0);
            assert!(
                glyph
                    .rgba
                    .chunks_exact(4)
                    .any(|px| px[3] > 0 && (px[0] != px[1] || px[1] != px[2])),
                "expected color pixels for {emoji}"
            );
        }
        // Windows Segoe UI Emoji intentionally omits country flag glyphs and falls back to monochrome regional indicators.
        let flag = rasterizer
            .rasterize("🇨🇳", 24.0)
            .expect("failed to rasterize regional indicator cluster");
        assert!(flag.width > 0 && flag.height > 0);
        assert!(flag.advance_width > 0.0);
    }
}
