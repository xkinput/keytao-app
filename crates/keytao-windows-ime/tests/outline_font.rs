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

fn sfnt_checksum(data: &[u8]) -> u32 {
    data.chunks(4).fold(0u32, |sum, chunk| {
        let mut word = [0u8; 4];
        word[..chunk.len()].copy_from_slice(chunk);
        sum.wrapping_add(u32::from_be_bytes(word))
    })
}

fn build_test_ttf_tables(advance: u16, x_min: i16, x_max: i16) -> Vec<([u8; 4], Vec<u8>)> {
    let chars: &[u16] = &[0x0031, 0x0041, 0x0054, 0x0061, 0x0062];
    let seg_count = (chars.len() + 1) as u16;
    let seg_count_x2 = seg_count * 2;
    let entry_selector = (seg_count as u32).ilog2() as u16;
    let search_range = 2 * (1u16 << entry_selector);
    let range_shift = seg_count_x2 - search_range;
    let sub_len = 16 + seg_count_x2 * 4;

    let mut cmap = Vec::new();
    cmap.extend_from_slice(&0u16.to_be_bytes());
    cmap.extend_from_slice(&1u16.to_be_bytes());
    cmap.extend_from_slice(&3u16.to_be_bytes());
    cmap.extend_from_slice(&1u16.to_be_bytes());
    cmap.extend_from_slice(&12u32.to_be_bytes());
    cmap.extend_from_slice(&4u16.to_be_bytes());
    cmap.extend_from_slice(&sub_len.to_be_bytes());
    cmap.extend_from_slice(&0u16.to_be_bytes());
    cmap.extend_from_slice(&seg_count_x2.to_be_bytes());
    cmap.extend_from_slice(&search_range.to_be_bytes());
    cmap.extend_from_slice(&entry_selector.to_be_bytes());
    cmap.extend_from_slice(&range_shift.to_be_bytes());
    for &code in chars {
        cmap.extend_from_slice(&code.to_be_bytes());
    }
    cmap.extend_from_slice(&0xFFFFu16.to_be_bytes());
    cmap.extend_from_slice(&0u16.to_be_bytes());
    for &code in chars {
        cmap.extend_from_slice(&code.to_be_bytes());
    }
    cmap.extend_from_slice(&0xFFFFu16.to_be_bytes());
    for &code in chars {
        let delta = 1i16.wrapping_sub(code as i16);
        cmap.extend_from_slice(&delta.to_be_bytes());
    }
    cmap.extend_from_slice(&1i16.to_be_bytes());
    for _ in 0..seg_count {
        cmap.extend_from_slice(&0u16.to_be_bytes());
    }

    let mut glyf = Vec::new();
    glyf.extend_from_slice(&1i16.to_be_bytes());
    glyf.extend_from_slice(&x_min.to_be_bytes());
    glyf.extend_from_slice(&0i16.to_be_bytes());
    glyf.extend_from_slice(&x_max.to_be_bytes());
    glyf.extend_from_slice(&700i16.to_be_bytes());
    glyf.extend_from_slice(&3u16.to_be_bytes());
    glyf.extend_from_slice(&0u16.to_be_bytes());
    glyf.extend_from_slice(&[0x01, 0x01, 0x01, 0x01]);
    glyf.extend_from_slice(&x_min.to_be_bytes());
    glyf.extend_from_slice(&0i16.to_be_bytes());
    glyf.extend_from_slice(&(x_max - x_min).to_be_bytes());
    glyf.extend_from_slice(&0i16.to_be_bytes());
    glyf.extend_from_slice(&0i16.to_be_bytes());
    glyf.extend_from_slice(&700i16.to_be_bytes());
    glyf.extend_from_slice(&0i16.to_be_bytes());
    glyf.extend_from_slice(&(-700i16).to_be_bytes());
    while glyf.len() % 4 != 0 {
        glyf.push(0);
    }

    let mut loca = Vec::new();
    loca.extend_from_slice(&0u16.to_be_bytes());
    loca.extend_from_slice(&0u16.to_be_bytes());
    loca.extend_from_slice(&((glyf.len() / 2) as u16).to_be_bytes());

    let mut head = vec![0u8; 54];
    head[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
    head[12..16].copy_from_slice(&0x5F0F_3CF5u32.to_be_bytes());
    head[16..18].copy_from_slice(&0x000Bu16.to_be_bytes());
    head[18..20].copy_from_slice(&1000u16.to_be_bytes());
    head[36..38].copy_from_slice(&x_min.to_be_bytes());
    head[40..42].copy_from_slice(&x_max.to_be_bytes());
    head[42..44].copy_from_slice(&700i16.to_be_bytes());
    head[46..48].copy_from_slice(&8u16.to_be_bytes());
    head[48..50].copy_from_slice(&2i16.to_be_bytes());

    let mut hhea = vec![0u8; 36];
    hhea[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
    hhea[4..6].copy_from_slice(&800i16.to_be_bytes());
    hhea[6..8].copy_from_slice(&(-200i16).to_be_bytes());
    hhea[10..12].copy_from_slice(&advance.max(500).to_be_bytes());
    hhea[34..36].copy_from_slice(&2u16.to_be_bytes());

    let mut hmtx = Vec::new();
    hmtx.extend_from_slice(&500u16.to_be_bytes());
    hmtx.extend_from_slice(&0i16.to_be_bytes());
    hmtx.extend_from_slice(&advance.to_be_bytes());
    hmtx.extend_from_slice(&x_min.to_be_bytes());

    let mut maxp = vec![0u8; 32];
    maxp[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
    maxp[4..6].copy_from_slice(&2u16.to_be_bytes());
    maxp[6..8].copy_from_slice(&4u16.to_be_bytes());
    maxp[8..10].copy_from_slice(&1u16.to_be_bytes());

    let mut tables = vec![
        (*b"cmap", cmap),
        (*b"glyf", glyf),
        (*b"head", head),
        (*b"hhea", hhea),
        (*b"hmtx", hmtx),
        (*b"loca", loca),
        (*b"maxp", maxp),
    ];
    tables.sort_by_key(|(tag, _)| *tag);
    tables
}

fn write_sfnt_dir(out: &mut Vec<u8>, tables: &[([u8; 4], Vec<u8>)], offsets: &[u32]) {
    let num_tables = tables.len() as u16;
    let entry_selector = (num_tables as u32).ilog2() as u16;
    let search_range = 16 * (1u16 << entry_selector);
    let range_shift = num_tables * 16 - search_range;
    out.extend_from_slice(&0x0001_0000u32.to_be_bytes());
    out.extend_from_slice(&num_tables.to_be_bytes());
    out.extend_from_slice(&search_range.to_be_bytes());
    out.extend_from_slice(&entry_selector.to_be_bytes());
    out.extend_from_slice(&range_shift.to_be_bytes());
    for ((tag, data), &offset) in tables.iter().zip(offsets) {
        out.extend_from_slice(tag);
        out.extend_from_slice(&sfnt_checksum(data).to_be_bytes());
        out.extend_from_slice(&offset.to_be_bytes());
        out.extend_from_slice(&(data.len() as u32).to_be_bytes());
    }
}

fn build_test_ttc(faces: &[(u16, i16, i16)]) -> Vec<u8> {
    let table_sets: Vec<_> = faces
        .iter()
        .map(|&(adv, x0, x1)| build_test_ttf_tables(adv, x0, x1))
        .collect();
    let header_len = 12 + table_sets.len() * 4;
    let mut dir_offsets = Vec::with_capacity(table_sets.len());
    let mut cursor = header_len as u32;
    for tables in &table_sets {
        dir_offsets.push(cursor);
        cursor += (12 + tables.len() * 16) as u32;
    }
    let mut all_offsets = Vec::with_capacity(table_sets.len());
    for tables in &table_sets {
        let mut offsets = Vec::with_capacity(tables.len());
        for (_, data) in tables {
            offsets.push(cursor);
            cursor += ((data.len() + 3) & !3) as u32;
        }
        all_offsets.push(offsets);
    }
    let mut out = Vec::with_capacity(cursor as usize);
    out.extend_from_slice(b"ttcf");
    out.extend_from_slice(&1u16.to_be_bytes());
    out.extend_from_slice(&0u16.to_be_bytes());
    out.extend_from_slice(&(table_sets.len() as u32).to_be_bytes());
    for &dir_offset in &dir_offsets {
        out.extend_from_slice(&dir_offset.to_be_bytes());
    }
    for (tables, offsets) in table_sets.iter().zip(&all_offsets) {
        write_sfnt_dir(&mut out, tables, offsets);
    }
    for tables in &table_sets {
        for (_, data) in tables {
            out.extend_from_slice(data);
            while out.len() % 4 != 0 {
                out.push(0);
            }
        }
    }
    out
}

#[test]
fn minimal_ttc_faces_rasterize_distinct_glyphs_and_reject_corrupt_data() {
    let ttc_bytes = build_test_ttc(&[(360, 40, 220), (920, 20, 880)]);
    let ttc: outline_font::FontData = Arc::new(ttc_bytes.clone());
    let face0 = OutlineFont::new(Arc::clone(&ttc), 0).expect("parse face 0");
    let face1 = OutlineFont::new(Arc::clone(&ttc), 1).expect("parse face 1");
    assert!(OutlineFont::new(Arc::clone(&ttc), 2).is_none());

    assert!(face0.has_glyph('A'));
    assert!(face0.has_glyph('1'));
    assert!(!face0.has_glyph('中'));
    let (m0, b0) = face0.rasterize('A', 24.0);
    let (m1, b1) = face1.rasterize('A', 24.0);
    assert!(m0.width > 0 && m0.height > 0 && b0.iter().any(|&a| a > 0));
    assert!(m1.width > m0.width && m1.advance_width > m0.advance_width);
    assert!(b1.iter().any(|&a| a > 0));

    assert!(OutlineFont::new(Arc::new(Vec::<u8>::new()), 0).is_none());
    assert!(OutlineFont::new(Arc::new(b"not a font".to_vec()), 0).is_none());
    assert!(OutlineFont::new(Arc::new(ttc_bytes[..64].to_vec()), 0).is_none());
}

fn build_ttf_from_glyphs(
    units_per_em: u16,
    glyph_records: &[Vec<u8>],
    advances: &[u16],
    mappings: &[(u16, u16)],
) -> Vec<u8> {
    let num_glyphs = glyph_records.len() as u16;
    assert_eq!(glyph_records.len(), advances.len());

    // Build cmap format 4 with one single-codepoint segment per mapping (sorted).
    let mut sorted = mappings.to_vec();
    sorted.sort_by_key(|(code, _)| *code);
    let seg_count = (sorted.len() + 1) as u16;
    let seg_count_x2 = seg_count * 2;
    let entry_selector = (seg_count as u32).ilog2() as u16;
    let search_range = 2 * (1u16 << entry_selector);
    let range_shift = seg_count_x2 - search_range;
    let sub_len = 16 + seg_count_x2 * 4;

    let mut cmap = Vec::new();
    cmap.extend_from_slice(&0u16.to_be_bytes());
    cmap.extend_from_slice(&1u16.to_be_bytes());
    cmap.extend_from_slice(&3u16.to_be_bytes());
    cmap.extend_from_slice(&1u16.to_be_bytes());
    cmap.extend_from_slice(&12u32.to_be_bytes());
    cmap.extend_from_slice(&4u16.to_be_bytes());
    cmap.extend_from_slice(&sub_len.to_be_bytes());
    cmap.extend_from_slice(&0u16.to_be_bytes());
    cmap.extend_from_slice(&seg_count_x2.to_be_bytes());
    cmap.extend_from_slice(&search_range.to_be_bytes());
    cmap.extend_from_slice(&entry_selector.to_be_bytes());
    cmap.extend_from_slice(&range_shift.to_be_bytes());
    for &(code, _) in &sorted {
        cmap.extend_from_slice(&code.to_be_bytes());
    }
    cmap.extend_from_slice(&0xFFFFu16.to_be_bytes());
    cmap.extend_from_slice(&0u16.to_be_bytes());
    for &(code, _) in &sorted {
        cmap.extend_from_slice(&code.to_be_bytes());
    }
    cmap.extend_from_slice(&0xFFFFu16.to_be_bytes());
    for &(code, gid) in &sorted {
        let delta = (gid as i16).wrapping_sub(code as i16);
        cmap.extend_from_slice(&delta.to_be_bytes());
    }
    cmap.extend_from_slice(&1i16.to_be_bytes());
    for _ in 0..seg_count {
        cmap.extend_from_slice(&0u16.to_be_bytes());
    }

    // Build glyf and long loca (format 1) so arbitrarily large glyphs fit cleanly.
    let mut glyf = Vec::new();
    let mut loca = Vec::with_capacity((glyph_records.len() + 1) * 4);
    for glyph in glyph_records {
        loca.extend_from_slice(&(glyf.len() as u32).to_be_bytes());
        glyf.extend_from_slice(glyph);
        while glyf.len() % 4 != 0 {
            glyf.push(0);
        }
    }
    loca.extend_from_slice(&(glyf.len() as u32).to_be_bytes());

    let mut head = vec![0u8; 54];
    head[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
    head[12..16].copy_from_slice(&0x5F0F_3CF5u32.to_be_bytes());
    head[16..18].copy_from_slice(&0x000Bu16.to_be_bytes());
    head[18..20].copy_from_slice(&units_per_em.to_be_bytes());
    head[40..42].copy_from_slice(&700i16.to_be_bytes());
    head[42..44].copy_from_slice(&700i16.to_be_bytes());
    head[46..48].copy_from_slice(&8u16.to_be_bytes());
    head[48..50].copy_from_slice(&2i16.to_be_bytes());
    head[50..52].copy_from_slice(&1i16.to_be_bytes()); // long loca

    let max_adv = advances.iter().copied().max().unwrap_or(500);
    let mut hhea = vec![0u8; 36];
    hhea[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
    hhea[4..6].copy_from_slice(&(units_per_em as i16).to_be_bytes());
    hhea[6..8].copy_from_slice(&(-((units_per_em / 5) as i16)).to_be_bytes());
    hhea[10..12].copy_from_slice(&max_adv.to_be_bytes());
    hhea[34..36].copy_from_slice(&num_glyphs.to_be_bytes());

    let mut hmtx = Vec::with_capacity(advances.len() * 4);
    for &adv in advances {
        hmtx.extend_from_slice(&adv.to_be_bytes());
        hmtx.extend_from_slice(&0i16.to_be_bytes());
    }

    let mut maxp = vec![0u8; 32];
    maxp[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
    maxp[4..6].copy_from_slice(&num_glyphs.to_be_bytes());
    maxp[6..8].copy_from_slice(&2048u16.to_be_bytes());
    maxp[8..10].copy_from_slice(&4u16.to_be_bytes());

    let mut tables = vec![
        (*b"cmap", cmap),
        (*b"glyf", glyf),
        (*b"head", head),
        (*b"hhea", hhea),
        (*b"hmtx", hmtx),
        (*b"loca", loca),
        (*b"maxp", maxp),
    ];
    tables.sort_by_key(|(tag, _)| *tag);
    let mut offset = (12 + tables.len() * 16) as u32;
    let mut offsets = Vec::with_capacity(tables.len());
    for (_, data) in &tables {
        offsets.push(offset);
        offset += ((data.len() + 3) & !3) as u32;
    }
    let mut out = Vec::with_capacity(offset as usize);
    write_sfnt_dir(&mut out, &tables, &offsets);
    for (_, data) in &tables {
        out.extend_from_slice(data);
        while out.len() % 4 != 0 {
            out.push(0);
        }
    }
    out
}

fn simple_triangle_glyph(x_max: i16, y_max: i16) -> Vec<u8> {
    let mut g = Vec::new();
    g.extend_from_slice(&1i16.to_be_bytes());
    g.extend_from_slice(&0i16.to_be_bytes());
    g.extend_from_slice(&0i16.to_be_bytes());
    g.extend_from_slice(&x_max.to_be_bytes());
    g.extend_from_slice(&y_max.to_be_bytes());
    g.extend_from_slice(&2u16.to_be_bytes());
    g.extend_from_slice(&0u16.to_be_bytes());
    g.extend_from_slice(&[0x01, 0x01, 0x01]);
    g.extend_from_slice(&0i16.to_be_bytes());
    g.extend_from_slice(&(x_max / 2).to_be_bytes());
    g.extend_from_slice(&(x_max - x_max / 2).to_be_bytes());
    g.extend_from_slice(&0i16.to_be_bytes());
    g.extend_from_slice(&y_max.to_be_bytes());
    g.extend_from_slice(&(-y_max).to_be_bytes());
    g
}

fn zigzag_glyph(points: u16) -> Vec<u8> {
    // Non-horizontal diagonal segments so every edge is stored in Outline::lines.
    let mut g = Vec::new();
    g.extend_from_slice(&1i16.to_be_bytes());
    g.extend_from_slice(&0i16.to_be_bytes());
    g.extend_from_slice(&0i16.to_be_bytes());
    g.extend_from_slice(&600i16.to_be_bytes());
    g.extend_from_slice(&600i16.to_be_bytes());
    g.extend_from_slice(&(points - 1).to_be_bytes());
    g.extend_from_slice(&0u16.to_be_bytes());
    g.extend(std::iter::repeat_n(0x01u8, usize::from(points)));
    let mut prev_x = 0i16;
    for i in 0..points {
        let x = if i % 2 == 0 { 100 } else { 500 };
        g.extend_from_slice(&(x - prev_x).to_be_bytes());
        prev_x = x;
    }
    let mut prev_y = 0i16;
    for i in 0..points {
        let y = i as i16;
        g.extend_from_slice(&(y - prev_y).to_be_bytes());
        prev_y = y;
    }
    g
}

fn composite_glyph(components: &[u16]) -> Vec<u8> {
    let mut g = Vec::new();
    g.extend_from_slice(&(-1i16).to_be_bytes());
    g.extend_from_slice(&0i16.to_be_bytes());
    g.extend_from_slice(&0i16.to_be_bytes());
    g.extend_from_slice(&600i16.to_be_bytes());
    g.extend_from_slice(&600i16.to_be_bytes());
    for (idx, &gid) in components.iter().enumerate() {
        let flags: u16 = 0x0002 | if idx + 1 < components.len() { 0x0020 } else { 0 };
        g.extend_from_slice(&flags.to_be_bytes());
        g.extend_from_slice(&gid.to_be_bytes());
        g.extend_from_slice(&[0u8, 0u8]); // dx=0, dy=0
    }
    g
}

#[test]
fn hostile_composite_dag_segment_overflow_and_extreme_metrics_count_as_missing() {
    // 1) Binary composite DAG bomb (depth 30 -> 2^30 triangles): glyph 1 = triangle ('B').
    let depth = 30u16;
    let mut glyphs = vec![Vec::new(), simple_triangle_glyph(500, 700)];
    for level in 1..=depth {
        glyphs.push(composite_glyph(&[level, level]));
    }
    let advances = vec![500u16; glyphs.len()];
    let dag_ttf = build_ttf_from_glyphs(
        1000,
        &glyphs,
        &advances,
        &[(b'A' as u16, depth + 1), (b'B' as u16, 1)],
    );
    let dag_font = OutlineFont::new(Arc::new(dag_ttf), 0).expect("parse dag font");
    let started = std::time::Instant::now();
    let (bad_metrics, bad_bitmap) = dag_font.rasterize('A', 24.0);
    assert!(
        started.elapsed() < std::time::Duration::from_secs(1),
        "depth-30 composite DAG took {:?}",
        started.elapsed()
    );
    assert_eq!(bad_metrics, outline_font::Metrics::default());
    assert!(bad_bitmap.is_empty());
    // Normal glyph in the same font still renders.
    let (ok_metrics, ok_bitmap) = dag_font.rasterize('B', 24.0);
    assert!(ok_metrics.width > 0 && ok_bitmap.iter().any(|&a| a > 0));

    // 2) Segment cap: 50 components * 1000 non-horizontal segments = 50_000 segments (> cap),
    // while total composite visits (51) stay below the composite visit budget.
    let seg_glyphs = vec![
        Vec::new(),
        zigzag_glyph(1000),
        composite_glyph(&[1u16; 50]),
    ];
    let seg_ttf = build_ttf_from_glyphs(
        1000,
        &seg_glyphs,
        &[500, 500, 500],
        &[(b'A' as u16, 2), (b'B' as u16, 1)],
    );
    let seg_font = OutlineFont::new(Arc::new(seg_ttf), 0).expect("parse segment font");
    let (seg_metrics, seg_bitmap) = seg_font.rasterize('A', 24.0);
    assert_eq!(seg_metrics, outline_font::Metrics::default());
    assert!(seg_bitmap.is_empty());

    // 3) Extreme metrics (units_per_em = 16, advance = 65535 -> ~98,302 px at 24 px).
    let extreme_ttf = build_ttf_from_glyphs(
        16,
        &[Vec::new(), simple_triangle_glyph(12, 12)],
        &[16, 65535],
        &[(b'A' as u16, 1)],
    );
    let extreme_font = OutlineFont::new(Arc::new(extreme_ttf), 0).expect("parse extreme font");
    let (ext_metrics, ext_bitmap) = extreme_font.rasterize('A', 24.0);
    assert_eq!(ext_metrics, outline_font::Metrics::default());
    assert!(ext_bitmap.is_empty());
}

fn build_named_weighted_ttf_tables(
    family: &str,
    advance: u16,
    x_min: i16,
    x_max: i16,
    weight_class: u16,
) -> Vec<([u8; 4], Vec<u8>)> {
    let mut tables = build_test_ttf_tables(advance, x_min, x_max);
    let mut os2 = vec![0u8; 78];
    os2[4..6].copy_from_slice(&weight_class.to_be_bytes());
    os2[6..8].copy_from_slice(&5u16.to_be_bytes()); // Normal width
    if weight_class >= 700 {
        os2[62..64].copy_from_slice(&0x0020u16.to_be_bytes());
    }
    tables.push((*b"OS/2", os2));

    let utf16: Vec<u8> = family.encode_utf16().flat_map(u16::to_be_bytes).collect();
    let mut name = Vec::new();
    name.extend_from_slice(&0u16.to_be_bytes()); // format 0
    name.extend_from_slice(&1u16.to_be_bytes()); // 1 record
    name.extend_from_slice(&18u16.to_be_bytes()); // stringOffset = 6 + 12
    name.extend_from_slice(&3u16.to_be_bytes()); // Windows platform
    name.extend_from_slice(&1u16.to_be_bytes()); // Unicode BMP
    name.extend_from_slice(&0x0409u16.to_be_bytes()); // en-US
    name.extend_from_slice(&1u16.to_be_bytes()); // Font Family name
    name.extend_from_slice(&(utf16.len() as u16).to_be_bytes());
    name.extend_from_slice(&0u16.to_be_bytes());
    name.extend_from_slice(&utf16);
    tables.push((*b"name", name));

    tables.sort_by_key(|(tag, _)| *tag);
    tables
}

fn build_weighted_ttc(faces: &[(&str, u16, i16, i16, u16)]) -> Vec<u8> {
    let table_sets: Vec<_> = faces
        .iter()
        .map(|&(family, adv, x0, x1, weight)| {
            build_named_weighted_ttf_tables(family, adv, x0, x1, weight)
        })
        .collect();
    let header_len = 12 + table_sets.len() * 4;
    let mut dir_offsets = Vec::with_capacity(table_sets.len());
    let mut cursor = header_len as u32;
    for tables in &table_sets {
        dir_offsets.push(cursor);
        cursor += (12 + tables.len() * 16) as u32;
    }
    let mut all_offsets = Vec::with_capacity(table_sets.len());
    for tables in &table_sets {
        let mut offsets = Vec::with_capacity(tables.len());
        for (_, data) in tables {
            offsets.push(cursor);
            cursor += ((data.len() + 3) & !3) as u32;
        }
        all_offsets.push(offsets);
    }
    let mut out = Vec::with_capacity(cursor as usize);
    out.extend_from_slice(b"ttcf");
    out.extend_from_slice(&1u16.to_be_bytes());
    out.extend_from_slice(&0u16.to_be_bytes());
    out.extend_from_slice(&(table_sets.len() as u32).to_be_bytes());
    for &dir_offset in &dir_offsets {
        out.extend_from_slice(&dir_offset.to_be_bytes());
    }
    for (tables, offsets) in table_sets.iter().zip(&all_offsets) {
        write_sfnt_dir(&mut out, tables, offsets);
    }
    for tables in &table_sets {
        for (_, data) in tables {
            out.extend_from_slice(data);
            while out.len() % 4 != 0 {
                out.push(0);
            }
        }
    }
    out
}

#[test]
fn regular_and_bold_produce_different_ink_for_default_and_imported_fonts() {
    let ink = |bitmap: &[u8]| -> u64 { bitmap.iter().map(|&a| u64::from(a)).sum() };

    // 1. Default CJK font: regular (400) vs bold (700) produce different ink.
    let mut checked_default = 0;
    for path in CJK_FONTS {
        let Ok(bytes) = std::fs::read(path) else {
            continue;
        };
        let data: outline_font::FontData = Arc::new(bytes);
        let reg = OutlineFont::with_weight(Arc::clone(&data), 0, 400, true)
            .expect("load default regular");
        let bold =
            OutlineFont::with_weight(Arc::clone(&data), 0, 700, true).expect("load default bold");
        for ch in ['好', 'A'] {
            let (_, reg_bm) = reg.rasterize(ch, 28.0);
            let (_, bold_bm) = bold.rasterize(ch, 28.0);
            assert_ne!(reg_bm, bold_bm, "{path} {ch:?}: bold must differ from regular");
            assert!(
                ink(&bold_bm) > ink(&reg_bm),
                "{path} {ch:?}: bold ink {} <= regular ink {}",
                ink(&bold_bm),
                ink(&reg_bm)
            );
        }
        checked_default += 1;
    }
    assert!(checked_default > 0 || cfg!(target_os = "linux"), "no CJK font");

    // 2. Imported multi-weight font: collection selection + rasterization give distinct ink.
    let imported: outline_font::FontData = Arc::new(build_weighted_ttc(&[
        ("KeyTaoImported", 360, 40, 220, 400),
        ("KeyTaoImported", 820, 20, 780, 700),
    ]));
    let reg_idx = outline_font::select_collection_face(
        (*imported).as_ref(),
        Some("KeyTaoImported"),
        0,
        400,
    )
    .unwrap();
    let bold_idx = outline_font::select_collection_face(
        (*imported).as_ref(),
        Some("KeyTaoImported"),
        0,
        700,
    )
    .unwrap();
    assert_ne!(reg_idx, bold_idx);
    let reg = OutlineFont::with_weight(Arc::clone(&imported), reg_idx, 400, false)
        .expect("load imported regular");
    let bold = OutlineFont::with_weight(Arc::clone(&imported), bold_idx, 700, false)
        .expect("load imported bold");
    let (_, reg_bm) = reg.rasterize('A', 28.0);
    let (_, bold_bm) = bold.rasterize('A', 28.0);
    assert_ne!(reg_bm, bold_bm);
    assert!(
        ink(&bold_bm) > ink(&reg_bm),
        "imported bold ink {} <= regular ink {}",
        ink(&bold_bm),
        ink(&reg_bm)
    );
}
