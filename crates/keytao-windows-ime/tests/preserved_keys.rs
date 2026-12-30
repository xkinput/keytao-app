#[allow(dead_code)]
#[path = "../src/preserved_keys.rs"]
mod preserved_keys;

use preserved_keys::{
    CHORD_REPEAT_POLL_INTERVAL_MS, ChordRepeatGuard, EngineWakeGate, HklAltGrCache,
    MAX_PRESERVED_SLOTS, MOD_ALT, MOD_CONTROL, MOD_SHIFT, MOD_SUPER, PROBE_FAILED_RETRY_DELAYS_MS,
    PreservedKeyRegistry, PreservedKeySpec, PreservedSetConditions, ProbeFailedRetry,
    ShortcutCandidate, TF_MOD_CONTROL, TF_MOD_LALT, TF_MOD_RALT, TF_MOD_SHIFT,
    decide_preserved_specs, find_physically_down_preserved_spec, is_altgr_chord_for_layout,
    is_reserved_shortcut_chord, keysym_to_vk_with_layout, layout_has_altgr_with_vk_scan,
    preserved_spec_physically_down, should_swallow_shortcut_repeat, slot_from_guid_parts,
    slot_guid_parts, vk_scan_needs_ctrl_alt,
};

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

    // Real AltGr layouts: DE, PL, CS, FR (AZERTY), US-Int, and euro-only.
    let altgr_layouts: &[(&str, &[(u16, u8)])] = &[
        ("DE", &[(0x0040, b'Q'), (0x20AC, b'E'), (0x007B, b'7')]),
        ("PL", &[(0x0105, b'A'), (0x0142, b'L'), (0x017C, b'Z')]),
        ("CS", &[(0x0040, b'V'), (0x0026, b'C'), (0x007B, b'B')]),
        ("FR", &[(0x0040, b'0'), (0x0023, b'3'), (0x007B, b'4'), (0x20AC, b'E')]),
        ("US-Int", &[(0x00AE, b'R'), (0x00E9, b'E'), (0x20AC, b'5')]),
        ("Euro-only", &[(0x20AC, b'E')]),
    ];
    for &(name, mappings) in altgr_layouts {
        assert!(
            layout_has_altgr_with_vk_scan(|ch| {
                mappings
                    .iter()
                    .find(|&&(c, _)| c == ch)
                    .map_or(-1, |&(_, vk)| vk_scan_result(vk, 2 | 4))
            }),
            "layout {name} must be detected as AltGr"
        );
    }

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
    assert_eq!(full[0].vk, b'R' as u32);
    assert_eq!(full[1].vk, b'A' as u32);
    assert_eq!(full[2].vk, 0x20);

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

    let mut no_voice = all_conditions_open();
    no_voice.supports_voice = false;
    let specs = decide_preserved_specs(no_voice, &candidates, true, |_| None);
    assert_eq!(specs.len(), 2);
    assert!(specs.iter().all(|s| s.vk != b'R' as u32));
}

