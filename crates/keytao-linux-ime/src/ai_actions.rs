//! Shared Linux AI shortcut menu labels, launcher command, and physical-key
//! swallowed release tracker.

use keytao_core::{
    ai_shortcuts::{
        read_active_menu_labels, AiShortcutAction, AiShortcutPlatform, AiShortcuts,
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

        let mut custom = AiShortcuts::for_platform(AiShortcutPlatform::Linux);
        custom.set(
            AiShortcutAction::Assistant,
            AiShortcut::parse("Control+Shift+k").unwrap(),
        );
        custom.set(AiShortcutAction::LiveTranslate, AiShortcut::Disabled);
        assert_eq!(
            ai_menu_labels(&custom),
            [
                "AI 润色与翻译 (Ctrl+Shift+K)",
                "边输边译",
                "边输边润色 (Ctrl+Alt+P)",
            ]
        );

        // Switcher hotkey blocks colliding default Assistant in the tray menu.
        let blocked = SwitcherHotkey::parse("Control+Alt+a")
            .unwrap()
            .effective_hotkeys(&[]);
        assert_eq!(
            ai_menu_labels_with_blocked(&defaults, &blocked),
            [
                "AI 润色与翻译",
                "边输边译 (Ctrl+Alt+Y)",
                "边输边润色 (Ctrl+Alt+P)",
            ]
        );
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
