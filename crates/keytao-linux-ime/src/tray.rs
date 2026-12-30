use crate::ai_actions::{
    launch_ai_action, read_active_ai_menu_labels, read_active_voice_menu_label,
};
use keytao_core::ai_shortcuts::AiShortcutAction;
use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Command;
use std::sync::{Arc, Mutex};
use zbus::export::futures_util::StreamExt;
use zbus::fdo::DBusProxy;
use zbus::interface;
use zbus::zvariant::{OwnedObjectPath, OwnedValue, Value};
use zbus::{Connection, SignalContext};

pub struct StandardItem {
    pub label: String,
    pub icon_name: String,
    pub icon_data: Vec<u8>,
    pub activate: Box<dyn Fn(&mut KeytaoTray) + Send + Sync>,
}

impl Default for StandardItem {
    fn default() -> Self {
        Self {
            label: String::new(),
            icon_name: String::new(),
            icon_data: Vec::new(),
            activate: Box::new(|_| {}),
        }
    }
}

pub enum MenuItem {
    Standard(StandardItem),
    Separator,
}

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

    fn icon_name(&self) -> &'static str {
        "keytao-app"
    }

    fn title(&self) -> &'static str {
        "KeyTao IME"
    }

    fn menu(&self) -> Vec<MenuItem> {
        let [assistant_label, translate_label, polish_label] = self.menu_labels.clone();
        let mut items = vec![
            MenuItem::Standard(StandardItem {
                label: assistant_label,
                activate: Box::new(|_| launch_ai_action(AiShortcutAction::Assistant)),
                ..Default::default()
            }),
            MenuItem::Standard(StandardItem {
                label: translate_label,
                activate: Box::new(|_| launch_ai_action(AiShortcutAction::LiveTranslate)),
                ..Default::default()
            }),
            MenuItem::Standard(StandardItem {
                label: polish_label,
                activate: Box::new(|_| launch_ai_action(AiShortcutAction::LivePolish)),
                ..Default::default()
            }),
        ];
        if let Some(voice_label) = self.voice_label.clone() {
            items.push(MenuItem::Standard(StandardItem {
                label: voice_label,
                activate: Box::new(|_| crate::reload_bus::request_voice_toggle()),
                ..Default::default()
            }));
        }
        items.extend([
            MenuItem::Separator,
            MenuItem::Standard(StandardItem {
                label: "打开 KeyTao".into(),
                icon_data: include_bytes!("../icons/settings.png").to_vec(),
                activate: Box::new(|_| {
                    // Spawn the keytao-app UI
                    Command::new("keytao-app").spawn().ok();
                }),
                ..Default::default()
            }),
            MenuItem::Separator,
            MenuItem::Standard(StandardItem {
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

struct TrayState {
    tray: KeytaoTray,
    items: Vec<MenuItem>,
    revision: u32,
}

impl TrayState {
    fn new(tray: KeytaoTray) -> Self {
        let items = tray.menu();
        Self {
            tray,
            items,
            revision: 1,
        }
    }

    fn reload(&mut self) -> u32 {
        self.tray.reload_shortcuts();
        self.items = self.tray.menu();
        self.revision = self.revision.wrapping_add(1).max(1);
        self.revision
    }

    fn item_properties(&self, id: i32) -> HashMap<String, OwnedValue> {
        let mut props = HashMap::new();
        if id == 0 {
            if let Ok(v) = OwnedValue::try_from(Value::from("submenu")) {
                props.insert("children-display".to_owned(), v);
            }
            return props;
        }
        let Some(item) = id.checked_sub(1).and_then(|idx| self.items.get(idx as usize)) else {
            return props;
        };
        match item {
            MenuItem::Separator => {
                if let Ok(v) = OwnedValue::try_from(Value::from("separator")) {
                    props.insert("type".to_owned(), v);
                }
                props.insert("visible".to_owned(), OwnedValue::from(true));
            }
            MenuItem::Standard(std_item) => {
                if let Ok(v) = OwnedValue::try_from(Value::from(std_item.label.as_str())) {
                    props.insert("label".to_owned(), v);
                }
                props.insert("visible".to_owned(), OwnedValue::from(true));
                props.insert("enabled".to_owned(), OwnedValue::from(true));
                if !std_item.icon_name.is_empty() {
                    if let Ok(v) = OwnedValue::try_from(Value::from(std_item.icon_name.as_str())) {
                        props.insert("icon-name".to_owned(), v);
                    }
                }
                if !std_item.icon_data.is_empty() {
                    if let Ok(v) = OwnedValue::try_from(Value::from(std_item.icon_data.clone())) {
                        props.insert("icon-data".to_owned(), v);
                    }
                }
            }
        }
        props
    }
}

type LayoutItem = (i32, HashMap<String, OwnedValue>, Vec<OwnedValue>);
type ToolTip = (String, Vec<(i32, i32, Vec<u8>)>, String, String);

struct StatusNotifierItem {
    state: Arc<Mutex<TrayState>>,
}

#[interface(name = "org.kde.StatusNotifierItem")]
impl StatusNotifierItem {
    #[zbus(property)]
    fn category(&self) -> &'static str {
        "ApplicationStatus"
    }

    #[zbus(property)]
    fn id(&self) -> &'static str {
        "keytao-ime"
    }

    #[zbus(property)]
    fn title(&self) -> &'static str {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .tray
            .title()
    }

    #[zbus(property)]
    fn status(&self) -> &'static str {
        "Active"
    }

    #[zbus(property)]
    fn window_id(&self) -> u32 {
        0
    }

    #[zbus(property)]
    fn icon_name(&self) -> &'static str {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .tray
            .icon_name()
    }

    #[zbus(property)]
    fn icon_pixmap(&self) -> Vec<(i32, i32, Vec<u8>)> {
        Vec::new()
    }

    #[zbus(property)]
    fn overlay_icon_name(&self) -> &'static str {
        ""
    }

    #[zbus(property)]
    fn overlay_icon_pixmap(&self) -> Vec<(i32, i32, Vec<u8>)> {
        Vec::new()
    }

    #[zbus(property)]
    fn attention_icon_name(&self) -> &'static str {
        ""
    }

    #[zbus(property)]
    fn attention_icon_pixmap(&self) -> Vec<(i32, i32, Vec<u8>)> {
        Vec::new()
    }

    #[zbus(property)]
    fn attention_movie_name(&self) -> &'static str {
        ""
    }

    #[zbus(property)]
    fn tool_tip(&self) -> ToolTip {
        (String::new(), Vec::new(), "KeyTao IME".to_owned(), String::new())
    }

    #[zbus(property)]
    fn item_is_menu(&self) -> bool {
        false
    }

    #[zbus(property)]
    fn menu(&self) -> OwnedObjectPath {
        OwnedObjectPath::try_from("/MenuBar").expect("valid /MenuBar object path")
    }

    fn context_menu(&self, _x: i32, _y: i32) {}
    fn activate(&self, _x: i32, _y: i32) {}
    fn secondary_activate(&self, _x: i32, _y: i32) {}
    fn scroll(&self, _delta: i32, _orientation: &str) {}

    #[zbus(signal)]
    async fn new_title(ctxt: &SignalContext<'_>) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn new_icon(ctxt: &SignalContext<'_>) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn new_attention_icon(ctxt: &SignalContext<'_>) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn new_overlay_icon(ctxt: &SignalContext<'_>) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn new_tool_tip(ctxt: &SignalContext<'_>) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn new_status(ctxt: &SignalContext<'_>, status: &str) -> zbus::Result<()>;
}

