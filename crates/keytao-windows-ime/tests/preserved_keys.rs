#[allow(dead_code)]
#[path = "../src/preserved_keys.rs"]
mod preserved_keys;

use preserved_keys::{
    CHORD_REPEAT_POLL_INTERVAL_MS, ChordRepeatGuard, HklAltGrCache, MAX_PRESERVED_SLOTS, MOD_ALT,
    MOD_CONTROL, MOD_SHIFT, MOD_SUPER, PreservedKeyRegistry, PreservedKeySpec,
    PreservedSetConditions, ShortcutCandidate, TF_MOD_CONTROL, TF_MOD_LALT, TF_MOD_RALT,
    TF_MOD_SHIFT, decide_preserved_specs, is_altgr_chord_for_layout, is_reserved_shortcut_chord,
    keysym_to_vk, layout_has_altgr_with_vk_scan, slot_from_guid_parts, slot_guid_parts,
    vk_scan_needs_ctrl_alt,
};
use std::time::{Duration, Instant};

fn all_conditions_open() -> PreservedSetConditions {
    PreservedSetConditions {
        service_active: true,
        has_focused_context: true,
        keyboard_open: true,
        context_allowed: true,
        not_paused: true,
        engine_ready: true,
        no_engine_error: true,
        supports_voice: true,
    }
}

fn vk_scan_result(vk: u8, shift_state: u8) -> i16 {
    ((u16::from(shift_state) << 8) | u16::from(vk)) as i16
}

