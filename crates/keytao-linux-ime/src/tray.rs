use crate::ai_actions::{
    launch_ai_action, read_active_ai_menu_labels, read_active_voice_menu_label,
};
use keytao_core::ai_shortcuts::AiShortcutAction;
use ksni::{MenuItem, Tray};
use std::path::{Path, PathBuf};
use std::process::Command;

pub struct KeytaoTray {
    user_data_dir: Option<PathBuf>,
    menu_labels: [String; 3],
    voice_label: Option<String>,
}

impl KeytaoTray {
    fn load() -> Self {
        Self::load_from(keytao_core::default_user_data_dir())
    }

    fn load_from(user_data_dir: Option<PathBuf>) -> Self {
        let (menu_labels, voice_label) =
            Self::read_labels_from(user_data_dir.as_deref(), crate::voice::global().is_available());
        Self {
            user_data_dir,
            menu_labels,
            voice_label,
        }
    }

    fn read_labels_from(root: Option<&Path>, voice_available: bool) -> ([String; 3], Option<String>) {
        (
            read_active_ai_menu_labels(root),
            read_active_voice_menu_label(root, voice_available),
        )
    }

    fn reload_shortcuts(&mut self) {
        let (menu_labels, voice_label) = Self::read_labels_from(
            self.user_data_dir.as_deref(),
            crate::voice::global().is_available(),
        );
        self.menu_labels = menu_labels;
        self.voice_label = voice_label;
    }
}

impl Tray for KeytaoTray {
    fn icon_name(&self) -> String {
        "keytao-app".into()
    }

    fn title(&self) -> String {
        "KeyTao IME".into()
    }

    fn menu(&self) -> Vec<MenuItem<Self>> {
        let [assistant_label, translate_label, polish_label] = self.menu_labels.clone();
        let mut items = vec![
            MenuItem::Standard(ksni::menu::StandardItem {
                label: assistant_label,
                activate: Box::new(|_| launch_ai_action(AiShortcutAction::Assistant)),
                ..Default::default()
            }),
            MenuItem::Standard(ksni::menu::StandardItem {
                label: translate_label,
                activate: Box::new(|_| launch_ai_action(AiShortcutAction::LiveTranslate)),
                ..Default::default()
            }),
            MenuItem::Standard(ksni::menu::StandardItem {
                label: polish_label,
                activate: Box::new(|_| launch_ai_action(AiShortcutAction::LivePolish)),
                ..Default::default()
            }),
        ];
        if let Some(voice_label) = self.voice_label.clone() {
            items.push(MenuItem::Standard(ksni::menu::StandardItem {
                label: voice_label,
                activate: Box::new(|_| crate::reload_bus::request_voice_toggle()),
                ..Default::default()
            }));
        }
        items.extend([
            MenuItem::Separator,
            MenuItem::Standard(ksni::menu::StandardItem {
                label: "打开 KeyTao".into(),
                icon_data: include_bytes!("../icons/settings.png").to_vec(),
                activate: Box::new(|_| {
                    // Spawn the keytao-app UI
                    Command::new("keytao-app").spawn().ok();
                }),
                ..Default::default()
            }),
            MenuItem::Separator,
            MenuItem::Standard(ksni::menu::StandardItem {
                label: "退出".into(),
                icon_data: include_bytes!("../icons/logout.png").to_vec(),
                activate: Box::new(|_| {
                    std::process::exit(0);
                }),
                ..Default::default()
            }),
        ]);
        items
    }
}

