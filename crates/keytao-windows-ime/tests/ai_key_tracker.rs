#[path = "../src/ai_key_tracker.rs"]
#[allow(dead_code)]
mod ai_key_tracker;

use ai_key_tracker::{AiKeyTracker, ClaimedAiKey, PhysicalKey};

const ACTION_ASSISTANT: u8 = 0;

const SCAN_A: isize = 0x1E << 16;
const SCAN_GRAVE: isize = 0x29 << 16;
const REPEAT_BIT: isize = 1 << 30;

#[test]
fn physical_scan_code_matches_release_after_shift_up_or_layout_change() {
    let mut tracker = AiKeyTracker::default();
    let press = PhysicalKey::from_raw(0xC0, SCAN_GRAVE); // VK_OEM_3
    tracker.begin_test_key_down(1, press, SCAN_GRAVE);
    tracker.claim_ai_key(
        1,
        ClaimedAiKey {
            physical_key: press,
            lparam: SCAN_GRAVE,
            keysym: 0x60,
            mods: 0x05,
            action: Some(ACTION_ASSISTANT),
        },
    );
    assert!(tracker.begin_key_down(1, press, SCAN_GRAVE).is_some());
    tracker.record_swallowed(1, press);

    // Layout changed or VK remapped on release, but physical scan code is unchanged.
    let release_after_layout_change = PhysicalKey::from_raw(0xDF, SCAN_GRAVE | REPEAT_BIT);
    assert!(tracker.has_swallowed_release(1, release_after_layout_change));
    assert!(tracker.take_swallowed_release(1, release_after_layout_change));
    assert!(!tracker.has_swallowed_release(1, release_after_layout_change));
}

#[test]
fn lost_release_never_swallows_next_normal_release_or_ignores_next_press() {
    let mut tracker = AiKeyTracker::default();
    let key_a = PhysicalKey::from_raw(0x41, SCAN_A);

    // Swallow Ctrl+Alt+A and lose its release.
    tracker.begin_test_key_down(1, key_a, SCAN_A);
    tracker.record_swallowed(1, key_a);

    // 1. Focus/context change bumps input_generation -> record cleared.
    assert!(!tracker.has_swallowed_release(2, key_a));
    assert!(!tracker.take_swallowed_release(2, key_a));

    // 2. Lost release WITHOUT focus change: next normal A press (even if
    // OnTestKeyDown returns FALSE and OnKeyDown never runs) clears the record.
    tracker.record_swallowed(2, key_a);
    tracker.begin_test_key_down(2, key_a, SCAN_A);
    assert!(
        !tracker.has_swallowed_release(2, key_a),
        "normal key press whose OnTestKeyDown returned FALSE must not have its release swallowed"
    );

    // 3. Lost release WITHOUT focus change, host calls OnKeyDown directly:
    tracker.record_swallowed(2, key_a);
    assert!(tracker.begin_key_down(2, key_a, SCAN_A).is_none());
    assert!(!tracker.has_swallowed_release(2, key_a));

    // 4. Hardware repeat preserves swallowed record, does not clear it.
    tracker.record_swallowed(2, key_a);
    tracker.begin_test_key_down(2, key_a, SCAN_A | REPEAT_BIT);
    assert!(tracker.has_swallowed_release(2, key_a));
    assert!(tracker.take_swallowed_release(2, key_a));
}

#[test]
fn claimed_ai_binding_from_test_key_down_survives_setting_change_before_key_down() {
    let mut tracker = AiKeyTracker::default();
    let key_a = PhysicalKey::from_raw(0x41, SCAN_A);
    let expected = ClaimedAiKey {
        physical_key: key_a,
        lparam: SCAN_A,
        keysym: b'a' as u32,
        mods: 0x0C,
        action: Some(ACTION_ASSISTANT),
    };
    tracker.begin_test_key_down(5, key_a, SCAN_A);
    tracker.claim_ai_key(5, expected);

    // Same generation: OnKeyDown receives exact binding claimed in OnTestKeyDown.
    assert_eq!(tracker.begin_key_down(5, key_a, SCAN_A), Some(expected));
    // Claim is single-use.
    assert_eq!(tracker.begin_key_down(5, key_a, SCAN_A), None);

    // Focus change between OnTestKeyDown and OnKeyDown discards the stale claim.
    tracker.begin_test_key_down(5, key_a, SCAN_A);
    tracker.claim_ai_key(5, expected);
    assert_eq!(tracker.begin_key_down(6, key_a, SCAN_A), None);
}

#[test]
fn deferred_ai_key_release_is_swallowed_whether_released_before_or_after_replay() {
    let mut tracker = AiKeyTracker::default();
    let key_a = PhysicalKey::from_raw(0x41, SCAN_A);

    // OnKeyDown swallows and defers the key -> records physical key immediately.
    tracker.begin_test_key_down(3, key_a, SCAN_A);
    tracker.record_swallowed(3, key_a);

    // Case A: released before deferred replay runs -> release is swallowed,
    // and replay does not re-insert, so next normal key's release passes through.
    assert!(tracker.take_swallowed_release(3, key_a));
    assert!(!tracker.has_swallowed_release(3, key_a));

    // Case B: released after deferred replay -> still swallowed once.
    tracker.begin_test_key_down(3, key_a, SCAN_A);
    tracker.record_swallowed(3, key_a);
    assert!(tracker.has_swallowed_release(3, key_a));
    assert!(tracker.take_swallowed_release(3, key_a));
    assert!(!tracker.take_swallowed_release(3, key_a));
}