#[test]
fn altgr_detection_with_fake_vk_key_scan_covers_real_layouts_and_null_hkl() {
    // US / zh-CN layout: no character requires Ctrl+Alt (only plain or Shift).
    let us_scan = |ch: u16| -> i16 {
        match ch {
            0x0040 => vk_scan_result(b'2', 1), // '@' = Shift+2
            0x005B => vk_scan_result(0xDB, 0), // '[' = OEM_4
            0x0061..=0x007A => vk_scan_result((ch - 0x20) as u8, 0),
            0x0041..=0x005A => vk_scan_result(ch as u8, 1),
            _ => -1,
        }
    };
    assert!(!layout_has_altgr_with_vk_scan(us_scan));
    assert!(!vk_scan_needs_ctrl_alt(-1));
    assert!(!vk_scan_needs_ctrl_alt(vk_scan_result(b'2', 1)));
    assert!(!vk_scan_needs_ctrl_alt(vk_scan_result(b'A', 2))); // Ctrl only
    assert!(!vk_scan_needs_ctrl_alt(vk_scan_result(b'A', 4))); // Alt only
    assert!(vk_scan_needs_ctrl_alt(vk_scan_result(b'Q', 2 | 4)));
    assert!(vk_scan_needs_ctrl_alt(vk_scan_result(b'A', 1 | 2 | 4)));

    // German (DE): '@' = Ctrl+Alt+Q, '€' = Ctrl+Alt+E, '{' = Ctrl+Alt+7.
    assert!(layout_has_altgr_with_vk_scan(|ch| match ch {
        0x0040 => vk_scan_result(b'Q', 2 | 4),
        0x20AC => vk_scan_result(b'E', 2 | 4),
        0x007B => vk_scan_result(b'7', 2 | 4),
        _ => -1,
    }));

    // Polish (PL Programmers): 'ą' (U+0105) = Ctrl+Alt+A, 'ł' (U+0142) = Ctrl+Alt+L, 'ż' (U+017C) = Ctrl+Alt+Z.
    assert!(layout_has_altgr_with_vk_scan(|ch| match ch {
        0x0105 => vk_scan_result(b'A', 2 | 4),
        0x0142 => vk_scan_result(b'L', 2 | 4),
        0x017C => vk_scan_result(b'Z', 2 | 4),
        _ => -1,
    }));

    // Czech (CS): '@' = Ctrl+Alt+V, '&' = Ctrl+Alt+C, '{' = Ctrl+Alt+B.
    assert!(layout_has_altgr_with_vk_scan(|ch| match ch {
        0x0040 => vk_scan_result(b'V', 2 | 4),
        0x0026 => vk_scan_result(b'C', 2 | 4),
        0x007B => vk_scan_result(b'B', 2 | 4),
        _ => -1,
    }));

    // French (AZERTY): '@' = Ctrl+Alt+0, '#' = Ctrl+Alt+3, '{' = Ctrl+Alt+4, '€' = Ctrl+Alt+E.
    assert!(layout_has_altgr_with_vk_scan(|ch| match ch {
        0x0040 => vk_scan_result(b'0', 2 | 4),
        0x0023 => vk_scan_result(b'3', 2 | 4),
        0x007B => vk_scan_result(b'4', 2 | 4),
        0x20AC => vk_scan_result(b'E', 2 | 4),
        _ => -1,
    }));

    // US-International: '®' (U+00AE) = Ctrl+Alt+R, 'é' (U+00E9) = Ctrl+Alt+E, '€' (U+20AC) = Ctrl+Alt+5.
    assert!(layout_has_altgr_with_vk_scan(|ch| match ch {
        0x00AE => vk_scan_result(b'R', 2 | 4),
        0x00E9 => vk_scan_result(b'E', 2 | 4),
        0x20AC => vk_scan_result(b'5', 2 | 4),
        _ => -1,
    }));

    // Layout whose ONLY AltGr character is '€' (U+20AC).
    assert!(layout_has_altgr_with_vk_scan(|ch| {
        if ch == 0x20AC {
            vk_scan_result(b'E', 2 | 4)
        } else {
            -1
        }
    }));

    // AltGr chord classification per layout.
    assert!(!is_altgr_chord_for_layout(
        MOD_CONTROL | MOD_ALT,
        false,
        true,
        false
    ));
    assert!(is_altgr_chord_for_layout(
        MOD_CONTROL | MOD_ALT,
        false,
        true,
        true
    ));
    assert!(!is_altgr_chord_for_layout(
        MOD_CONTROL | MOD_ALT,
        true,
        false,
        true
    ));

    // Per-HKL cache probes once per non-zero HKL and re-probes on layout switch.
    let mut cache = HklAltGrCache::default();
    let mut calls = 0;
    assert!(!cache.get_or_probe(0x0409_0409, || {
        calls += 1;
        false
    }));
    assert!(!cache.get_or_probe(0x0409_0409, || {
        calls += 1;
        true
    }));
    assert_eq!(calls, 1);
    assert!(cache.get_or_probe(0x0415_0415, || {
        calls += 1;
        true
    }));
    assert_eq!(calls, 2);
}

#[test]
fn hkl_altgr_cache_must_not_permanently_cache_null_hkl() {
    let mut cache = HklAltGrCache::default();
    let mut calls = 0;
    let first = cache.get_or_probe(0, || {
        calls += 1;
        false
    });
    let second = cache.get_or_probe(0, || {
        calls += 1;
        true
    });
    // HKL 0 always counts as "has AltGr" (fail-safe) and is never cached.
    assert!(first, "null HKL (0) must safely count as having AltGr");
    assert!(second, "null HKL (0) must keep counting as having AltGr");
    assert_eq!(calls, 0, "null HKL (0) must not invoke probe");
    assert_eq!(cache.len(), 0, "null HKL (0) must never be stored in cache");
}

