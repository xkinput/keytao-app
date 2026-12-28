//! Desktop AI shortcut matching, persistence, conflicts, and session policy.
#[path = "support/smoke_fixture.rs"]
mod smoke_fixture;

use keytao_core::{
    ImeRuntime, InputContextPolicy, RIME_MOD_ALT, RIME_MOD_CONTROL, RIME_MOD_LOCK, RIME_MOD_SHIFT,
    RIME_MOD_SUPER, RIME_RELEASE_MASK,
    ai_shortcuts::{
        AiShortcut, AiShortcutAction, AiShortcutPlatform, AiShortcuts, read_ai_shortcuts_for_platform,
        write_ai_shortcut,
    },
    english_mode::{EnglishMode, EnglishSwitchKey, write_english_mode, write_english_switch_key},
    key_policy,
    switcher_model::{SwitcherHotkey, write_switcher_hotkey},
};
use std::path::Path;

fn write_fixture_dir(dir: &Path) {
    std::fs::create_dir_all(dir.join("lua")).unwrap();
    for (name, contents) in [
        (
            "keytao.schema.yaml",
            include_str!("fixtures/caps_lock/keytao.schema.yaml"),
        ),
        (
            "keytao.extended.dict.yaml",
            include_str!("fixtures/caps_lock/keytao.extended.dict.yaml"),
        ),
        (
            "lua/for_topup.lua",
            include_str!("fixtures/caps_lock/for_topup.lua"),
        ),
        ("rime.lua", "topup_processor = require('for_topup')\n"),
        (
            "default.yaml",
            "config_version: '1'\nschema_list:\n  - schema: keytao\n  - schema: easy_en\nascii_composer:\n  good_old_caps_lock: false\n  switch_key:\n    Shift_L: commit_code\n",
        ),
        (
            "default.custom.yaml",
            "patch:\n  schema_list:\n    - schema: keytao\n    - schema: easy_en\n",
        ),
    ] {
        std::fs::write(dir.join(name), contents).unwrap();
    }
    std::fs::write(
        dir.join("easy_en.schema.yaml"),
        include_str!("fixtures/caps_lock/keytao.schema.yaml")
            .replace("schema_id: keytao", "schema_id: easy_en")
            .replace("name: KeyTao", "name: Easy English"),
    )
    .unwrap();
}