struct DBusMenu {
    state: Arc<Mutex<TrayState>>,
}

#[interface(name = "com.canonical.dbusmenu")]
impl DBusMenu {
    #[zbus(property)]
    fn version(&self) -> u32 {
        3
    }

    #[zbus(property)]
    fn text_direction(&self) -> &'static str {
        "ltr"
    }

    #[zbus(property)]
    fn status(&self) -> &'static str {
        "normal"
    }

    #[zbus(property)]
    fn icon_theme_path(&self) -> Vec<String> {
        Vec::new()
    }

    fn get_layout(
        &self,
        parent_id: i32,
        recursion_depth: i32,
        _property_names: Vec<String>,
    ) -> (u32, LayoutItem) {
        let state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let props = state.item_properties(parent_id);
        let children = if parent_id == 0 && recursion_depth != 0 {
            (1..=state.items.len() as i32)
                .filter_map(|id| {
                    let child: LayoutItem = (id, state.item_properties(id), Vec::new());
                    OwnedValue::try_from(Value::from(child)).ok()
                })
                .collect()
        } else {
            Vec::new()
        };
        (state.revision, (parent_id, props, children))
    }

    fn get_group_properties(
        &self,
        ids: Vec<i32>,
        _property_names: Vec<String>,
    ) -> Vec<(i32, HashMap<String, OwnedValue>)> {
        let state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let list: Vec<i32> = if ids.is_empty() {
            (0..=state.items.len() as i32).collect()
        } else {
            ids
        };
        list.into_iter()
            .map(|id| (id, state.item_properties(id)))
            .collect()
    }

    fn get_property(&self, id: i32, name: &str) -> zbus::fdo::Result<OwnedValue> {
        let state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state
            .item_properties(id)
            .remove(name)
            .ok_or_else(|| zbus::fdo::Error::InvalidArgs(format!("missing property {name}")))
    }

    fn event(&self, id: i32, event_id: &str, _data: OwnedValue, _timestamp: u32) {
        if event_id != "clicked" || id <= 0 {
            return;
        }
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let idx = (id - 1) as usize;
        if let Some(MenuItem::Standard(item)) = state.items.get(idx) {
            // Take the action closure indirectly via a raw pointer to avoid
            // double-borrowing `state`; `items` is never mutated during activate.
            let activate: *const (dyn Fn(&mut KeytaoTray) + Send + Sync) = &*item.activate;
            // SAFETY: `state.items` is not mutated while the callback runs.
            unsafe { (*activate)(&mut state.tray) };
        }
    }

    fn event_group(&self, events: Vec<(i32, String, OwnedValue, u32)>) -> Vec<i32> {
        for (id, event_id, data, timestamp) in events {
            self.event(id, &event_id, data, timestamp);
        }
        Vec::new()
    }

    fn about_to_show(&self, _id: i32) -> bool {
        false
    }

    fn about_to_show_group(&self, _ids: Vec<i32>) -> (Vec<i32>, Vec<i32>) {
        (Vec::new(), Vec::new())
    }

    #[zbus(signal)]
    async fn layout_updated(
        ctxt: &SignalContext<'_>,
        revision: u32,
        parent: i32,
    ) -> zbus::Result<()>;
}

