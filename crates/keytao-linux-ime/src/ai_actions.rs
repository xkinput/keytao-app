//! Shared Linux AI and voice shortcut menu labels, launcher command, and
//! physical-key swallowed release tracker.

use keytao_core::{
    ai_shortcuts::{
        read_active_menu_labels, read_active_voice_menu_label as read_core_voice_menu_label,
        AiShortcutAction, AiShortcutPlatform, AiShortcuts,
    },
    SchemaShortcut,
};
use std::path::Path;

pub(crate) use crate::ai_key_tracker::{LinuxPhysicalKey, SwallowedAiKeys};

pub(crate) fn ai_action_command(action: AiShortcutAction) -> (&'static str, &'static str) {
    ("keytao-app", action.uri())
}

pub(crate) fn ai_menu_labels(shortcuts: &AiShortcuts) -> [String; 3] {
    ai_menu_labels_with_blocked(shortcuts, &[])
}

pub(crate) fn ai_menu_labels_with_blocked(
    shortcuts: &AiShortcuts,
    blocked: &[SchemaShortcut],
) -> [String; 3] {
    [
        shortcuts.menu_label_with_blocked(AiShortcutAction::Assistant, blocked),
        shortcuts.menu_label_with_blocked(AiShortcutAction::LiveTranslate, blocked),
        shortcuts.menu_label_with_blocked(AiShortcutAction::LivePolish, blocked),
    ]
}

pub(crate) fn read_active_ai_menu_labels(root: Option<&Path>) -> [String; 3] {
    match root {
        Some(root) => read_active_menu_labels(root, AiShortcutPlatform::Linux),
        None => ai_menu_labels(&AiShortcuts::for_platform(AiShortcutPlatform::Linux)),
    }
}

pub(crate) fn read_active_voice_menu_label(
    root: Option<&Path>,
    voice_available: bool,
) -> Option<String> {
    if !voice_available {
        return None;
    }
    Some(match root {
        Some(root) => read_core_voice_menu_label(root, AiShortcutPlatform::Linux),
        None => AiShortcuts::for_platform(AiShortcutPlatform::Linux).voice_menu_label(),
    })
}

#[cfg(target_os = "linux")]
pub(crate) fn launch_ai_action(action: AiShortcutAction) {
    let (program, uri) = ai_action_command(action);
    match std::process::Command::new(program).arg(uri).spawn() {
        Ok(mut child) => {
            std::thread::spawn(move || {
                let _ = child.wait();
            });
        }
        Err(error) => tracing::warn!(%error, uri, "could not launch AI action"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use keytao_core::{
        ai_shortcuts::{AiShortcut, AiShortcutPlatform},
        switcher_model::SwitcherHotkey,
    };

    fn voice_menu_entry_label(
        shortcuts: &AiShortcuts,
        blocked: &[SchemaShortcut],
        voice_available: bool,
    ) -> Option<String> {
        voice_available.then(|| shortcuts.voice_menu_label_with_blocked(blocked))
    }

    #[test]
    fn linux_tray_menu_labels_show_defaults_custom_disabled_and_drop_blocked() {
        let defaults = AiShortcuts::for_platform(AiShortcutPlatform::Linux);
        assert_eq!(
            ai_menu_labels(&defaults),
            [
                "AI 润色与翻译 (Ctrl+Alt+A)",
                "边输边译 (Ctrl+Alt+Y)",
                "边输边润色 (Ctrl+Alt+P)",
            ]
        );
        assert_eq!(
            voice_menu_entry_label(&defaults, &[], true).as_deref(),
            Some("语音输入 (Ctrl+Alt+R)")
        );
        assert_eq!(voice_menu_entry_label(&defaults, &[], false), None);

        let mut custom = AiShortcuts::for_platform(AiShortcutPlatform::Linux);
        custom.set(
            AiShortcutAction::Assistant,
            AiShortcut::parse("Control+Shift+k").unwrap(),
        );
        custom.set(AiShortcutAction::LiveTranslate, AiShortcut::Disabled);
        custom.voice = AiShortcut::parse_voice("Control+Shift+v").unwrap();
        assert_eq!(
            ai_menu_labels(&custom),
            [
                "AI 润色与翻译 (Ctrl+Shift+K)",
                "边输边译",
                "边输边润色 (Ctrl+Alt+P)",
            ]
        );
        assert_eq!(
            voice_menu_entry_label(&custom, &[], true).as_deref(),
            Some("语音输入 (Ctrl+Shift+V)")
        );

        let mut disabled_voice = AiShortcuts::for_platform(AiShortcutPlatform::Linux);
        disabled_voice.voice = AiShortcut::Disabled;
        assert_eq!(
            voice_menu_entry_label(&disabled_voice, &[], true).as_deref(),
            Some("语音输入")
        );

        // Switcher hotkey blocks colliding default Assistant / voice in the tray menu.
        let blocked_assistant = SwitcherHotkey::parse("Control+Alt+a")
            .unwrap()
            .effective_hotkeys(&[]);
        assert_eq!(
            ai_menu_labels_with_blocked(&defaults, &blocked_assistant),
            [
                "AI 润色与翻译",
                "边输边译 (Ctrl+Alt+Y)",
                "边输边润色 (Ctrl+Alt+P)",
            ]
        );
        let blocked_voice = SwitcherHotkey::parse("Control+Alt+r")
            .unwrap()
            .effective_hotkeys(&[]);
        assert_eq!(
            voice_menu_entry_label(&defaults, &blocked_voice, true).as_deref(),
            Some("语音输入")
        );

        // Colliding custom AI shortcut also drops the voice shortcut text while keeping the entry.
        let mut ai_takes_voice = AiShortcuts::for_platform(AiShortcutPlatform::Linux);
        ai_takes_voice.set(
            AiShortcutAction::LivePolish,
            AiShortcut::parse("Control+Alt+r").unwrap(),
        );
        assert_eq!(
            voice_menu_entry_label(&ai_takes_voice, &[], true).as_deref(),
            Some("语音输入")
        );
    }

    #[test]
    fn read_active_voice_menu_label_reads_settings_and_omits_when_unavailable() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-linux-voice-label-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        assert_eq!(
            read_active_voice_menu_label(Some(&dir), true).as_deref(),
            Some("语音输入 (Ctrl+Alt+R)")
        );
        assert_eq!(read_active_voice_menu_label(Some(&dir), false), None);

        std::fs::write(
            dir.join(keytao_core::english_mode::SETTINGS_FILE),
            r#"{"voiceHotkey":"Control+Shift+v"}"#,
        )
        .unwrap();
        assert_eq!(
            read_active_voice_menu_label(Some(&dir), true).as_deref(),
            Some("语音输入 (Ctrl+Shift+V)")
        );

        std::fs::write(
            dir.join(keytao_core::english_mode::SETTINGS_FILE),
            r#"{"voiceHotkey":"disabled"}"#,
        )
        .unwrap();
        assert_eq!(
            read_active_voice_menu_label(Some(&dir), true).as_deref(),
            Some("语音输入")
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn linux_ai_action_commands_match_tray_uris() {
        assert_eq!(
            ai_action_command(AiShortcutAction::Assistant),
            ("keytao-app", "keytao://ime/ai-assistant")
        );
        assert_eq!(
            ai_action_command(AiShortcutAction::LiveTranslate),
            ("keytao-app", "keytao://ime/ai-assistant?mode=translate&live=1")
        );
        assert_eq!(
            ai_action_command(AiShortcutAction::LivePolish),
            ("keytao-app", "keytao://ime/ai-assistant?mode=polish&live=1")
        );
    }
}
