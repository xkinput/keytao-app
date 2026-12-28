#[allow(dead_code)]
#[path = "../src/panel_placement.rs"]
mod panel_placement;

use panel_placement::{
    clamp_utf16_fetched, clamped_estimated_anchor_x, classify_tail_shift,
    should_animate_loading_sparkle, word_rect_precedes_caret, TailShiftStatus,
};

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
