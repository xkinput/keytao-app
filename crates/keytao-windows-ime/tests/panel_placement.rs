#[allow(dead_code)]
#[path = "../src/panel_placement.rs"]
mod panel_placement;

use panel_placement::{
    allows_no_text_fallback, clamp_utf16_fetched, clamped_estimated_anchor_x, classify_tail_shift,
    correction_strikethrough_rgba, effective_appkit_alpha, preedit_caret_rect,
    should_animate_loading_sparkle, verify_tsf_read_utf16, word_rect_precedes_caret,
    CaretMeasurementSource, ShownCorrectionAnchor, SurroundingReplaceOutcome, TailShiftStatus,
};

fn blend_over(bg: [u8; 3], fg: [u8; 4]) -> [u8; 3] {
    let a = fg[3] as f32 / 255.0;
    [
        (bg[0] as f32 * (1.0 - a) + fg[0] as f32 * a).round() as u8,
        (bg[1] as f32 * (1.0 - a) + fg[1] as f32 * a).round() as u8,
        (bg[2] as f32 * (1.0 - a) + fg[2] as f32 * a).round() as u8,
    ]
}

#[test]
fn review_regressions_run_on_macos() {
    // F2: corrupt GetText count > buffer length is rejected instead of panicking.
    assert_eq!(clamp_utf16_fetched(300, 256), None);
    assert_eq!(clamp_utf16_fetched(256, 256), Some(256));
    assert_eq!(clamp_utf16_fetched(4, 256), Some(4));

    // F3: estimated correction anchor stays on the caret's monitor.
    assert_eq!(clamped_estimated_anchor_x(30, 86, 0, 1920), 0);
    assert_eq!(clamped_estimated_anchor_x(400, 86, 0, 1920), 314);
    assert_eq!(clamped_estimated_anchor_x(-1890, 86, -1920, 0), -1920);

    // F4: partial shift or caret at document start with following text is stale.
    assert_eq!(classify_tail_shift(4, -2, false), TailShiftStatus::Shorter);
    assert_eq!(classify_tail_shift(4, 0, true), TailShiftStatus::Shorter);
    assert_eq!(classify_tail_shift(4, -4, false), TailShiftStatus::Full);
    assert_eq!(classify_tail_shift(4, 0, false), TailShiftStatus::Empty);

    // F5: wrong word on previous wrapped line precedes caret even when rect.left > caret_x.
    assert!(word_rect_precedes_caret(700, 200, 140, 228));
    assert!(word_rect_precedes_caret(80, 228, 140, 228));
    assert!(!word_rect_precedes_caret(140, 228, 140, 228));
    assert!(!word_rect_precedes_caret(200, 228, 140, 228));

    // N1: reduced motion suppresses loading sparkle animation.
    assert!(should_animate_loading_sparkle(true, true));
    assert!(!should_animate_loading_sparkle(true, false));
    assert!(!should_animate_loading_sparkle(false, true));
}

#[test]
fn caret_and_red_line_match_macos_parity_numbers() {
    // AppKit 1 - (1 - a)^2 effective alpha: 0.35 (89) -> 147, 0.88 (224) -> 251.
    let caret_alpha = effective_appkit_alpha(89);
    assert_eq!(caret_alpha, 147);

    // Preedit caret blended over default light & dark panels matches macOS within <= 1.
    let light_caret = blend_over([252, 253, 254], [22, 29, 46, caret_alpha]);
    assert_eq!(light_caret, [119, 124, 134]);
    let light_vert_caret = blend_over([254, 254, 255], [22, 29, 46, caret_alpha]);
    assert_eq!(light_vert_caret, [120, 124, 135]);
    let dark_caret = blend_over([36, 46, 71], [242, 245, 253, caret_alpha]);
    assert_eq!(dark_caret, [155, 161, 176]);

    // Preedit caret geometry relative to letters at 13 pt @ 2x (26 px) and 1x (13 px).
    let (cx, cy, cw, ch) = preedit_caret_rect(76.0, 7.5, 38.75, 26.0);
    assert!((cw - 2.86).abs() < 1e-3);
    assert!((cy - (38.75 - 18.33)).abs() < 1e-3);
    assert!((ch - 22.932).abs() < 1e-3);
    assert!(cx >= 76.0 && cx + cw <= 76.0 + 7.5);
    let (_, cy_1x, cw_1x, ch_1x) = preedit_caret_rect(38.0, 3.75, 19.375, 13.0);
    assert!((cw_1x - 1.43).abs() < 1e-3);
    assert!((ch_1x - ch * 0.5).abs() < 1e-3);
    assert!(((19.375 - cy_1x) - (38.75 - cy) * 0.5).abs() < 1e-3);

    // Narrow advance never pushes caret outside [x, x + advance].
    let (nx, _, nw, _) = preedit_caret_rect(10.4, 3.0, 30.0, 26.0);
    assert!(nx >= 10.4 && nx + nw <= 13.4 + 1e-4);

    // Crossed-out red line matches macOS (254,68,72) light and (252,66,70) dark exactly.
    let strike = correction_strikethrough_rgba();
    assert_eq!(strike, [255, 66, 69, 251]);
    assert_eq!(blend_over([211, 224, 247], strike), [254, 68, 72]);
    assert_eq!(blend_over([47, 77, 130], strike), [252, 66, 70]);
}

