use crate::ai_actions::{
    launch_ai_action, read_active_ai_menu_labels, read_active_voice_menu_label,
};
use keytao_core::ai_shortcuts::AiShortcutAction;
use ksni::{MenuItem, Tray, TrayMethods};
use std::path::PathBuf;
use std::process::Command;

pub struct KeytaoTray {
    user_data_dir: Option<PathBuf>,
    menu_labels: [String; 3],
    voice_label: Option<String>,
}

impl KeytaoTray {
    fn load_from(user_data_dir: Option<PathBuf>) -> Self {
        let mut tray = Self {
            user_data_dir,
            menu_labels: Default::default(),
            voice_label: None,
        };
        tray.reload_shortcuts();
        tray
    }

    fn reload_shortcuts(&mut self) {
        let root = self.user_data_dir.as_deref();
        self.menu_labels = read_active_ai_menu_labels(root);
        self.voice_label =
            read_active_voice_menu_label(root, crate::voice::global().is_available());
    }
}

impl Tray for KeytaoTray {
    fn id(&self) -> String {
        "keytao-ime".into()
    }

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
    let _ = std::thread::Builder::new()
        .name("tray".into())
        .spawn(|| {
            let Ok(rt) = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            else {
                tracing::warn!("tray: failed to build tokio runtime");
                return;
            };
            rt.block_on(async {
                // Subscribe before the first read, or a change in between is lost.
                let mut reload = crate::reload_bus::subscribe_async();
                let tray = KeytaoTray::load_from(keytao_core::default_user_data_dir());
                // Match ksni 0.2: keep running if org.kde.StatusNotifierWatcher
                // starts after the IME daemon at login, and re-register if it restarts.
                let handle = match tray.assume_sni_available(true).spawn().await {
                    Ok(handle) => handle,
                    Err(error) => {
                        tracing::debug!("tray: StatusNotifierItem unavailable: {error}");
                        return;
                    }
                };
                while reload.changed().await.is_ok() {
                    handle.update(|tray| tray.reload_shortcuts()).await;
                }
            });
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

    #[tokio::test]
    async fn tray_registers_when_watcher_appears_late_and_restarts() {
        use std::process::Stdio;
        use std::time::Duration;
        use tokio::io::{AsyncBufReadExt, BufReader};

        struct EnvRestore {
            prev: Option<std::ffi::OsString>,
        }
        impl Drop for EnvRestore {
            fn drop(&mut self) {
                match &self.prev {
                    Some(val) => std::env::set_var("DBUS_SESSION_BUS_ADDRESS", val),
                    None => std::env::remove_var("DBUS_SESSION_BUS_ADDRESS"),
                }
            }
        }

        struct MockWatcher {
            tx: tokio::sync::mpsc::UnboundedSender<String>,
        }

        #[zbus::interface(name = "org.kde.StatusNotifierWatcher")]
        impl MockWatcher {
            fn register_status_notifier_item(&self, service: &str) {
                let _ = self.tx.send(service.to_owned());
            }

            #[zbus(property)]
            fn is_status_notifier_host_registered(&self) -> bool {
                true
            }
        }

        let mut daemon = tokio::process::Command::new("dbus-daemon")
            .args(["--session", "--nofork", "--print-address=1"])
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .expect("start isolated D-Bus daemon");
        let mut address = String::new();
        tokio::time::timeout(
            Duration::from_secs(5),
            BufReader::new(daemon.stdout.take().unwrap()).read_line(&mut address),
        )
        .await
        .expect("D-Bus daemon start timeout")
        .unwrap();
        let address = address.trim().to_owned();
        let _env = EnvRestore {
            prev: std::env::var_os("DBUS_SESSION_BUS_ADDRESS"),
        };
        std::env::set_var("DBUS_SESSION_BUS_ADDRESS", &address);

        // Spawn the tray BEFORE org.kde.StatusNotifierWatcher exists on the bus.
        let tray = KeytaoTray::load_from(None);
        let handle = tray
            .assume_sni_available(true)
            .spawn()
            .await
            .expect("assume_sni_available(true) must stay alive without a watcher");

        // Watcher appears 2 seconds later (panel starting after IME daemon at login).
        tokio::time::sleep(Duration::from_secs(2)).await;
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let watcher1 = zbus::connection::Builder::address(address.as_str())
            .unwrap()
            .name("org.kde.StatusNotifierWatcher")
            .unwrap()
            .serve_at("/StatusNotifierWatcher", MockWatcher { tx: tx.clone() })
            .unwrap()
            .build()
            .await
            .expect("start first mock StatusNotifierWatcher");

        let first = tokio::time::timeout(Duration::from_secs(3), rx.recv())
            .await
            .expect("tray must register when watcher appears late")
            .expect("registration channel open");
        assert!(
            first.starts_with("org.kde.StatusNotifierItem-"),
            "unexpected service name: {first}"
        );

        // Close the watcher (panel crash/restart) and bring a new one up.
        watcher1.close().await.expect("close first mock StatusNotifierWatcher");
        tokio::time::sleep(Duration::from_millis(50)).await;
        let _watcher2 = zbus::connection::Builder::address(address.as_str())
            .unwrap()
            .name("org.kde.StatusNotifierWatcher")
            .unwrap()
            .serve_at("/StatusNotifierWatcher", MockWatcher { tx })
            .unwrap()
            .build()
            .await
            .expect("start restarted mock StatusNotifierWatcher");

        let second = tokio::time::timeout(Duration::from_secs(3), rx.recv())
            .await
            .expect("tray must re-register when watcher restarts")
            .expect("registration channel open");
        assert_eq!(second, first);

        handle.shutdown().await;
    }
}