async fn register_status_notifier_item(conn: &Connection, service_name: &str) {
    let _ = conn
        .call_method(
            Some("org.kde.StatusNotifierWatcher"),
            "/StatusNotifierWatcher",
            Some("org.kde.StatusNotifierWatcher"),
            "RegisterStatusNotifierItem",
            &(service_name,),
        )
        .await;
}

/// Event-driven StatusNotifierItem + com.canonical.dbusmenu service over zbus.
/// Replaces ksni's 50 ms polling loop (`PIECE = 50ms`) so idle wake-ups are 0/s.
async fn run_tray_service() {
    let Ok(conn) = Connection::session().await else {
        tracing::debug!("tray: session D-Bus unavailable; skipping system tray");
        return;
    };
    let state = Arc::new(Mutex::new(TrayState::new(KeytaoTray::load_from(
        keytao_core::default_user_data_dir(),
    ))));
    if conn
        .object_server()
        .at(
            "/StatusNotifierItem",
            StatusNotifierItem {
                state: Arc::clone(&state),
            },
        )
        .await
        .is_err()
        || conn
            .object_server()
            .at(
                "/MenuBar",
                DBusMenu {
                    state: Arc::clone(&state),
                },
            )
            .await
            .is_err()
    {
        tracing::warn!("tray: failed to export StatusNotifierItem/DBusMenu interfaces");
        return;
    }

    let service_name = format!("org.kde.StatusNotifierItem-{}-1", std::process::id());
    if let Err(error) = conn.request_name(service_name.as_str()).await {
        tracing::warn!("tray: failed to acquire D-Bus name {service_name}: {error}");
        return;
    }
    register_status_notifier_item(&conn, &service_name).await;

    let mut name_changes = match DBusProxy::new(&conn).await {
        Ok(dbus) => dbus.receive_name_owner_changed().await.ok(),
        Err(_) => None,
    };
    let mut reload = crate::reload_bus::subscribe_async();
    let menu_iface = conn.object_server().interface::<_, DBusMenu>("/MenuBar").await.ok();

    loop {
        tokio::select! {
            change = async {
                match name_changes.as_mut() {
                    Some(stream) => stream.next().await,
                    None => std::future::pending().await,
                }
            } => {
                let Some(change) = change else {
                    name_changes = None;
                    continue;
                };
                if let Ok(args) = change.args() {
                    if args.name().as_str() == "org.kde.StatusNotifierWatcher"
                        && args.new_owner().is_some()
                    {
                        register_status_notifier_item(&conn, &service_name).await;
                    }
                }
            }
            changed = reload.changed() => {
                if changed.is_err() {
                    break;
                }
                let revision = state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .reload();
                if let Some(iface) = &menu_iface {
                    let _ = DBusMenu::layout_updated(iface.signal_context(), revision, 0).await;
                }
            }
        }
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
                tracing::warn!("tray: failed to build single-threaded tokio runtime");
                return;
            };
            rt.block_on(run_tray_service());
        });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn menu_summary(items: &[MenuItem]) -> Vec<Option<&str>> {
        items
            .iter()
            .map(|item| match item {
                MenuItem::Standard(standard) => Some(standard.label.as_str()),
                MenuItem::Separator => None,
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
            MenuItem::Separator => panic!("expected StandardItem at index 3"),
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
