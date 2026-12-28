//! Desktop AI shortcut matching, persistence, conflicts, and session policy.
#[path = "support/smoke_fixture.rs"]
mod smoke_fixture;

use keytao_core::{
    ImeRuntime, InputContextPolicy, RIME_MOD_ALT, RIME_MOD_CONTROL, RIME_MOD_LOCK, RIME_MOD_SHIFT,
    RIME_MOD_SUPER, RIME_RELEASE_MASK, RIME_REPEAT_MASK,
    ai_shortcuts::{
        AiShortcut, AiShortcutAction, AiShortcutPlatform, AiShortcuts, read_active_menu_labels,
        read_ai_shortcuts_for_platform, write_ai_shortcut,
    },
    english_mode::{EnglishMode, EnglishSwitchKey, write_english_mode, write_english_switch_key},
    key_policy,
    switcher_model::{SwitcherHotkey, write_switcher_hotkey},
};
use std::{path::Path, sync::Mutex};

// librime uses process-global state; serialize runtime tests so plain `cargo test` passes in parallel.
static RIME_TEST_LOCK: Mutex<()> = Mutex::new(());

fn lock_rime() -> std::sync::MutexGuard<'static, ()> {
    RIME_TEST_LOCK
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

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
    let _guard = lock_rime();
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
    let _guard = lock_rime();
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

    // 2. Host-marked key repeat is swallowed but starts nothing more.
    let repeat = session
        .process_key_result(u32::from(b'a'), ctrl_alt | RIME_REPEAT_MASK)
        .unwrap();
    assert!(repeat.accepted);
    assert_eq!(repeat.state.ai_action, None);
    assert!(key_policy::is_configured_ai_shortcut(
        u32::from(b'a'),
        ctrl_alt | RIME_REPEAT_MASK,
        &repeat.state
    ));

    // 3. A fresh press (even if a previous release was lost) is never ignored.
    let fresh_after_lost_release = session
        .process_key_result(u32::from(b'a'), ctrl_alt)
        .unwrap();
    assert!(fresh_after_lost_release.accepted);
    assert_eq!(
        fresh_after_lost_release.state.ai_action,
        Some(AiShortcutAction::Assistant)
    );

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
    let _guard = lock_rime();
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
fn finding1_menu_labels_drop_blocked_and_hand_edited_duplicate_shortcuts() {
    let _guard = lock_rime();
    let dir = smoke_fixture::scratch_dir("ai-shortcuts-finding1");
    write_fixture_dir(&dir);

    // 1. Hand-edited duplicate: LiveTranslate takes Control+Alt+a, overriding Assistant's default.
    std::fs::write(
        dir.join("keytao-ime.json"),
        r#"{"aiLiveTranslateHotkey": "Control+Alt+a"}"#,
    )
    .unwrap();
    assert_eq!(
        read_active_menu_labels(&dir, AiShortcutPlatform::Windows),
        [
            "AI 润色与翻译",
            "边输边译 (Ctrl+Alt+A)",
            "边输边润色 (Ctrl+Alt+P)",
        ]
    );

    // 2. Custom switcherHotkey or englishSwitchKey blocks the colliding AI menu label.
    std::fs::write(
        dir.join("keytao-ime.json"),
        r#"{"switcherHotkey": "Control+Alt+a", "englishSwitchKey": "Control+Alt+p"}"#,
    )
    .unwrap();
    assert_eq!(
        read_active_menu_labels(&dir, AiShortcutPlatform::Windows),
        [
            "AI 润色与翻译",
            "边输边译 (Ctrl+Alt+T)",
            "边输边润色",
        ]
    );

    // 3. Schema switcher/hotkeys and schema key_binder ascii_mode toggle block both menu and runtime.
    std::fs::remove_file(dir.join("keytao-ime.json")).unwrap();
    std::fs::write(
        dir.join("default.yaml"),
        "config_version: '1'\nschema_list:\n  - schema: keytao\nascii_composer:\n  good_old_caps_lock: false\n  switch_key:\n    Shift_L: commit_code\nswitcher:\n  hotkeys:\n    - Control+Alt+t\nkey_binder:\n  bindings:\n    - { when: always, accept: Control+Alt+a, toggle: ascii_mode }\n",
    )
    .unwrap();
    assert_eq!(
        read_active_menu_labels(&dir, AiShortcutPlatform::Windows),
        [
            "AI 润色与翻译",
            "边输边译",
            "边输边润色 (Ctrl+Alt+P)",
        ]
    );
    let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned())
        .with_ime_host()
        .with_ai_shortcut_platform(AiShortcutPlatform::Windows);
    runtime.init().unwrap();
    let session = runtime.create_session().unwrap();
    let state = session.state();
    assert_eq!(state.ai_bindings.len(), 1);
    assert_eq!(state.ai_bindings[0].action, AiShortcutAction::LivePolish);
    let hit_a = session
        .process_key_result(u32::from(b'a'), RIME_MOD_CONTROL | RIME_MOD_ALT)
        .unwrap();
    assert_eq!(
        hit_a.state.ai_action, None,
        "schema-defined English toggle chord must block default AI shortcut"
    );
    let hit_t = session
        .process_key_result(u32::from(b't'), RIME_MOD_CONTROL | RIME_MOD_ALT)
        .unwrap();
    assert_eq!(hit_t.state.ai_action, None);
    let hit_p = session
        .process_key_result(u32::from(b'p'), RIME_MOD_CONTROL | RIME_MOD_ALT)
        .unwrap();
    assert_eq!(hit_p.state.ai_action, Some(AiShortcutAction::LivePolish));
    drop(session);
    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn finding5_shift_bearing_ai_shortcuts_do_not_trigger_solo_shift_switch() {
    let _guard = lock_rime();
    let dir = smoke_fixture::scratch_dir("ai-shortcuts-finding5");
    write_fixture_dir(&dir);
    write_ai_shortcut(
        &dir,
        AiShortcutPlatform::Linux,
        AiShortcutAction::Assistant,
        &AiShortcut::parse("Shift+F8").unwrap(),
    )
    .unwrap();
    write_ai_shortcut(
        &dir,
        AiShortcutPlatform::Linux,
        AiShortcutAction::LiveTranslate,
        &AiShortcut::parse("Shift+space").unwrap(),
    )
    .unwrap();
    write_ai_shortcut(
        &dir,
        AiShortcutPlatform::Linux,
        AiShortcutAction::LivePolish,
        &AiShortcut::parse("Control+Shift+k").unwrap(),
    )
    .unwrap();

    // Check both normal schema and chord_composer schema.
    for chord_schema in [false, true] {
        if chord_schema {
            let chord_yaml = include_str!("fixtures/caps_lock/keytao.schema.yaml")
                .replace(
                    "    - speller\n",
                    "    - chord_composer\n    - speller\n",
                )
                + "\nchord_composer:\n  alphabet: abcdefghijklmnopqrstuvwxyz\n  algebra:\n    - xform/^([a-z]+)$/$1/\n";
            std::fs::write(dir.join("keytao.schema.yaml"), chord_yaml).unwrap();
        }
        let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned())
            .with_ime_host()
            .with_ai_shortcut_platform(AiShortcutPlatform::Linux);
        runtime.init().unwrap();
        let session = runtime.create_session().unwrap();

        if chord_schema {
            // Press and release chord keys to produce active preedit.
            session.process_key_result(u32::from(b'f'), 0).unwrap();
            session
                .process_key_result(u32::from(b'f'), RIME_RELEASE_MASK)
                .unwrap();
        } else {
            for ch in b"fjv" {
                session.process_key_result(u32::from(*ch), 0).unwrap();
            }
        }
        let expected_preedit = session.state().preedit.clone();
        assert!(!expected_preedit.is_empty(), "chord_schema={chord_schema}");
        assert!(!session.state().ascii_mode);

        // 1. Shift+F8
        let _ = session.process_key_result(0xffe1, 0).unwrap();
        let ai = session.process_key_result(0xffc5, RIME_MOD_SHIFT).unwrap();
        assert_eq!(ai.state.ai_action, Some(AiShortcutAction::Assistant));
        assert_eq!(ai.state.preedit, expected_preedit);
        let shift_up = session
            .process_key_result(0xffe1, RIME_RELEASE_MASK)
            .unwrap();
        assert_eq!(shift_up.state.committed, None, "Shift+F8 chord={chord_schema}");
        assert_eq!(shift_up.state.preedit, expected_preedit);
        assert!(!shift_up.state.ascii_mode);

        // 2. Shift+space
        let _ = session.process_key_result(0xffe1, 0).unwrap();
        let ai = session
            .process_key_result(key_policy::XK_SPACE, RIME_MOD_SHIFT)
            .unwrap();
        assert_eq!(ai.state.ai_action, Some(AiShortcutAction::LiveTranslate));
        let shift_up = session
            .process_key_result(0xffe1, RIME_RELEASE_MASK)
            .unwrap();
        assert_eq!(shift_up.state.committed, None, "Shift+space chord={chord_schema}");
        assert_eq!(shift_up.state.preedit, expected_preedit);
        assert!(!shift_up.state.ascii_mode);

        // 3. Control+Shift+k with Shift_L first, then Control_L
        let _ = session.process_key_result(0xffe1, 0).unwrap();
        let _ = session.process_key_result(0xffe3, RIME_MOD_SHIFT).unwrap();
        let ai = session
            .process_key_result(u32::from(b'K'), RIME_MOD_CONTROL | RIME_MOD_SHIFT)
            .unwrap();
        assert_eq!(ai.state.ai_action, Some(AiShortcutAction::LivePolish));
        let shift_up = session
            .process_key_result(0xffe1, RIME_MOD_CONTROL | RIME_RELEASE_MASK)
            .unwrap();
        let ctrl_up = session
            .process_key_result(0xffe3, RIME_RELEASE_MASK)
            .unwrap();
        assert_eq!(shift_up.state.committed, None);
        assert_eq!(ctrl_up.state.committed, None);
        assert_eq!(ctrl_up.state.preedit, expected_preedit);
        assert!(!ctrl_up.state.ascii_mode);

        // 4. Control+Shift+k with Control_L first, then Shift_L
        let _ = session.process_key_result(0xffe3, 0).unwrap();
        let _ = session.process_key_result(0xffe1, RIME_MOD_CONTROL).unwrap();
        let ai = session
            .process_key_result(u32::from(b'K'), RIME_MOD_CONTROL | RIME_MOD_SHIFT)
            .unwrap();
        assert_eq!(ai.state.ai_action, Some(AiShortcutAction::LivePolish));
        let ctrl_up = session
            .process_key_result(0xffe3, RIME_MOD_SHIFT | RIME_RELEASE_MASK)
            .unwrap();
        let shift_up = session
            .process_key_result(0xffe1, RIME_RELEASE_MASK)
            .unwrap();
        assert_eq!(ctrl_up.state.committed, None);
        assert_eq!(shift_up.state.committed, None);
        assert_eq!(shift_up.state.preedit, expected_preedit);
        assert!(!shift_up.state.ascii_mode);

        drop(session);
        runtime.shutdown().unwrap();
    }
    std::fs::remove_dir_all(dir).unwrap();
}