#[test]
fn preserved_set_includes_only_active_alt_shortcuts_respects_altgr_priority_and_reserved() {
    let mut candidates = vec![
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
            keysym: 0xFFC1, // F4 (non-Alt)
            modifiers: 0,
            is_voice: false,
            allow_ctrl_alt_space: true,
        },
        ShortcutCandidate {
            keysym: 0x0020, // Ctrl+Alt+Space (English switch)
            modifiers: MOD_CONTROL | MOD_ALT,
            is_voice: false,
            allow_ctrl_alt_space: true,
        },
        ShortcutCandidate {
            keysym: 0xFFC1, // Alt+F4 (reserved)
            modifiers: MOD_ALT,
            is_voice: false,
            allow_ctrl_alt_space: true,
        },
        ShortcutCandidate {
            keysym: 0x0020, // bare Alt+Space (reserved)
            modifiers: MOD_ALT,
            is_voice: false,
            allow_ctrl_alt_space: true,
        },
        ShortcutCandidate {
            keysym: 0xFFFF, // Ctrl+Alt+Delete (reserved)
            modifiers: MOD_CONTROL | MOD_ALT,
            is_voice: false,
            allow_ctrl_alt_space: true,
        },
        ShortcutCandidate {
            keysym: b'k' as u32, // Super+Alt+K (reserved)
            modifiers: MOD_SUPER | MOD_ALT,
            is_voice: false,
            allow_ctrl_alt_space: false,
        },
    ];

    let altgr_specs = decide_preserved_specs(all_conditions_open(), &candidates, true, |_| None);
    assert_eq!(altgr_specs.len(), 3);
    assert!(altgr_specs
        .iter()
        .all(|s| s.tf_mods & TF_MOD_LALT != 0 && s.tf_mods & TF_MOD_RALT == 0));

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
fn layout_dependent_punctuation_without_key_is_not_registered_with_us_fallback() {
    assert_eq!(keysym_to_vk_with_layout(b'r' as u32, |_| None), Some(b'R' as u32));
    assert_eq!(keysym_to_vk_with_layout(0xFFBE, |_| None), Some(0x70)); // F1
    // When the active layout has no direct key for '`' or '[', no US VK_OEM_* fallback is used.
    assert_eq!(keysym_to_vk_with_layout(b'`' as u32, |_| None), None);
    assert_eq!(keysym_to_vk_with_layout(b'[' as u32, |_| None), None);
    assert_eq!(
        keysym_to_vk_with_layout(b'[' as u32, |ch| (ch == '[').then_some(0xDB)),
        Some(0xDB)
    );

    let candidates = [ShortcutCandidate {
        keysym: b'`' as u32,
        modifiers: MOD_CONTROL | MOD_ALT,
        is_voice: false,
        allow_ctrl_alt_space: true,
    }];
    assert!(decide_preserved_specs(all_conditions_open(), &candidates, true, |_| None).is_empty());
    let mapped = decide_preserved_specs(all_conditions_open(), &candidates, true, |ch| {
        (ch == '`').then_some(0xC0)
    });
    assert_eq!(mapped.len(), 1);
    assert_eq!(mapped[0].vk, 0xC0);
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
    assert_eq!(reg.active_specs().len(), 2);

    for entry in &first.to_preserve {
        let (d1, d2, d3, d4) = slot_guid_parts(entry.slot).expect("valid slot guid");
        assert_eq!(slot_from_guid_parts(d1, d2, d3, d4), Some(entry.slot));
        assert_eq!(reg.get(entry.slot), Some(entry.spec));
    }
    assert_eq!(slot_guid_parts(MAX_PRESERVED_SLOTS), None);
    assert_eq!(slot_from_guid_parts(0, 0, 0, [0; 8]), None);

    let noop = reg.plan_sync(&[ctrl_alt_a, ctrl_alt_r], hkl_us);
    assert!(noop.to_unpreserve.is_empty());
    assert!(noop.to_preserve.is_empty());

    let diff = reg.plan_sync(&[ctrl_alt_a, ctrl_shift_alt_p], hkl_us);
    assert_eq!(diff.to_unpreserve.len(), 1);
    assert_eq!(diff.to_unpreserve[0].spec.vk, b'R' as u32);
    assert_eq!(diff.to_preserve.len(), 1);
    assert_eq!(diff.to_preserve[0].spec.vk, b'P' as u32);
    assert_eq!(reg.len(), 2);

    // Rollback suppresses retries until desired set or HKL changes.
    reg.rollback_preserve(diff.to_preserve[0].slot);
    assert_eq!(reg.len(), 1);
    let unchanged_retry = reg.plan_sync(&[ctrl_alt_a, ctrl_shift_alt_p], hkl_us);
    assert!(unchanged_retry.to_preserve.is_empty());

    let layout_retry = reg.plan_sync(&[ctrl_alt_a, ctrl_shift_alt_p], hkl_de);
    assert_eq!(layout_retry.to_preserve.len(), 1);
    assert_eq!(layout_retry.to_preserve[0].spec.vk, b'P' as u32);

    let removed = reg.clear();
    assert_eq!(removed.len(), 2);
    assert_eq!(reg.len(), 0);
    assert!(reg.clear().is_empty());
}