#[test]
fn preserved_set_is_empty_unless_every_condition_of_b_holds() {
    let candidates = vec![
        ShortcutCandidate {
            keysym: b'r' as u32,
            modifiers: MOD_CONTROL | MOD_ALT,
            is_voice: true,
            allow_ctrl_alt_space: false,
        },
        ShortcutCandidate {
            keysym: b'a' as u32,
            modifiers: MOD_CONTROL | MOD_ALT,
            is_voice: false,
            allow_ctrl_alt_space: false,
        },
        ShortcutCandidate {
            keysym: 0x0020,
            modifiers: MOD_CONTROL | MOD_ALT,
            is_voice: false,
            allow_ctrl_alt_space: true,
        },
    ];

    let full = decide_preserved_specs(all_conditions_open(), &candidates, true, |_| None);
    assert_eq!(full.len(), 3);
    assert_eq!(full[0].vk, b'R' as u32); // voice first
    assert_eq!(full[1].vk, b'A' as u32); // AI second
    assert_eq!(full[2].vk, 0x20); // switch/schema third

    // Every single global condition of B turning false empties the entire set.
    let gated_cases: [(&str, fn(&mut PreservedSetConditions)); 7] = [
        ("service_active=false", |c| c.service_active = false),
        ("has_focused_context=false", |c| {
            c.has_focused_context = false
        }),
        ("keyboard_open=false", |c| c.keyboard_open = false),
        ("context_allowed=false", |c| c.context_allowed = false),
        ("not_paused=false", |c| c.not_paused = false),
        ("engine_ready=false", |c| c.engine_ready = false),
        ("no_engine_error=false", |c| c.no_engine_error = false),
    ];
    for (name, disable) in gated_cases {
        let mut cond = all_conditions_open();
        disable(&mut cond);
        let specs = decide_preserved_specs(cond, &candidates, false, |_| None);
        assert!(
            specs.is_empty(),
            "expected empty set when {name}, got {specs:?}"
        );
    }

    // supports_voice=false drops only voice, keeping AI and switch/schema.
    let mut no_voice = all_conditions_open();
    no_voice.supports_voice = false;
    let specs = decide_preserved_specs(no_voice, &candidates, true, |_| None);
    assert_eq!(specs.len(), 2);
    assert!(specs.iter().all(|s| s.vk != b'R' as u32));
}

#[test]
fn preserved_set_includes_only_active_alt_shortcuts_respects_altgr_priority_and_reserved() {
    let mut candidates = vec![
        // Voice first.
        ShortcutCandidate {
            keysym: b'r' as u32,
            modifiers: MOD_CONTROL | MOD_ALT,
            is_voice: true,
            allow_ctrl_alt_space: false,
        },
        // AI second.
        ShortcutCandidate {
            keysym: b'a' as u32,
            modifiers: MOD_CONTROL | MOD_ALT,
            is_voice: false,
            allow_ctrl_alt_space: false,
        },
        // Non-Alt shortcut: must NOT be registered with PreserveKey.
        ShortcutCandidate {
            keysym: 0xFFC1, // F4
            modifiers: 0,
            is_voice: false,
            allow_ctrl_alt_space: true,
        },
        // Schema shortcut with Ctrl+Alt+Space (English switch): MUST be registered.
        ShortcutCandidate {
            keysym: 0x0020,
            modifiers: MOD_CONTROL | MOD_ALT,
            is_voice: false,
            allow_ctrl_alt_space: true,
        },
        // System-reserved chords must be skipped.
        ShortcutCandidate {
            keysym: 0xFFC1, // Alt+F4
            modifiers: MOD_ALT,
            is_voice: false,
            allow_ctrl_alt_space: true,
        },
        ShortcutCandidate {
            keysym: 0x0020, // bare Alt+Space
            modifiers: MOD_ALT,
            is_voice: false,
            allow_ctrl_alt_space: true,
        },
        ShortcutCandidate {
            keysym: 0xFFFF, // Ctrl+Alt+Delete
            modifiers: MOD_CONTROL | MOD_ALT,
            is_voice: false,
            allow_ctrl_alt_space: true,
        },
        ShortcutCandidate {
            keysym: b'k' as u32, // Super+Alt+K
            modifiers: MOD_SUPER | MOD_ALT,
            is_voice: false,
            allow_ctrl_alt_space: false,
        },
    ];

    // Layout WITH AltGr: only TF_MOD_LALT slots (3 shortcuts -> 3 slots).
    let altgr_specs = decide_preserved_specs(all_conditions_open(), &candidates, true, |_| None);
    assert_eq!(altgr_specs.len(), 3);
    assert!(altgr_specs
        .iter()
        .all(|s| s.tf_mods & TF_MOD_LALT != 0 && s.tf_mods & TF_MOD_RALT == 0));

    // Layout WITHOUT AltGr: both TF_MOD_LALT and TF_MOD_RALT slots (3 shortcuts -> 6 slots).
    let non_altgr_specs =
        decide_preserved_specs(all_conditions_open(), &candidates, false, |_| None);
    assert_eq!(non_altgr_specs.len(), 6);
    assert!(
        non_altgr_specs
            .iter()
            .any(|s| s.vk == b'R' as u32 && s.tf_mods == (TF_MOD_CONTROL | TF_MOD_LALT))
    );
    assert!(
        non_altgr_specs
            .iter()
            .any(|s| s.vk == b'R' as u32 && s.tf_mods == (TF_MOD_CONTROL | TF_MOD_RALT))
    );

    // Shared reserved chord check matches schema vs AI/voice rules.
    assert!(!is_reserved_shortcut_chord(
        0x20,
        MOD_CONTROL | MOD_ALT,
        true
    ));
    assert!(is_reserved_shortcut_chord(
        0x20,
        MOD_CONTROL | MOD_ALT,
        false
    ));
    assert!(is_reserved_shortcut_chord(0x20, MOD_ALT, true));

    // Many schema shortcuts do not evict voice/AI at the 32-slot cap.
    for letter in b'b'..=b'z' {
        if letter == b'r' {
            continue;
        }
        candidates.push(ShortcutCandidate {
            keysym: u32::from(letter),
            modifiers: MOD_CONTROL | MOD_ALT,
            is_voice: false,
            allow_ctrl_alt_space: true,
        });
    }
    let capped = decide_preserved_specs(all_conditions_open(), &candidates, false, |_| None);
    assert_eq!(capped.len(), MAX_PRESERVED_SLOTS);
    assert_eq!(capped[0].vk, b'R' as u32);
    assert_eq!(capped[1].vk, b'R' as u32);
    assert_eq!(capped[2].vk, b'A' as u32);
}