#[cfg(unix)]
#[test]
fn finding7_keytao_ime_json_writers_replace_file_atomically() {
    use std::os::unix::fs::MetadataExt;

    let dir = smoke_fixture::scratch_dir("ai-shortcuts-finding7");
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("keytao-ime.json");
    std::fs::write(&path, r#"{"unrelated": 1}"#).unwrap();

    let before_ino = std::fs::metadata(&path).unwrap().ino();
    write_ai_shortcut(
        &dir,
        AiShortcutPlatform::Windows,
        AiShortcutAction::Assistant,
        &AiShortcut::Disabled,
    )
    .unwrap();
    let after_ai_ino = std::fs::metadata(&path).unwrap().ino();
    assert_ne!(
        before_ino, after_ai_ino,
        "write_ai_shortcut must atomically rename a temp file (new inode)"
    );

    write_switcher_hotkey(&dir, &SwitcherHotkey::Disabled).unwrap();
    let after_switcher_ino = std::fs::metadata(&path).unwrap().ino();
    assert_ne!(
        after_ai_ino, after_switcher_ino,
        "write_switcher_hotkey must atomically rename a temp file"
    );

    write_english_switch_key(&dir, &EnglishSwitchKey::parse("Control+Alt+e").unwrap()).unwrap();
    let after_switch_ino = std::fs::metadata(&path).unwrap().ino();
    assert_ne!(
        after_switcher_ino, after_switch_ino,
        "write_english_switch_key must atomically rename a temp file"
    );

    write_english_mode(&dir, EnglishMode::Ascii).unwrap();
    let after_mode_ino = std::fs::metadata(&path).unwrap().ino();
    assert_ne!(
        after_switch_ino, after_mode_ino,
        "write_english_mode must atomically rename a temp file"
    );

    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn macos_defaults_changed_disabled_conflicts_and_core_passthrough() {
    use keytao_core::ai_shortcuts::resolve_ai_shortcuts_for_root;

    let _guard = lock_rime();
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