#[test]
fn repeat_guard_handles_fast_double_press_three_taps_and_two_second_hold() {
    let vk_r = b'R' as u32;
    let poll_step = u64::from(CHORD_REPEAT_POLL_INTERVAL_MS);

    let advance_timer = |guard: &mut ChordRepeatGuard,
                         next_poll: &mut Option<u64>,
                         until: u64,
                         is_down_at: &dyn Fn(u64) -> bool| {
        while let Some(t) = *next_poll {
            if t > until {
                break;
            }
            let keep = guard.on_poll_tick(|vk| vk == vk_r && is_down_at(t));
            *next_poll = keep.then_some(t + poll_step);
        }
    };

    // 1. Pressing twice within 200 ms (t=0..60ms, then t=180..240ms) -> 2 actions.
    let mut guard = ChordRepeatGuard::default();
    let mut next_poll = None;
    let mut actions = 0usize;
    let is_down_double = |ms: u64| ms < 60 || (180..240).contains(&ms);
    for &press_ms in &[0u64, 180u64] {
        advance_timer(&mut guard, &mut next_poll, press_ms, &is_down_double);
        if !guard.is_swallowed(1, vk_r) {
            actions += 1;
            guard.mark_handled(1, vk_r);
            next_poll = Some(press_ms + poll_step);
        }
    }
    assert_eq!(actions, 2, "two presses within 200 ms must produce 2 actions");
    advance_timer(&mut guard, &mut next_poll, 300, &is_down_double);
    assert!(!guard.is_active(), "timer must stop after release");

    // 2. Tapping R three times with Ctrl+Alt held -> 3 actions.
    let mut guard = ChordRepeatGuard::default();
    let mut next_poll = None;
    let mut actions = 0usize;
    let is_down_three =
        |ms: u64| ms < 50 || (200..250).contains(&ms) || (400..450).contains(&ms);
    for &press_ms in &[0u64, 200u64, 400u64] {
        advance_timer(&mut guard, &mut next_poll, press_ms, &is_down_three);
        if !guard.is_swallowed(1, vk_r) {
            actions += 1;
            guard.mark_handled(1, vk_r);
            next_poll = Some(press_ms + poll_step);
        }
    }
    assert_eq!(actions, 3, "three taps with Ctrl+Alt held must produce 3 actions");

    // 3. Holding R for 2 s with ~33 ms auto-repeats -> 1 action.
    let mut guard = ChordRepeatGuard::default();
    let mut next_poll = None;
    let mut actions = 0usize;
    let is_down_hold = |ms: u64| ms < 2000;
    let mut deliveries = vec![0u64];
    let mut ms = 400u64;
    while ms < 2000 {
        deliveries.push(ms);
        ms += 33;
    }
    for press_ms in deliveries {
        advance_timer(&mut guard, &mut next_poll, press_ms, &is_down_hold);
        if !guard.is_swallowed(1, vk_r) {
            actions += 1;
            guard.mark_handled(1, vk_r);
            next_poll = Some(press_ms + poll_step);
        }
    }
    assert_eq!(actions, 1, "holding R for 2 s must produce exactly 1 action");
    advance_timer(&mut guard, &mut next_poll, 2000 + poll_step, &is_down_hold);
    assert!(!guard.is_active());

    // 4. Classic host: double-delivery + key-up + focus generation change.
    let mut guard = ChordRepeatGuard::default();
    assert!(!guard.is_swallowed(1, vk_r));
    guard.mark_handled(1, vk_r);
    assert!(guard.is_swallowed(1, vk_r));
    assert!(!guard.on_key_up(vk_r as u16));
    assert!(!guard.is_active());
    assert!(!guard.is_swallowed(1, vk_r));

    guard.mark_handled(1, vk_r);
    assert!(!guard.on_key_up(0x12)); // VK_MENU
    assert!(!guard.is_active());

    guard.mark_handled(1, vk_r);
    assert!(!guard.is_swallowed(2, vk_r));
    assert!(!guard.is_active());
}

