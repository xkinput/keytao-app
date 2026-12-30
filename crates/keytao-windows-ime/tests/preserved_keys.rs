#[allow(dead_code)]
#[path = "../src/preserved_keys.rs"]
mod preserved_keys;

use preserved_keys::{
    build_preserved_specs, is_altgr_chord_for_layout, is_altgr_output, keysym_to_vk,
    layout_has_altgr_with_probe, slot_from_guid_parts, slot_guid_parts, HklAltGrCache,
    PreservedAiAction, PreservedKeyRegistry, PreservedKeyRepeatGuard, PreservedKeySpec,
    PreservedShortcutKind, ShortcutCandidate, MAX_PRESERVED_SLOTS, MOD_ALT, MOD_CONTROL, MOD_SHIFT,
    MOD_SUPER, PRESERVED_REPEAT_STALE_MS, TF_MOD_CONTROL, TF_MOD_LALT, TF_MOD_RALT, TF_MOD_SHIFT,
};

#[test]
fn altgr_detection_decides_from_layout_probe_and_caches_per_hkl() {
    // US / zh-CN layout: Ctrl+Alt produces nothing -> no AltGr -> Right Alt allowed.
    assert!(!layout_has_altgr_with_probe(|_| false));
    assert!(!is_altgr_output(0, &[0; 4]));
    assert!(!is_altgr_output(1, &[0x001B, 0, 0, 0])); // control char is not AltGr
    assert!(!is_altgr_chord_for_layout(
        MOD_CONTROL | MOD_ALT,
        false,
        true,
        false
    ));

    // Polish / German layout: Ctrl+Alt+E produces '€' -> has AltGr -> Right Alt rejected.
    assert!(layout_has_altgr_with_probe(|vk| vk == b'E' as u16));
    assert!(is_altgr_output(1, &['€' as u16, 0, 0, 0]));
    assert!(is_altgr_output(-1, &[0; 4])); // dead key counts as AltGr
    assert!(is_altgr_chord_for_layout(
        MOD_CONTROL | MOD_ALT,
        false,
        true,
        true
    ));
    // Left Alt on an AltGr layout is still a real Ctrl+Alt shortcut, not AltGr.
    assert!(!is_altgr_chord_for_layout(
        MOD_CONTROL | MOD_ALT,
        true,
        false,
        true
    ));

    // Cache probes at most once per HKL and re-probes on layout switch.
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
fn preserved_set_includes_only_active_alt_shortcuts_and_respects_altgr_and_reserved() {
    let candidates = vec![
        // Non-Alt shortcut: must NOT be registered with PreserveKey.
        ShortcutCandidate {
            keysym: 0xFFC1, // F4
            modifiers: 0,
            kind: PreservedShortcutKind::Schema {
                keysym: 0xFFC1,
                rime_mods: 0,
            },
        },
        // Schema shortcut with Ctrl+Alt+Space (English switch): MUST be registered.
        ShortcutCandidate {
            keysym: 0x0020,
            modifiers: MOD_CONTROL | MOD_ALT,
            kind: PreservedShortcutKind::Schema {
                keysym: 0x0020,
                rime_mods: MOD_CONTROL | MOD_ALT,
            },
        },
        // AI assistant Ctrl+Alt+A
        ShortcutCandidate {
            keysym: b'a' as u32,
            modifiers: MOD_CONTROL | MOD_ALT,
            kind: PreservedShortcutKind::Ai {
                action: Some(PreservedAiAction::Assistant),
                keysym: b'a' as u32,
                rime_mods: MOD_CONTROL | MOD_ALT,
            },
        },
        // Voice Ctrl+Alt+R
        ShortcutCandidate {
            keysym: b'r' as u32,
            modifiers: MOD_CONTROL | MOD_ALT,
            kind: PreservedShortcutKind::Voice {
                keysym: b'r' as u32,
                rime_mods: MOD_CONTROL | MOD_ALT,
            },
        },
        // System-reserved chords must be skipped.
        ShortcutCandidate {
            keysym: 0xFFC1, // Alt+F4
            modifiers: MOD_ALT,
            kind: PreservedShortcutKind::Schema {
                keysym: 0xFFC1,
                rime_mods: MOD_ALT,
            },
        },
        ShortcutCandidate {
            keysym: 0x0020, // bare Alt+Space
            modifiers: MOD_ALT,
            kind: PreservedShortcutKind::Schema {
                keysym: 0x0020,
                rime_mods: MOD_ALT,
            },
        },
        ShortcutCandidate {
            keysym: 0xFFFF, // Ctrl+Alt+Delete
            modifiers: MOD_CONTROL | MOD_ALT,
            kind: PreservedShortcutKind::Schema {
                keysym: 0xFFFF,
                rime_mods: MOD_CONTROL | MOD_ALT,
            },
        },
        ShortcutCandidate {
            keysym: b'k' as u32, // Super+Alt+K
            modifiers: MOD_SUPER | MOD_ALT,
            kind: PreservedShortcutKind::Ai {
                action: Some(PreservedAiAction::LivePolish),
                keysym: b'k' as u32,
                rime_mods: MOD_SUPER | MOD_ALT,
            },
        },
    ];

    // Layout WITH AltGr: only TF_MOD_LALT slots (3 shortcuts -> 3 slots).
    let altgr_specs = build_preserved_specs(&candidates, true);
    assert_eq!(altgr_specs.len(), 3);
    assert!(altgr_specs
        .iter()
        .all(|s| s.tf_mods & TF_MOD_LALT != 0 && s.tf_mods & TF_MOD_RALT == 0));

    // Layout WITHOUT AltGr: both TF_MOD_LALT and TF_MOD_RALT slots (3 shortcuts -> 6 slots).
    let non_altgr_specs = build_preserved_specs(&candidates, false);
    assert_eq!(non_altgr_specs.len(), 6);
    assert!(non_altgr_specs.iter().any(|s| {
        s.vk == b'R' as u32
            && s.tf_mods == (TF_MOD_CONTROL | TF_MOD_LALT)
            && matches!(s.kind, PreservedShortcutKind::Voice { .. })
    }));
    assert!(non_altgr_specs.iter().any(|s| {
        s.vk == b'R' as u32
            && s.tf_mods == (TF_MOD_CONTROL | TF_MOD_RALT)
            && matches!(s.kind, PreservedShortcutKind::Voice { .. })
    }));
}

#[test]
fn registry_diffs_without_churn_rolls_back_failed_preserve_and_clears_on_deactivate() {
    let ctrl_alt_a = PreservedKeySpec {
        vk: b'A' as u32,
        tf_mods: TF_MOD_CONTROL | TF_MOD_LALT,
        kind: PreservedShortcutKind::Ai {
            action: Some(PreservedAiAction::Assistant),
            keysym: b'a' as u32,
            rime_mods: MOD_CONTROL | MOD_ALT,
        },
    };
    let ctrl_alt_r = PreservedKeySpec {
        vk: b'R' as u32,
        tf_mods: TF_MOD_CONTROL | TF_MOD_LALT,
        kind: PreservedShortcutKind::Voice {
            keysym: b'r' as u32,
            rime_mods: MOD_CONTROL | MOD_ALT,
        },
    };
    let ctrl_shift_alt_p = PreservedKeySpec {
        vk: b'P' as u32,
        tf_mods: TF_MOD_CONTROL | TF_MOD_SHIFT | TF_MOD_LALT,
        kind: PreservedShortcutKind::Ai {
            action: Some(PreservedAiAction::LivePolish),
            keysym: b'p' as u32,
            rime_mods: MOD_CONTROL | MOD_SHIFT | MOD_ALT,
        },
    };

    let mut reg = PreservedKeyRegistry::default();
    let first = reg.plan_sync(&[ctrl_alt_a, ctrl_alt_r]);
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
    let noop = reg.plan_sync(&[ctrl_alt_a, ctrl_alt_r]);
    assert!(noop.to_unpreserve.is_empty());
    assert!(noop.to_preserve.is_empty());

    // Voice disabled (e.g. AppContainer / helper removed) and AI P added:
    // only R is unpreserved, A stays untouched, P is preserved.
    let diff = reg.plan_sync(&[ctrl_alt_a, ctrl_shift_alt_p]);
    assert_eq!(diff.to_unpreserve.len(), 1);
    assert_eq!(diff.to_unpreserve[0].spec.vk, b'R' as u32);
    assert_eq!(diff.to_preserve.len(), 1);
    assert_eq!(diff.to_preserve[0].spec.vk, b'P' as u32);
    assert_eq!(reg.len(), 2);

    // If PreserveKey fails for P, rolling back removes P so Deactivate won't unpreserve it.
    reg.rollback_preserve(diff.to_preserve[0].slot);
    assert_eq!(reg.len(), 1);

    // Deactivate clears all remaining slots.
    let removed = reg.clear();
    assert_eq!(removed.len(), 1);
    assert_eq!(removed[0].spec.vk, b'A' as u32);
    assert_eq!(reg.len(), 0);
    assert!(reg.clear().is_empty());
}

#[test]
fn repeat_guard_suppresses_held_repeats_and_double_delivery_until_release_or_timeout() {
    use std::time::{Duration, Instant};

    let mut guard = PreservedKeyRepeatGuard::default();
    let vk = b'R' as u32;
    let t0 = Instant::now();

    assert!(!guard.check_and_refresh_repeat(1, vk, t0));
    guard.mark_handled(1, vk, t0);
    // Double-delivery from the other path (sink <-> preserved) is suppressed immediately.
    assert!(guard.is_held_vk(1, vk, t0 + Duration::from_millis(5)));
    assert!(guard.check_and_refresh_repeat(1, vk, t0 + Duration::from_millis(450)));

    // Holding for 1.5 s with ~40 ms auto-repeats keeps refreshing and never toggles again.
    let mut t = t0 + Duration::from_millis(450);
    for _ in 0..35 {
        t += Duration::from_millis(40);
        assert!(guard.check_and_refresh_repeat(1, vk, t));
    }

    // Polling while key is still held keeps suppressing repeats.
    guard.poll_key_state(|k| k == vk);
    assert!(guard.is_held_vk(1, vk, t + Duration::from_millis(50)));

    // Polling after key released clears latch.
    guard.poll_key_state(|_| false);
    assert!(!guard.check_and_refresh_repeat(1, vk, t + Duration::from_millis(60)));

    // Releasing Alt also clears latch even if R key-up never arrived.
    guard.mark_handled(1, vk, t);
    assert!(guard.is_held_vk(1, vk, t + Duration::from_millis(10)));
    guard.on_key_up(0x12); // VK_MENU
    assert!(!guard.check_and_refresh_repeat(1, vk, t + Duration::from_millis(20)));

    // Even if all key-ups and timers were missed, a press after >1200 ms unlocks cleanly.
    guard.mark_handled(1, vk, t);
    assert!(!guard.check_and_refresh_repeat(
        1,
        vk,
        t + Duration::from_millis(PRESERVED_REPEAT_STALE_MS + 1)
    ));

    // Focus generation change clears latch.
    guard.mark_handled(1, vk, t);
    assert!(!guard.check_and_refresh_repeat(2, vk, t + Duration::from_millis(10)));

    assert_eq!(keysym_to_vk(b'r' as u32), Some(b'R' as u32));
    assert_eq!(keysym_to_vk(0xFFBE), Some(0x70)); // F1
}

#[test]
fn hkl_altgr_cache_must_not_permanently_cache_null_hkl() {
    let mut cache = HklAltGrCache::default();
    let mut calls = 0;
    let _ = cache.get_or_probe(0, || {
        calls += 1;
        false
    });
    let second = cache.get_or_probe(0, || {
        calls += 1;
        true
    });
    assert_eq!(calls, 2, "null HKL (0) must not be cached permanently");
    assert!(second);
}

#[test]
fn failed_preserve_conflict_does_not_retry_com_on_unchanged_desired_set() {
    let ctrl_alt_r = PreservedKeySpec {
        vk: b'R' as u32,
        tf_mods: TF_MOD_CONTROL | TF_MOD_LALT,
        kind: PreservedShortcutKind::Voice {
            keysym: b'r' as u32,
            rime_mods: MOD_CONTROL | MOD_ALT,
        },
    };
    let mut reg = PreservedKeyRegistry::default();
    let first = reg.plan_sync(&[ctrl_alt_r]);
    assert_eq!(first.to_preserve.len(), 1);
    // Simulate PreserveKey returning TF_E_ALREADY_EXISTS (conflict with another TIP / Windows).
    reg.rollback_preserve(first.to_preserve[0].slot);

    // Syncing the exact same unchanged desired set again must not churn PreserveKey endlessly.
    let second = reg.plan_sync(&[ctrl_alt_r]);
    assert!(
        second.to_preserve.is_empty(),
        "unchanged conflicted shortcut must not be re-attempted on every sync: {second:?}"
    );
}
