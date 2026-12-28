use crate::ai_actions::{launch_ai_action, read_active_ai_menu_labels};
use keytao_core::ai_shortcuts::AiShortcutAction;
use ksni::{MenuItem, Tray};
use std::process::Command;

pub struct KeytaoTray {
    menu_labels: [String; 3],
}

impl KeytaoTray {
    fn load() -> Self {
        Self {
            menu_labels: Self::read_labels(),
        }
    }

    fn read_labels() -> [String; 3] {
        let root = keytao_core::default_user_data_dir();
        read_active_ai_menu_labels(root.as_deref())
    }

    fn reload_shortcuts(&mut self) {
        self.menu_labels = Self::read_labels();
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
        vec![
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
        ]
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