#[test]
fn registry_diffs_without_churn_suppresses_refused_until_set_or_layout_changes_and_clears() {
    let ctrl_alt_a = PreservedKeySpec {
        vk: b'A' as u32,
        tf_mods: TF_MOD_CONTROL | TF_MOD_LALT,
        keysym: b'a' as u32,
        rime_mods: MOD_CONTROL | MOD_ALT,
    };
    let ctrl_alt_r = PreservedKeySpec {
        vk: b'R' as u32,
        tf_mods: TF_MOD_CONTROL | TF_MOD_LALT,
        keysym: b'r' as u32,
        rime_mods: MOD_CONTROL | MOD_ALT,
    };
    let ctrl_shift_alt_p = PreservedKeySpec {
        vk: b'P' as u32,
        tf_mods: TF_MOD_CONTROL | TF_MOD_SHIFT | TF_MOD_LALT,
        keysym: b'p' as u32,
        rime_mods: MOD_CONTROL | MOD_SHIFT | MOD_ALT,
    };
    let hkl_us: isize = 0x0409_0409;
    let hkl_de: isize = 0x0407_0407;

    let mut reg = PreservedKeyRegistry::default();
    let first = reg.plan_sync(&[ctrl_alt_a, ctrl_alt_r], hkl_us);
    assert!(first.to_unpreserve.is_empty());
    assert_eq!(first.to_preserve.len(), 2);
    assert_eq!(reg.len(), 2);

    // GUID round-trip for every slot.
    for entry in &first.to_preserve {
        let (d1, d2, d3, d4) = slot_guid_parts(entry.slot).expect("valid slot guid");
        assert_eq!(slot_from_guid_parts(d1, d2, d3, d4), Some(entry.slot));
        assert_eq!(reg.get(entry.slot), Some(entry.spec));
    }
    assert_eq!(slot_guid_parts(MAX_PRESERVED_SLOTS), None);
    assert_eq!(slot_from_guid_parts(0, 0, 0, [0; 8]), None);

    // Unchanged set produces zero COM calls.
    let noop = reg.plan_sync(&[ctrl_alt_a, ctrl_alt_r], hkl_us);
    assert!(noop.to_unpreserve.is_empty());
    assert!(noop.to_preserve.is_empty());

    // Voice disabled and AI P added: only R unpreserved, A untouched, P preserved.
    let diff = reg.plan_sync(&[ctrl_alt_a, ctrl_shift_alt_p], hkl_us);
    assert_eq!(diff.to_unpreserve.len(), 1);
    assert_eq!(diff.to_unpreserve[0].spec.vk, b'R' as u32);
    assert_eq!(diff.to_preserve.len(), 1);
    assert_eq!(diff.to_preserve[0].spec.vk, b'P' as u32);
    assert_eq!(reg.len(), 2);

    // If PreserveKey fails for P, rollback suppresses retries until desired set or HKL changes.
    reg.rollback_preserve(diff.to_preserve[0].slot);
    assert_eq!(reg.len(), 1);
    let unchanged_retry = reg.plan_sync(&[ctrl_alt_a, ctrl_shift_alt_p], hkl_us);
    assert!(unchanged_retry.to_preserve.is_empty());

    // Layout change allows retrying P.
    let layout_retry = reg.plan_sync(&[ctrl_alt_a, ctrl_shift_alt_p], hkl_de);
    assert_eq!(layout_retry.to_preserve.len(), 1);
    assert_eq!(layout_retry.to_preserve[0].spec.vk, b'P' as u32);

    // Deactivate clears all remaining slots.
    let removed = reg.clear();
    assert_eq!(removed.len(), 2);
    assert_eq!(reg.len(), 0);
    assert!(reg.clear().is_empty());
}