pub fn spawn_tray() {
    std::thread::spawn(|| {
        let service = ksni::TrayService::new(KeytaoTray::load());
        let handle = service.handle();
        service.spawn();
        let Some(reload) = crate::reload_bus::subscribe() else {
            return;
        };
        let mut pfd = libc::pollfd {
            fd: reload.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        loop {
            let ready = unsafe { libc::poll(&mut pfd, 1, -1) };
            if ready < 0 {
                if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                break;
            }
            if reload.take() {
                handle.update(|tray| tray.reload_shortcuts());
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn menu_summary(items: &[MenuItem<KeytaoTray>]) -> Vec<Option<&str>> {
        items
            .iter()
            .map(|item| match item {
                MenuItem::Standard(standard) => Some(standard.label.as_str()),
                MenuItem::Separator => None,
                _ => Some("<other>"),
            })
            .collect()
    }

    #[test]
    fn tray_menu_places_voice_entry_fourth_above_separator_and_follows_availability() {
        let user_dir = std::env::temp_dir().join(format!(
            "keytao-tray-user-dir-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&user_dir);
        std::fs::create_dir_all(&user_dir).unwrap();

        let helper = keytao_voice::HelperSpec {
            program: std::path::PathBuf::from("/usr/bin/true"),
            args: Vec::new(),
            mic: true,
        };
        let guard = crate::voice::install_test_global_voice(None, None);

        let mut tray = KeytaoTray::load_from(Some(user_dir.clone()));
        let without_voice = tray.menu();
        assert_eq!(
            menu_summary(&without_voice),
            vec![
                Some("AI 润色与翻译 (Ctrl+Alt+A)"),
                Some("边输边译 (Ctrl+Alt+Y)"),
                Some("边输边润色 (Ctrl+Alt+P)"),
                None,
                Some("打开 KeyTao"),
                None,
                Some("退出"),
            ]
        );

        // Voice becomes available at runtime -> reload_shortcuts adds 4th entry with no icon.
        guard.set_resolvers(Some(helper), None);
        tray.reload_shortcuts();
        let with_voice = tray.menu();
        assert_eq!(tray.voice_label.as_deref(), Some("语音输入 (Ctrl+Alt+R)"));
        assert_eq!(
            menu_summary(&with_voice),
            vec![
                Some("AI 润色与翻译 (Ctrl+Alt+A)"),
                Some("边输边译 (Ctrl+Alt+Y)"),
                Some("边输边润色 (Ctrl+Alt+P)"),
                Some("语音输入 (Ctrl+Alt+R)"),
                None,
                Some("打开 KeyTao"),
                None,
                Some("退出"),
            ]
        );
        match &with_voice[3] {
            MenuItem::Standard(standard) => {
                assert!(standard.icon_data.is_empty());
                assert!(standard.icon_name.is_empty());
            }
            _ => panic!("expected StandardItem at index 3"),
        }

        // Custom shortcut in isolated temp dir updates on reload_shortcuts.
        std::fs::write(
            user_dir.join(keytao_core::english_mode::SETTINGS_FILE),
            r#"{"voiceHotkey":"Control+Shift+v"}"#,
        )
        .unwrap();
        tray.reload_shortcuts();
        assert_eq!(tray.voice_label.as_deref(), Some("语音输入 (Ctrl+Shift+V)"));

        // Clicking the 4th entry wakes the inotify watcher and publishes a single-claim request.
        let runtime_dir = std::env::temp_dir().join(format!(
            "keytao-tray-voice-click-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&runtime_dir);
        std::fs::create_dir_all(&runtime_dir).unwrap();
        let _rt_guard = crate::reload_bus::install_test_voice_menu_runtime_dir(runtime_dir.clone());
        let (mut watcher, existing) = crate::reload_bus::VoiceSignalWatcher::new();
        assert!(!existing);
        if let MenuItem::Standard(standard) = with_voice.into_iter().nth(3).unwrap() {
            (standard.activate)(&mut tray);
        }
        assert!(
            watcher.handle_revents(libc::POLLIN),
            "clicking voice menu entry must wake inotify watcher"
        );
        assert!(crate::reload_bus::claim_voice_toggle_request().is_some());
        assert!(crate::reload_bus::claim_voice_toggle_request().is_none());

        // Voice disappears again -> reload_shortcuts removes the 4th entry.
        guard.set_resolvers(None, None);
        tray.reload_shortcuts();
        assert!(tray.voice_label.is_none());
        assert_eq!(tray.menu().len(), 7);

        let _ = std::fs::remove_dir_all(&runtime_dir);
        let _ = std::fs::remove_dir_all(&user_dir);
    }
}