#[test]
fn windows_and_linux_defaults_match_and_only_three_ctrl_alt_letters_are_swallowed() {
    let dir = smoke_fixture::scratch_dir("ai-shortcuts-defaults");
    write_fixture_dir(&dir);

    for (platform, expected_letters) in [
        (
            AiShortcutPlatform::Windows,
            [
                (b'a', AiShortcutAction::Assistant),
                (b't', AiShortcutAction::LiveTranslate),
                (b'p', AiShortcutAction::LivePolish),
            ],
        ),
        (
            AiShortcutPlatform::Linux,
            [
                (b'a', AiShortcutAction::Assistant),
                (b'y', AiShortcutAction::LiveTranslate),
                (b'p', AiShortcutAction::LivePolish),
            ],
        ),
    ] {
        let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned())
            .with_ime_host()
            .with_ai_shortcut_platform(platform);
        runtime.init().unwrap();
        let session = runtime.create_session().unwrap();
        let ctrl_alt = RIME_MOD_CONTROL | RIME_MOD_ALT;

        // Exhaustive table of all 26 Ctrl+Alt+letters: only the 3 defaults are taken.
        for letter in b'a'..=b'z' {
            let expected = expected_letters
                .iter()
                .find_map(|&(k, action)| (k == letter).then_some(action));
            let result = session.process_key_result(u32::from(letter), ctrl_alt).unwrap();
            assert_eq!(
                result.state.ai_action, expected,
                "platform={platform:?}, letter={}",
                letter as char
            );
            assert_eq!(
                result.accepted,
                expected.is_some(),
                "platform={platform:?}, letter={}",
                letter as char
            );
            if expected.is_some() {
                // Release of a swallowed key is consumed and does not reach the host.
                let release = session
                    .process_key_result(u32::from(letter), RIME_RELEASE_MASK)
                    .unwrap();
                assert!(release.accepted);
                assert_eq!(release.state.ai_action, None);
            }
        }

        // Extra modifiers or missing modifiers must never be swallowed.
        for mods in [
            RIME_MOD_CONTROL,
            RIME_MOD_ALT,
            ctrl_alt | RIME_MOD_SHIFT,
            ctrl_alt | RIME_MOD_SUPER,
            ctrl_alt | (1 << 7), // X11 Mod5 (AltGr)
        ] {
            let result = session.process_key_result(u32::from(b'a'), mods).unwrap();
            assert!(!result.accepted, "platform={platform:?}, mods={mods:#x}");
            assert_eq!(result.state.ai_action, None);
        }

        drop(session);
        runtime.shutdown().unwrap();
    }

    // Unsupported platform (macOS/mobile) swallows nothing in core.
    let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned())
        .with_ime_host()
        .with_ai_shortcut_platform(AiShortcutPlatform::Unsupported);
    runtime.init().unwrap();
    let session = runtime.create_session().unwrap();
    for letter in *b"atyp" {
        let result = session
            .process_key_result(u32::from(letter), RIME_MOD_CONTROL | RIME_MOD_ALT)
            .unwrap();
        assert!(!result.accepted);
        assert_eq!(result.state.ai_action, None);
    }
    drop(session);
    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn caps_lock_repeat_release_english_mode_composition_and_password_rules_hold() {
    let dir = smoke_fixture::scratch_dir("ai-shortcuts-rules");
    write_fixture_dir(&dir);
    write_english_mode(&dir, EnglishMode::Ascii).unwrap();

    let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned())
        .with_ime_host()
        .with_ai_shortcut_platform(AiShortcutPlatform::Windows);
    runtime.init().unwrap();
    let session = runtime.create_session().unwrap();
    let ctrl_alt = RIME_MOD_CONTROL | RIME_MOD_ALT;

    // 1. CapsLock + uppercase keysym matches Ctrl+Alt+A.
    let caps_press = session
        .process_key_result(u32::from(b'A'), ctrl_alt | RIME_MOD_LOCK)
        .unwrap();
    assert!(caps_press.accepted);
    assert_eq!(caps_press.state.ai_action, Some(AiShortcutAction::Assistant));

    // 2. Key repeat while held is swallowed but starts nothing more.
    let repeat = session
        .process_key_result(u32::from(b'a'), ctrl_alt)
        .unwrap();
    assert!(repeat.accepted);
    assert_eq!(repeat.state.ai_action, None);

    // 3. Release (even after modifiers were released and case changed) is swallowed.
    let release = session
        .process_key_result(u32::from(b'a'), RIME_RELEASE_MASK)
        .unwrap();
    assert!(release.accepted);
    assert_eq!(release.state.ai_action, None);

    // Next release for an unswallowed key is not swallowed.
    assert!(!session.take_swallowed_ai_key_release(u32::from(b'a')));

    // 4. Works with active composition and preserves composition untouched.
    for ch in b"fjv" {
        session.process_key_result(u32::from(*ch), 0).unwrap();
    }
    assert_eq!(session.state().preedit, "fjv");
    let during_comp = session
        .process_key_result(u32::from(b't'), ctrl_alt)
        .unwrap();
    assert!(during_comp.accepted);
    assert_eq!(
        during_comp.state.ai_action,
        Some(AiShortcutAction::LiveTranslate)
    );
    assert_eq!(during_comp.state.preedit, "fjv");
    assert_eq!(session.state().preedit, "fjv");
    let release_t = session
        .process_key_result(u32::from(b't'), ctrl_alt | RIME_RELEASE_MASK)
        .unwrap();
    assert!(release_t.accepted);
    session.clear_composition();

    // 5. Works in English (ASCII) mode and English dictionary schema mode.
    session.set_english_mode(true).unwrap();
    assert!(session.state().ascii_mode);
    let in_english = session
        .process_key_result(u32::from(b'p'), ctrl_alt)
        .unwrap();
    assert!(in_english.accepted);
    assert_eq!(in_english.state.ai_action, Some(AiShortcutAction::LivePolish));
    assert!(in_english.state.ascii_mode);
    assert!(session.take_swallowed_ai_key_release(u32::from(b'p')));
    session.set_english_mode(false).unwrap();

    session.select_schema("easy_en").unwrap();
    assert!(session.state().is_english_mode());
    let in_en_schema = session
        .process_key_result(u32::from(b'a'), ctrl_alt)
        .unwrap();
    assert!(in_en_schema.accepted);
    assert_eq!(
        in_en_schema.state.ai_action,
        Some(AiShortcutAction::Assistant)
    );
    assert!(session.take_swallowed_ai_key_release(u32::from(b'a')));
    session.select_schema("keytao").unwrap();

    // 6. Never triggers or swallows in password / sensitive fields.
    session.set_input_policy(InputContextPolicy::sensitive());
    let in_password = session
        .process_key_result(u32::from(b'a'), ctrl_alt)
        .unwrap();
    assert!(!in_password.accepted);
    assert_eq!(in_password.state.ai_action, None);

    drop(session);
    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn changed_disabled_conflicts_and_broken_settings_file_work() {
    let dir = smoke_fixture::scratch_dir("ai-shortcuts-settings");
    write_fixture_dir(&dir);

    // Broken JSON falls back to defaults.
    std::fs::write(dir.join("keytao-ime.json"), b"{ not valid json").unwrap();
    let broken = read_ai_shortcuts_for_platform(&dir, AiShortcutPlatform::Windows);
    assert_eq!(broken, AiShortcuts::for_platform(AiShortcutPlatform::Windows));
    let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned())
        .with_ime_host()
        .with_ai_shortcut_platform(AiShortcutPlatform::Windows);
    runtime.init().unwrap();
    let session = runtime.create_session().unwrap();
    let result = session
        .process_key_result(u32::from(b'a'), RIME_MOD_CONTROL | RIME_MOD_ALT)
        .unwrap();
    assert!(result.accepted);
    assert_eq!(result.state.ai_action, Some(AiShortcutAction::Assistant));
    assert!(session.take_swallowed_ai_key_release(u32::from(b'a')));
    drop(session);
    runtime.shutdown().unwrap();

    // Clean settings file, change Assistant to Ctrl+Alt+K, disable LivePolish.
    std::fs::remove_file(dir.join("keytao-ime.json")).unwrap();
    write_ai_shortcut(
        &dir,
        AiShortcutPlatform::Windows,
        AiShortcutAction::Assistant,
        &AiShortcut::parse("Ctrl+Alt+K").unwrap(),
    )
    .unwrap();
    write_ai_shortcut(
        &dir,
        AiShortcutPlatform::Windows,
        AiShortcutAction::LivePolish,
        &AiShortcut::Disabled,
    )
    .unwrap();

    // Conflicts are refused with short Chinese labels.
    let err_same_ai = write_ai_shortcut(
        &dir,
        AiShortcutPlatform::Windows,
        AiShortcutAction::LivePolish,
        &AiShortcut::parse("Control+Alt+k").unwrap(),
    )
    .unwrap_err();
    assert!(err_same_ai.contains("已用于「AI 润色与翻译」"), "{err_same_ai}");

    let err_default_ai = write_ai_shortcut(
        &dir,
        AiShortcutPlatform::Windows,
        AiShortcutAction::LivePolish,
        &AiShortcut::parse("Control+Alt+t").unwrap(),
    )
    .unwrap_err();
    assert!(err_default_ai.contains("已用于「边输边译」"), "{err_default_ai}");

    write_switcher_hotkey(&dir, &SwitcherHotkey::parse("F8").unwrap()).unwrap();
    let err_switcher = write_ai_shortcut(
        &dir,
        AiShortcutPlatform::Windows,
        AiShortcutAction::LivePolish,
        &AiShortcut::parse("F8").unwrap(),
    )
    .unwrap_err();
    assert!(
        err_switcher.contains("已用于「方案选单快捷键」"),
        "{err_switcher}"
    );

    write_english_switch_key(&dir, &EnglishSwitchKey::parse("Control+Alt+e").unwrap()).unwrap();
    let err_english = write_ai_shortcut(
        &dir,
        AiShortcutPlatform::Windows,
        AiShortcutAction::LivePolish,
        &AiShortcut::parse("Control+Alt+e").unwrap(),
    )
    .unwrap_err();
    assert!(err_english.contains("已用于「切换中英键」"), "{err_english}");

    // Verify changed and disabled shortcuts in a live session.
    let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned())
        .with_ime_host()
        .with_ai_shortcut_platform(AiShortcutPlatform::Windows);
    runtime.init().unwrap();
    let session = runtime.create_session().unwrap();
    let ctrl_alt = RIME_MOD_CONTROL | RIME_MOD_ALT;

    // Old default Ctrl+Alt+A is no longer taken.
    let old_a = session.process_key_result(u32::from(b'a'), ctrl_alt).unwrap();
    assert!(!old_a.accepted);
    assert_eq!(old_a.state.ai_action, None);

    // New custom Ctrl+Alt+K opens Assistant.
    let new_k = session.process_key_result(u32::from(b'k'), ctrl_alt).unwrap();
    assert!(new_k.accepted);
    assert_eq!(new_k.state.ai_action, Some(AiShortcutAction::Assistant));
    assert!(session.take_swallowed_ai_key_release(u32::from(b'k')));

    // Disabled Ctrl+Alt+P passes through.
    let disabled_p = session.process_key_result(u32::from(b'p'), ctrl_alt).unwrap();
    assert!(!disabled_p.accepted);
    assert_eq!(disabled_p.state.ai_action, None);

    // Rebinding to a nonstarter (Shift+Space) is not bypassed when composition is empty.
    drop(session);
    runtime.shutdown().unwrap();
    write_ai_shortcut(
        &dir,
        AiShortcutPlatform::Windows,
        AiShortcutAction::LivePolish,
        &AiShortcut::parse("Shift+space").unwrap(),
    )
    .unwrap();
    let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned())
        .with_ime_host()
        .with_ai_shortcut_platform(AiShortcutPlatform::Windows);
    runtime.init().unwrap();
    let session = runtime.create_session().unwrap();
    assert!(!key_policy::should_bypass_empty_composition(
        key_policy::XK_SPACE,
        RIME_MOD_SHIFT,
        &session.state(),
    ));
    let shift_space = session
        .process_key_result(key_policy::XK_SPACE, RIME_MOD_SHIFT)
        .unwrap();
    assert!(shift_space.accepted);
    assert_eq!(
        shift_space.state.ai_action,
        Some(AiShortcutAction::LivePolish)
    );
    drop(session);
    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn macos_defaults_changed_disabled_conflicts_and_core_passthrough() {
    use keytao_core::ai_shortcuts::resolve_ai_shortcuts_for_root;

    let dir = smoke_fixture::scratch_dir("ai-shortcuts-macos");
    write_fixture_dir(&dir);

    // 1. Defaults on macOS are Control+Alt+a / t / p (⌃⌥A / ⌃⌥T / ⌃⌥P).
    let defaults = resolve_ai_shortcuts_for_root(&dir, AiShortcutPlatform::MacOs);
    let assistant = defaults.assistant.as_ref().expect("default assistant");
    let translate = defaults.live_translate.as_ref().expect("default live_translate");
    let polish = defaults.live_polish.as_ref().expect("default live_polish");
    assert!(assistant.is_default);
    assert_eq!(assistant.spec, "Control+Alt+a");
    assert_eq!(assistant.display, "⌃⌥A");
    assert_eq!(assistant.key, u32::from(b'a'));
    assert_eq!(assistant.modifiers, RIME_MOD_CONTROL | RIME_MOD_ALT);
    assert!(translate.is_default);
    assert_eq!(translate.spec, "Control+Alt+t");
    assert_eq!(translate.display, "⌃⌥T");
    assert!(polish.is_default);
    assert_eq!(polish.spec, "Control+Alt+p");
    assert_eq!(polish.display, "⌃⌥P");

    // 2. Changed key and switched-off key persist in keytao-ime.json.
    write_ai_shortcut(
        &dir,
        AiShortcutPlatform::MacOs,
        AiShortcutAction::Assistant,
        &AiShortcut::parse("Ctrl+Shift+K").unwrap(),
    )
    .unwrap();
    write_ai_shortcut(
        &dir,
        AiShortcutPlatform::MacOs,
        AiShortcutAction::LivePolish,
        &AiShortcut::Disabled,
    )
    .unwrap();
    let updated = resolve_ai_shortcuts_for_root(&dir, AiShortcutPlatform::MacOs);
    let custom = updated.assistant.as_ref().expect("custom assistant");
    assert!(!custom.is_default);
    assert_eq!(custom.spec, "Control+Shift+k");
    assert_eq!(custom.display, "⌃⇧K");
    assert_eq!(custom.key, u32::from(b'k'));
    assert_eq!(custom.modifiers, RIME_MOD_CONTROL | RIME_MOD_SHIFT);
    assert!(updated.live_translate.as_ref().is_some_and(|b| b.is_default));
    assert_eq!(updated.live_polish, None);

    // 3. Conflicts on macOS reuse the exact same rules as Windows/Linux.
    let err_same_ai = write_ai_shortcut(
        &dir,
        AiShortcutPlatform::MacOs,
        AiShortcutAction::LivePolish,
        &AiShortcut::parse("Control+Shift+k").unwrap(),
    )
    .unwrap_err();
    assert!(err_same_ai.contains("已用于「AI 润色与翻译」"), "{err_same_ai}");

    let err_default_ai = write_ai_shortcut(
        &dir,
        AiShortcutPlatform::MacOs,
        AiShortcutAction::LivePolish,
        &AiShortcut::parse("Control+Alt+t").unwrap(),
    )
    .unwrap_err();
    assert!(err_default_ai.contains("已用于「边输边译」"), "{err_default_ai}");

    write_switcher_hotkey(&dir, &SwitcherHotkey::parse("F8").unwrap()).unwrap();
    let err_switcher = write_ai_shortcut(
        &dir,
        AiShortcutPlatform::MacOs,
        AiShortcutAction::LivePolish,
        &AiShortcut::parse("F8").unwrap(),
    )
    .unwrap_err();
    assert!(
        err_switcher.contains("已用于「方案选单快捷键」"),
        "{err_switcher}"
    );

    write_english_switch_key(&dir, &EnglishSwitchKey::parse("Control+Alt+e").unwrap()).unwrap();
    let err_english = write_ai_shortcut(
        &dir,
        AiShortcutPlatform::MacOs,
        AiShortcutAction::LivePolish,
        &AiShortcut::parse("Control+Alt+e").unwrap(),
    )
    .unwrap_err();
    assert!(err_english.contains("已用于「切换中英键」"), "{err_english}");

    // If switcherHotkey is manually set to a default AI key, switcher wins.
    write_switcher_hotkey(&dir, &SwitcherHotkey::parse("Control+Alt+t").unwrap()).unwrap();
    let blocked = resolve_ai_shortcuts_for_root(&dir, AiShortcutPlatform::MacOs);
    assert_eq!(blocked.live_translate, None);

    // 4. On macOS, core runtime does NOT swallow AI keys in keys.rs: Swift owns the decision.
    let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned())
        .with_ime_host()
        .with_ai_shortcut_platform(AiShortcutPlatform::MacOs);
    runtime.init().unwrap();
    let session = runtime.create_session().unwrap();
    let res = session
        .process_key_result(u32::from(b'k'), RIME_MOD_CONTROL | RIME_MOD_SHIFT)
        .unwrap();
    assert!(!res.accepted);
    assert_eq!(res.state.ai_action, None);
    drop(session);
    runtime.shutdown().unwrap();

    std::fs::remove_dir_all(dir).unwrap();
}