#[test]
fn failed_preserve_conflict_does_not_retry_com_on_unchanged_desired_set() {
    let ctrl_alt_r = PreservedKeySpec {
        vk: b'R' as u32,
        tf_mods: TF_MOD_CONTROL | TF_MOD_LALT,
        keysym: b'r' as u32,
        rime_mods: MOD_CONTROL | MOD_ALT,
    };
    let hkl: isize = 0x0804_0804;
    let mut reg = PreservedKeyRegistry::default();
    let first = reg.plan_sync(&[ctrl_alt_r], hkl);
    assert_eq!(first.to_preserve.len(), 1);
    // Simulate PreserveKey returning TF_E_ALREADY_EXISTS (conflict with another TIP / Windows).
    reg.rollback_preserve(first.to_preserve[0].slot);

    // Syncing the exact same unchanged desired set & layout must not churn PreserveKey endlessly.
    let second = reg.plan_sync(&[ctrl_alt_r], hkl);
    assert!(
        second.to_preserve.is_empty(),
        "unchanged conflicted shortcut must not be re-attempted on every sync: {second:?}"
    );
}

#[test]
fn repeat_guard_handles_fast_double_press_three_taps_and_two_second_hold() {
    let vk_r = b'R' as u32;
    let t0 = Instant::now();
    let poll_step = Duration::from_millis(u64::from(CHORD_REPEAT_POLL_INTERVAL_MS));

    // Helper: advance fake timer ticks up to `until` while key state follows `is_down_at(t)`.
    let advance_timer =
        |guard: &mut ChordRepeatGuard, until: Instant, is_down_at: &dyn Fn(Instant) -> bool| {
            while let Some(next_at) = guard.next_poll_at() {
                if next_at > until {
                    break;
                }
                let keep = guard.on_poll_tick(next_at, |vk| vk == vk_r && is_down_at(next_at));
                if !keep {
                    break;
                }
            }
        };

    // 1. Pressing twice within 200 ms (t=0..60ms, then t=180..240ms) in TSF-aware host
    //    (no OnKeyUp delivered while Alt is held) -> MUST yield 2 actions.
    let mut guard = ChordRepeatGuard::default();
    let mut actions = 0usize;
    let is_down_double = |t: Instant| {
        let ms = t.saturating_duration_since(t0).as_millis();
        ms < 60 || (180..240).contains(&ms)
    };
    for &press_ms in &[0u64, 180u64] {
        let now = t0 + Duration::from_millis(press_ms);
        advance_timer(&mut guard, now, &is_down_double);
        if !guard.is_swallowed(1, vk_r) {
            actions += 1;
            guard.mark_handled(1, vk_r, now);
        }
    }
    assert_eq!(
        actions, 2,
        "two presses within 200 ms must produce 2 actions"
    );
    advance_timer(&mut guard, t0 + Duration::from_millis(300), &is_down_double);
    assert!(!guard.is_active(), "timer must stop after release");

    // 2. Tapping R three times with Ctrl+Alt held (t=0..50, 200..250, 400..450) in WPF
    //    (no OnKeyUp for R or Alt) -> MUST yield 3 actions.
    let mut guard = ChordRepeatGuard::default();
    let mut actions = 0usize;
    let is_down_three = |t: Instant| {
        let ms = t.saturating_duration_since(t0).as_millis();
        ms < 50 || (200..250).contains(&ms) || (400..450).contains(&ms)
    };
    for &press_ms in &[0u64, 200u64, 400u64] {
        let now = t0 + Duration::from_millis(press_ms);
        advance_timer(&mut guard, now, &is_down_three);
        if !guard.is_swallowed(1, vk_r) {
            actions += 1;
            guard.mark_handled(1, vk_r, now);
        }
    }
    assert_eq!(
        actions, 3,
        "three taps with Ctrl+Alt held must produce 3 actions"
    );

    // 3. Holding R for 2 s with ~33 ms auto-repeats -> MUST yield exactly 1 action.
    let mut guard = ChordRepeatGuard::default();
    let mut actions = 0usize;
    let is_down_hold = |t: Instant| t.saturating_duration_since(t0).as_millis() < 2000;
    // Initial press at t=0, plus auto-repeats starting at 400 ms every 33 ms up to 1984 ms.
    let mut deliveries = vec![0u64];
    let mut ms = 400u64;
    while ms < 2000 {
        deliveries.push(ms);
        ms += 33;
    }
    for press_ms in deliveries {
        let now = t0 + Duration::from_millis(press_ms);
        advance_timer(&mut guard, now, &is_down_hold);
        if !guard.is_swallowed(1, vk_r) {
            actions += 1;
            guard.mark_handled(1, vk_r, now);
        }
    }
    assert_eq!(
        actions, 1,
        "holding R for 2 s must produce exactly 1 action"
    );
    // After release at t=2000 ms, the next poll tick clears the latch and stops the timer.
    advance_timer(
        &mut guard,
        t0 + Duration::from_millis(2000) + poll_step,
        &is_down_hold,
    );
    assert!(!guard.is_active());

    // 4. Classic host: double-delivery (OnKeyDown + OnPreservedKey) yields 1 action,
    //    and key-up ends the press immediately before any timer tick.
    let mut guard = ChordRepeatGuard::default();
    assert!(!guard.is_swallowed(1, vk_r));
    guard.mark_handled(1, vk_r, t0);
    assert!(guard.is_swallowed(1, vk_r)); // second path immediately swallowed
    assert!(!guard.on_key_up(vk_r as u16)); // key-up ends it at once and stops timer
    assert!(!guard.is_active());
    assert!(!guard.is_swallowed(1, vk_r)); // next press works immediately

    // Releasing Alt or Control also ends it immediately.
    guard.mark_handled(1, vk_r, t0);
    assert!(!guard.on_key_up(0x12)); // VK_MENU
    assert!(!guard.is_active());

    // Focus generation change clears stale latch.
    guard.mark_handled(1, vk_r, t0);
    assert!(!guard.is_swallowed(2, vk_r));
    assert!(!guard.is_active());

    assert_eq!(keysym_to_vk(b'r' as u32), Some(b'R' as u32));
    assert_eq!(keysym_to_vk(0xFFBE), Some(0x70)); // F1
}
