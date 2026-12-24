use ksni::{MenuItem, Tray};
use std::process::Command;

pub struct KeytaoTray;

impl Tray for KeytaoTray {
    fn icon_name(&self) -> String {
        "keytao-app".into()
    }

    fn title(&self) -> String {
        "KeyTao IME".into()
    }

    fn menu(&self) -> Vec<MenuItem<Self>> {
        vec![
            MenuItem::Standard(ksni::menu::StandardItem {
                label: "AI 润色与翻译".into(),
                activate: Box::new(|_| {
                    Command::new("keytao-app")
                        .arg("keytao://ime/ai-assistant")
                        .spawn()
                        .ok();
                }),
                ..Default::default()
            }),
            MenuItem::Standard(ksni::menu::StandardItem {
                label: "边输边译".into(),
                activate: Box::new(|_| {
                    Command::new("keytao-app")
                        .arg("keytao://ime/ai-assistant?mode=translate&live=1")
                        .spawn()
                        .ok();
                }),
                ..Default::default()
            }),
            MenuItem::Standard(ksni::menu::StandardItem {
                label: "边输边润色".into(),
                activate: Box::new(|_| {
                    Command::new("keytao-app")
                        .arg("keytao://ime/ai-assistant?mode=polish&live=1")
                        .spawn()
                        .ok();
                }),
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
        let service = ksni::TrayService::new(KeytaoTray);
        service.spawn();
    });
}
