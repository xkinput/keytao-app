#[path = "../src/outline_font.rs"]
mod outline_font;

use std::sync::Arc;

use outline_font::OutlineFont;

/// Both rasterizers compute exact area coverage; they differ by float rounding only.
const COVERAGE_TOLERANCE: u8 = 1;

// TrueType and CFF faces, because each has its own curve type.
const CJK_FONTS: &[&str] = &[
    r"C:\Windows\Fonts\msyh.ttc",
    r"C:\Windows\Fonts\simsun.ttc",
    "/System/Library/Fonts/Hiragino Sans GB.ttc",
    "/System/Library/Fonts/STHeiti Light.ttc",
    "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
];

#[test]
fn metrics_and_coverage_match_fontdue() {
    // In Arial Unicode, U+0F04 rounds to x < 0 in its top row at 12 and 18 px.
    let chars = "\u{f04}这之支只能服从键道输入法龍鬱贏一口国，。！？「」《》…—、：；\
                 abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\
                 .,:;!?'\"()[]{}<>+-*/=_@#$%&|~^ ①②→←↑↓★☆●○■□△◇√×÷±°℃￥\u{e000}\u{10fffd}";
    let mut checked = 0;
    for path in CJK_FONTS {
        let Ok(data) = std::fs::read(path) else {
            continue;
        };
        let expected = fontdue::Font::from_bytes(&data[..], fontdue::FontSettings::default())
            .expect("fontdue reads the system font");
        let font = OutlineFont::new(Arc::new(data), 0).expect("outline font reads the system font");
        for size in [12.0, 13.5, 16.0, 18.0, 21.0, 24.0, 28.0, 32.0, 36.0, 48.0] {
            assert_eq!(
                font.horizontal_line_metrics(size).new_line_size,
                expected
                    .horizontal_line_metrics(size)
                    .unwrap()
                    .new_line_size,
                "{path} at {size}"
            );
            for ch in chars.chars() {
                assert_eq!(font.has_glyph(ch), expected.has_glyph(ch), "{path} {ch:?}");
                let (metrics, coverage) = font.rasterize(ch, size);
                let (want, want_coverage) = expected.rasterize(ch, size);
                assert_eq!(
                    metrics,
                    outline_font::Metrics {
                        xmin: want.xmin,
                        ymin: want.ymin,
                        width: want.width,
                        height: want.height,
                        advance_width: want.advance_width,
                    },
                    "{path} {ch:?} at {size}"
                );
                assert_eq!(coverage.len(), want_coverage.len());
                let difference = coverage
                    .iter()
                    .zip(&want_coverage)
                    .map(|(a, b)| a.abs_diff(*b))
                    .max()
                    .unwrap_or(0);
                assert!(
                    difference <= COVERAGE_TOLERANCE,
                    "{path} {ch:?} at {size}: coverage differs by {difference}"
                );
            }
        }
        checked += 1;
    }
    // Windows and macOS always ship a listed font; Linux may have none.
    assert!(checked > 0 || cfg!(target_os = "linux"), "no CJK font");
}