#[test]
fn correction_replacement_rules_a_and_b_enforce_strict_safety() {
    // Rule (a): corrupt/out-of-range shifts never classify as Empty.
    assert_eq!(classify_tail_shift(4, 2, false), TailShiftStatus::Shorter);
    assert_eq!(classify_tail_shift(4, -6, false), TailShiftStatus::Shorter);

    // Rule (a): GetText verification rejects failure, empty read, truncation, bogus length, or mismatch.
    let expected: Vec<u16> = "格试文本".encode_utf16().collect();
    let other: Vec<u16> = "格式文本".encode_utf16().collect();
    assert!(verify_tsf_read_utf16(true, 4, &expected, &expected));
    assert!(!verify_tsf_read_utf16(false, 4, &expected, &expected));
    assert!(!verify_tsf_read_utf16(true, 0, &expected, &expected));
    assert!(!verify_tsf_read_utf16(true, 2, &expected, &expected));
    assert!(!verify_tsf_read_utf16(true, 300, &expected, &expected));
    assert!(!verify_tsf_read_utf16(true, 4, &other, &expected));
    assert!(!verify_tsf_read_utf16(true, 0, &[], &[]));

    // Rule (b): synthetic Backspace fallback only allowed on NoHostText + same ctx/gen + known unmoved caret measured the same way.
    let anchor = ShownCorrectionAnchor {
        context_raw: 0x1000,
        owner_hwnd: 0x2000,
        input_generation: 7,
        caret: Some((CaretMeasurementSource::Probe, 220, 200, 224)),
    };
    let same_caret = Some((CaretMeasurementSource::Probe, 220, 200, 224));
    assert!(allows_no_text_fallback(
        SurroundingReplaceOutcome::NoHostText,
        Some(anchor),
        0x1000,
        7,
        same_caret,
    ));
    // Never fallback after Aborted (e.g. shorter doc, GetText fail, failed SetText) or Replaced.
    assert!(!allows_no_text_fallback(
        SurroundingReplaceOutcome::Aborted,
        Some(anchor),
        0x1000,
        7,
        same_caret,
    ));
    assert!(!allows_no_text_fallback(
        SurroundingReplaceOutcome::Replaced,
        Some(anchor),
        0x1000,
        7,
        same_caret,
    ));
    // Caret moved by 1 px -> blocked.
    assert!(!allows_no_text_fallback(
        SurroundingReplaceOutcome::NoHostText,
        Some(anchor),
        0x1000,
        7,
        Some((CaretMeasurementSource::Probe, 221, 200, 224)),
    ));
    // Different measurement source -> blocked ("measured the same way").
    assert!(!allows_no_text_fallback(
        SurroundingReplaceOutcome::NoHostText,
        Some(anchor),
        0x1000,
        7,
        Some((CaretMeasurementSource::System, 220, 200, 224)),
    ));
    // Unknown caret (either when shown or now) counts as moved -> blocked.
    assert!(!allows_no_text_fallback(
        SurroundingReplaceOutcome::NoHostText,
        Some(anchor),
        0x1000,
        7,
        None,
    ));
    assert!(!allows_no_text_fallback(
        SurroundingReplaceOutcome::NoHostText,
        Some(ShownCorrectionAnchor {
            caret: None,
            ..anchor
        }),
        0x1000,
        7,
        same_caret,
    ));
    // Missing shown anchor (e.g. invalidated by intervening key) -> blocked.
    assert!(!allows_no_text_fallback(
        SurroundingReplaceOutcome::NoHostText,
        None,
        0x1000,
        7,
        same_caret,
    ));
    // Context or input_generation changed -> blocked.
    assert!(!allows_no_text_fallback(
        SurroundingReplaceOutcome::NoHostText,
        Some(anchor),
        0x1001,
        7,
        same_caret,
    ));
    assert!(!allows_no_text_fallback(
        SurroundingReplaceOutcome::NoHostText,
        Some(anchor),
        0x1000,
        8,
        same_caret,
    ));
}