#[test]
fn engine_wake_gate_handles_pre_hwnd_recreate_detach_and_deactivate() {
    let mut gate = EngineWakeGate::default();
    let mut posted = Vec::new();

    // Notify before window exists queues pending without posting.
    assert!(!gate.notify(|h| {
        posted.push(h);
        true
    }));
    assert!(gate.is_pending());
    assert!(posted.is_empty());

    // Attaching the first window drains pending immediately.
    assert!(gate.attach_hwnd(101, |h| {
        posted.push(h);
        true
    }));
    assert_eq!(posted, vec![101]);
    assert!(!gate.is_pending());

    // Normal notify posts directly.
    assert!(gate.notify(|h| {
        posted.push(h);
        true
    }));
    assert_eq!(posted, vec![101, 101]);

    // Detach during recreate gap: stale handle never gets posted; new handle receives pending wake.
    gate.detach_hwnd(999); // mismatched handle ignored
    assert!(gate.has_hwnd());
    gate.detach_hwnd(101);
    assert!(!gate.has_hwnd());
    assert!(!gate.notify(|h| {
        posted.push(h);
        true
    }));
    assert_eq!(posted, vec![101, 101]);
    assert!(gate.is_pending());
    assert!(gate.attach_hwnd(202, |h| {
        posted.push(h);
        true
    }));
    assert_eq!(posted, vec![101, 101, 202]);

    // Failed post keeps pending=true until next attach succeeds.
    assert!(!gate.notify(|_| false));
    assert!(gate.is_pending());
    assert!(gate.attach_hwnd(303, |h| {
        posted.push(h);
        true
    }));
    assert_eq!(posted, vec![101, 101, 202, 303]);

    // Deactivate clears handle and pending and suppresses all future posts until activate().
    gate.deactivate();
    assert!(!gate.has_hwnd());
    assert!(!gate.is_pending());
    assert!(!gate.notify(|h| {
        posted.push(h);
        true
    }));
    assert!(!gate.attach_hwnd(404, |h| {
        posted.push(h);
        true
    }));
    assert_eq!(posted, vec![101, 101, 202, 303]);

    // Reactivate allows posting again.
    gate.activate();
    assert!(!gate.attach_hwnd(505, |h| {
        posted.push(h);
        true
    }));
    assert!(gate.notify(|h| {
        posted.push(h);
        true
    }));
    assert_eq!(posted, vec![101, 101, 202, 303, 505]);
}

#[test]
fn probe_failed_retry_schedules_50_200_800_ms_then_stops_and_resets_on_answer_or_focus() {
    assert_eq!(PROBE_FAILED_RETRY_DELAYS_MS, [50, 200, 800]);
    let mut retry = ProbeFailedRetry::default();

    // 1. Three bounded retries on context 1: 50, 200, 800 ms, then None.
    assert_eq!(retry.on_probe_result(Some(1), true), Some(50));
    assert!(retry.is_armed());
    // Duplicate ProbeFailed while armed must not double-arm or advance attempts.
    assert_eq!(retry.on_probe_result(Some(1), true), None);
    assert!(retry.on_timer_fired(Some(1)));
    assert!(!retry.is_armed());

    assert_eq!(retry.on_probe_result(Some(1), true), Some(200));
    assert!(retry.on_timer_fired(Some(1)));

    assert_eq!(retry.on_probe_result(Some(1), true), Some(800));
    assert!(retry.on_timer_fired(Some(1)));

    // Exhausted after 3 attempts: no 4th timer.
    assert_eq!(retry.on_probe_result(Some(1), true), None);
    assert!(!retry.is_armed());

    // 2. Arm failure rolls back the attempt slot cleanly.
    let mut arm_fail = ProbeFailedRetry::default();
    assert_eq!(arm_fail.on_probe_result(Some(10), true), Some(50));
    arm_fail.on_arm_failed();
    assert!(!arm_fail.is_armed());
    assert_eq!(arm_fail.on_probe_result(Some(10), true), Some(50));

    // 3. Stale timer firing after focus moved to another context is rejected.
    assert!(!arm_fail.on_timer_fired(Some(20)));

    // 4. New context gets a fresh 50/200/800 budget.
    assert_eq!(retry.on_probe_result(Some(2), true), Some(50));
    // Resolving (probe_failed == false) clears and disarms.
    assert_eq!(retry.on_probe_result(Some(2), false), None);
    assert!(!retry.is_armed());
    // Returning to context 2 later after focus change / clear gets fresh 50 ms.
    retry.clear();
    assert_eq!(retry.on_probe_result(Some(2), true), Some(50));
}

