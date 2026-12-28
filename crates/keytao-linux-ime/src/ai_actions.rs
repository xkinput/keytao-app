//! Shared Linux AI shortcut menu labels, launcher command, and physical-key
//! swallowed release tracker.

use keytao_core::{
    ai_shortcuts::{
        read_active_menu_labels, AiShortcutAction, AiShortcutPlatform, AiShortcuts,
    },
    SchemaShortcut,
};
use std::{path::Path, sync::Mutex};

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

/// Physical key identity on Linux frontends (evdev/X11/IBus hardware keycode).
///
/// Matching uses `keycode` whenever non-zero so releasing Shift first (e.g.
/// `~` -> `` ` ``) or switching XKB layout mid-press still matches the same key.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct LinuxPhysicalKey {
    pub keycode: u32,
    pub fallback_sym: u32,
}

impl LinuxPhysicalKey {
    pub fn new(keycode: u32, fallback_sym: u32) -> Self {
        Self {
            keycode,
            fallback_sym,
        }
    }

    fn normalize_fallback(sym: u32) -> u32 {
        let normalized = SchemaShortcut::normalize_ai_key(sym);
        if normalized == 0x7e {
            0x60
        } else {
            normalized
        }
    }

    fn matches(self, other: Self) -> bool {
        if self.keycode != 0 && other.keycode != 0 {
            self.keycode == other.keycode
        } else {
            Self::normalize_fallback(self.fallback_sym)
                == Self::normalize_fallback(other.fallback_sym)
        }
    }
}

#[derive(Default)]
struct SwallowedAiKeysState {
    swallowed: Vec<LinuxPhysicalKey>,
    /// `(keycode, x11_time)` of the last swallowed X11 key release so X11's
    /// synthetic `(KeyRelease(k, t), KeyPress(k, t))` auto-repeat pair is
    /// recognized from the server's timestamp rather than from stale records.
    last_x11_release: Option<(u32, u32)>,
}

/// Single tracker shared across all Linux frontends (IBus, GNOME IBus,
/// Wayland, KDE Wayland, and X11 XIM).
#[derive(Default)]
pub(crate) struct SwallowedAiKeys(Mutex<SwallowedAiKeysState>);

impl SwallowedAiKeys {
    pub fn clear(&self) {
        let mut state = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.swallowed.clear();
        state.last_x11_release = None;
    }

    /// Notify the tracker of a key press. Returns `true` only when the display
    /// server signaled a synthetic repeat (X11 identical release/press timestamp);
    /// every real press clears any stale record for this physical key.
    pub fn on_press(&self, key: LinuxPhysicalKey, x11_time: Option<u32>) -> bool {
        let mut state = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(ts) = x11_time {
            if key.keycode != 0 && state.last_x11_release == Some((key.keycode, ts)) {
                state.last_x11_release = None;
                return true;
            }
        }
        state.last_x11_release = None;
        state.swallowed.retain(|existing| !existing.matches(key));
        false
    }

    /// Record a physical key whose press was swallowed by an AI shortcut.
    pub fn record_swallowed(&self, key: LinuxPhysicalKey) {
        let mut state = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !state.swallowed.iter().any(|existing| existing.matches(key)) {
            state.swallowed.push(key);
        }
    }

    /// Consume and report whether a key release matches a previously swallowed
    /// AI shortcut press.
    pub fn take_release(&self, key: LinuxPhysicalKey, x11_time: Option<u32>) -> bool {
        let mut state = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(index) = state
            .swallowed
            .iter()
            .position(|existing| existing.matches(key))
        {
            state.swallowed.swap_remove(index);
            state.last_x11_release =
                x11_time.and_then(|ts| (key.keycode != 0).then_some((key.keycode, ts)));
            true
        } else {
            state.last_x11_release = None;
            false
        }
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

    #[test]
    fn physical_keycode_swallows_shifted_grave_release_after_shift_up_and_handles_lost_release() {
        let tracker = SwallowedAiKeys::default();
        // Control+Shift+grave arrives as '~' (0x7e) on press, '`' (0x60) after Shift is released first.
        let press = LinuxPhysicalKey::new(49, 0x7e);
        assert!(!tracker.on_press(press, None));
        tracker.record_swallowed(press);

        let release_after_shift_up = LinuxPhysicalKey::new(49, 0x60);
        assert!(tracker.take_release(release_after_shift_up, None));
        assert!(!tracker.take_release(release_after_shift_up, None));

        // Lost release: a new real press clears the stale record and is never ignored,
        // and a normal key's release is never swallowed.
        tracker.record_swallowed(LinuxPhysicalKey::new(38, b'a' as u32));
        assert!(!tracker.on_press(LinuxPhysicalKey::new(38, b'a' as u32), None));
        assert!(!tracker.take_release(LinuxPhysicalKey::new(38, b'a' as u32), None));

        // Focus/reset clears every record.
        tracker.record_swallowed(LinuxPhysicalKey::new(38, b'a' as u32));
        tracker.clear();
        assert!(!tracker.take_release(LinuxPhysicalKey::new(38, b'a' as u32), None));
    }

    #[test]
    fn x11_same_timestamp_release_press_pair_is_recognized_as_repeat() {
        let tracker = SwallowedAiKeys::default();
        let key = LinuxPhysicalKey::new(38, b'a' as u32);
        assert!(!tracker.on_press(key, Some(1000)));
        tracker.record_swallowed(key);

        // X11 synthetic auto-repeat: KeyRelease(t=1500) + KeyPress(t=1500).
        assert!(tracker.take_release(key, Some(1500)));
        assert!(tracker.on_press(key, Some(1500)));
        tracker.record_swallowed(key);

        // Real release at t=1700, followed by a real new press at t=2000 (different time).
        assert!(tracker.take_release(key, Some(1700)));
        assert!(!tracker.on_press(key, Some(2000)));
    }
}