#[test]
fn physical_chord_latch_requires_key_and_modifiers_and_repeat_swallow_is_scoped_to_ai_and_voice() {
    let ctrl_lalt_a = PreservedKeySpec {
        vk: b'A' as u32,
        tf_mods: TF_MOD_CONTROL | TF_MOD_LALT,
        keysym: b'a' as u32,
        rime_mods: MOD_CONTROL | MOD_ALT,
    };
    let ctrl_ralt_a = PreservedKeySpec {
        vk: b'A' as u32,
        tf_mods: TF_MOD_CONTROL | TF_MOD_RALT,
        keysym: b'a' as u32,
        rime_mods: MOD_CONTROL | MOD_ALT,
    };
    let ctrl_shift_lalt_p = PreservedKeySpec {
        vk: b'P' as u32,
        tf_mods: TF_MOD_CONTROL | TF_MOD_SHIFT | TF_MOD_LALT,
        keysym: b'p' as u32,
        rime_mods: MOD_CONTROL | MOD_SHIFT | MOD_ALT,
    };

    const VK_SHIFT: u32 = 0x10;
    const VK_CONTROL: u32 = 0x11;
    const VK_LMENU: u32 = 0xA4;
    const VK_RMENU: u32 = 0xA5;

    // Plain 'A' held without Ctrl+Alt must NEVER latch.
    assert!(!preserved_spec_physically_down(ctrl_lalt_a, |vk| vk == b'A' as u32));
    // Ctrl+A without Alt must NEVER latch.
    assert!(!preserved_spec_physically_down(ctrl_lalt_a, |vk| {
        vk == b'A' as u32 || vk == VK_CONTROL
    }));
    // Ctrl+LAlt without 'A' must NEVER latch.
    assert!(!preserved_spec_physically_down(ctrl_lalt_a, |vk| {
        vk == VK_CONTROL || vk == VK_LMENU
    }));
    // Ctrl+LAlt+A latches LAlt spec, not RAlt spec.
    let lalt_down = |vk: u32| vk == b'A' as u32 || vk == VK_CONTROL || vk == VK_LMENU;
    assert!(preserved_spec_physically_down(ctrl_lalt_a, lalt_down));
    assert!(!preserved_spec_physically_down(ctrl_ralt_a, lalt_down));
    // Ctrl+RAlt+A latches RAlt spec, not LAlt spec.
    let ralt_down = |vk: u32| vk == b'A' as u32 || vk == VK_CONTROL || vk == VK_RMENU;
    assert!(!preserved_spec_physically_down(ctrl_lalt_a, ralt_down));
    assert!(preserved_spec_physically_down(ctrl_ralt_a, ralt_down));
    // Shift-required chord requires Shift too.
    assert!(!preserved_spec_physically_down(ctrl_shift_lalt_p, |vk| {
        vk == b'P' as u32 || vk == VK_CONTROL || vk == VK_LMENU
    }));
    assert!(preserved_spec_physically_down(ctrl_shift_lalt_p, |vk| {
        vk == b'P' as u32 || vk == VK_CONTROL || vk == VK_SHIFT || vk == VK_LMENU
    }));
    assert_eq!(
        find_physically_down_preserved_spec(&[ctrl_ralt_a, ctrl_lalt_a], lalt_down),
        Some(ctrl_lalt_a)
    );

    // lParam bit 30 repeat swallow applies ONLY to matched AI and voice shortcuts.
    assert!(!should_swallow_shortcut_repeat(false, true, false));
    assert!(!should_swallow_shortcut_repeat(false, false, true));
    assert!(should_swallow_shortcut_repeat(true, true, false));
    assert!(should_swallow_shortcut_repeat(true, false, true));
    // Schema paging and ordinary host keys keep repeating.
    assert!(!should_swallow_shortcut_repeat(true, false, false));
}
