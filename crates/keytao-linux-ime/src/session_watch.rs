//! Daemon-wide sleep, screen-lock, and user-session switch watcher for Linux
//! voice dictation (Amendment Rule 10).
//!
//! One listener is started when a dictation begins and torn down as soon as the
//! dictation ends. It connects beside the dictation on its own background
//! thread so a missing bus or service never delays start or raises an error.
//!
//! Watched signals:
//! - System bus (`org.freedesktop.login1`):
//!   - `Manager.PrepareForSleep(true)`
//!   - Current session `Session.Lock`
//!   - Current session `PropertiesChanged`: `LockedHint == true` or `Active == false`
//! - Session bus:
//!   - `org.freedesktop.ScreenSaver.ActiveChanged(true)`
//!   - `org.gnome.ScreenSaver.ActiveChanged(true)`
//!
//! Known limit: X11 lockers that notify neither logind nor any ScreenSaver
//! D-Bus service (e.g. standalone `i3lock` / `slock`) are ended by the helper's
//! silence timeout rather than keyboard-grab tricks.

/// Whether a `org.freedesktop.login1.Manager.PrepareForSleep(going_to_sleep)`
/// signal must cancel dictation.
pub const fn login1_prepare_for_sleep_cancels(going_to_sleep: bool) -> bool {
    going_to_sleep
}

/// Whether `org.freedesktop.login1.Session` property values (`LockedHint`,
/// `Active`) must cancel dictation.
pub const fn login1_session_property_cancels(
    locked_hint: Option<bool>,
    active: Option<bool>,
) -> bool {
    matches!(locked_hint, Some(true)) || matches!(active, Some(false))
}

/// Whether a `ScreenSaver.ActiveChanged(active)` signal must cancel dictation.
pub const fn screensaver_active_changed_cancels(active: bool) -> bool {
    active
}

/// Whether a `org.freedesktop.ScreenSaver` or `org.gnome.ScreenSaver` interface
/// name matches one of the watched session-bus screen saver interfaces.
pub fn is_watched_screensaver_interface(interface: &str) -> bool {
    matches!(
        interface,
        "org.freedesktop.ScreenSaver" | "org.gnome.ScreenSaver"
    )
}

#[cfg(target_os = "linux")]
mod linux {
    use super::{
        is_watched_screensaver_interface, login1_prepare_for_sleep_cancels,
        login1_session_property_cancels, screensaver_active_changed_cancels,
    };
    use std::{
        collections::HashMap,
        sync::{
            atomic::{AtomicU64, Ordering},
            Arc, Mutex,
        },
    };
    use zbus::{
        export::futures_util::StreamExt,
        fdo::DBusProxy,
        message::Type as MessageType,
        zvariant::{OwnedObjectPath, OwnedValue},
        Connection, MatchRule, MessageStream,
    };

    const LOGIN1_BUS: &str = "org.freedesktop.login1";
    const LOGIN1_MANAGER_PATH: &str = "/org/freedesktop/login1";
    const LOGIN1_MANAGER_IFACE: &str = "org.freedesktop.login1.Manager";
    const LOGIN1_SESSION_IFACE: &str = "org.freedesktop.login1.Session";
    const LOGIN1_USER_IFACE: &str = "org.freedesktop.login1.User";
    const DBUS_PROPERTIES_IFACE: &str = "org.freedesktop.DBus.Properties";

    /// Controls the single daemon-wide D-Bus watcher thread.
    /// Starting and stopping are non-blocking and never hold locks across I/O.
    pub struct DbusSessionMonitor {
        generation: Arc<AtomicU64>,
        stop_tx: Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
        on_cancel: Arc<dyn Fn(&'static str) + Send + Sync>,
    }

    impl DbusSessionMonitor {
        pub fn new(on_cancel: impl Fn(&'static str) + Send + Sync + 'static) -> Self {
            Self {
                generation: Arc::new(AtomicU64::new(0)),
                stop_tx: Mutex::new(None),
                on_cancel: Arc::new(on_cancel),
            }
        }

        pub fn start(&self) {
            let mut slot = self
                .stop_tx
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if slot.is_some() {
                return;
            }
            let gen_id = self.generation.fetch_add(1, Ordering::AcqRel) + 1;
            let generation = Arc::clone(&self.generation);
            let on_cancel = Arc::clone(&self.on_cancel);
            let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
            let spawned = std::thread::Builder::new()
                .name("voice-session-watch".into())
                .spawn(move || {
                    let Ok(rt) = tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                    else {
                        tracing::debug!("voice session watch: could not build tokio runtime");
                        return;
                    };
                    rt.block_on(async move {
                        let cancelled = run_watchers(None, None, stop_rx).await;
                        if let Some(reason) = cancelled {
                            if generation.load(Ordering::Acquire) == gen_id {
                                on_cancel(reason);
                            }
                        }
                    });
                });
            match spawned {
                Ok(_) => {
                    *slot = Some(stop_tx);
                }
                Err(error) => {
                    tracing::debug!("voice session watch: failed to spawn thread ({error})");
                }
            }
        }

        pub fn stop(&self) {
            self.generation.fetch_add(1, Ordering::AcqRel);
            let tx = self
                .stop_tx
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            if let Some(tx) = tx {
                let _ = tx.send(());
            }
        }
    }

    impl Drop for DbusSessionMonitor {
        fn drop(&mut self) {
            self.stop();
        }
    }

    /// Run both the system-bus (`login1`) and session-bus (`ScreenSaver`)
    /// watchers concurrently until either produces a cancel reason, `stop_rx`
    /// fires, or both buses are unavailable / disconnect.
    pub(crate) async fn run_watchers(
        system_addr: Option<&str>,
        session_addr: Option<&str>,
        stop_rx: tokio::sync::oneshot::Receiver<()>,
    ) -> Option<&'static str> {
        let mut system_fut = Box::pin(watch_login1(system_addr));
        let mut session_fut = Box::pin(watch_screensavers(session_addr));
        let mut system_done = false;
        let mut session_done = false;
        tokio::pin!(stop_rx);

        loop {
            if system_done && session_done {
                return None;
            }
            tokio::select! {
                _ = &mut stop_rx => return None,
                res = &mut system_fut, if !system_done => {
                    system_done = true;
                    if let Some(reason) = res {
                        return Some(reason);
                    }
                }
                res = &mut session_fut, if !session_done => {
                    session_done = true;
                    if let Some(reason) = res {
                        return Some(reason);
                    }
                }
            }
        }
    }

    async fn connect_bus(addr: Option<&str>, system: bool) -> Option<Connection> {
        let result = match addr {
            Some(address) => match zbus::connection::Builder::address(address) {
                Ok(builder) => builder.build().await,
                Err(error) => {
                    tracing::debug!("voice session watch: invalid bus address ({error})");
                    return None;
                }
            },
            None if system => Connection::system().await,
            None => Connection::session().await,
        };
        match result {
            Ok(conn) => Some(conn),
            Err(error) => {
                tracing::debug!(
                    bus = if system { "system" } else { "session" },
                    "voice session watch: bus unavailable ({error})"
                );
                None
            }
        }
    }

    async fn resolve_login1_session_path(conn: &Connection) -> Option<OwnedObjectPath> {
        // 1. Direct cgroup session of this process.
        let pid = std::process::id();
        if let Ok(reply) = conn
            .call_method(
                Some(LOGIN1_BUS),
                LOGIN1_MANAGER_PATH,
                Some(LOGIN1_MANAGER_IFACE),
                "GetSessionByPID",
                &(pid,),
            )
            .await
        {
            if let Ok(path) = reply.body().deserialize::<OwnedObjectPath>() {
                if path.as_str() != "/" {
                    return Some(path);
                }
            }
        }

        // 2. XDG_SESSION_ID fallback (common under `systemd --user` services).
        if let Ok(session_id) = std::env::var("XDG_SESSION_ID") {
            let session_id = session_id.trim();
            if !session_id.is_empty() {
                if let Ok(reply) = conn
                    .call_method(
                        Some(LOGIN1_BUS),
                        LOGIN1_MANAGER_PATH,
                        Some(LOGIN1_MANAGER_IFACE),
                        "GetSession",
                        &(session_id,),
                    )
                    .await
                {
                    if let Ok(path) = reply.body().deserialize::<OwnedObjectPath>() {
                        if path.as_str() != "/" {
                            return Some(path);
                        }
                    }
                }
            }
        }

        // 3. User's primary graphical display session via Manager.GetUser(uid).
        let uid = unsafe { libc::getuid() };
        if let Ok(user_reply) = conn
            .call_method(
                Some(LOGIN1_BUS),
                LOGIN1_MANAGER_PATH,
                Some(LOGIN1_MANAGER_IFACE),
                "GetUser",
                &(uid,),
            )
            .await
        {
            if let Ok(user_path) = user_reply.body().deserialize::<OwnedObjectPath>() {
                if let Ok(prop_reply) = conn
                    .call_method(
                        Some(LOGIN1_BUS),
                        user_path.as_str(),
                        Some(DBUS_PROPERTIES_IFACE),
                        "Get",
                        &(LOGIN1_USER_IFACE, "Display"),
                    )
                    .await
                {
                    if let Ok(val) = prop_reply.body().deserialize::<OwnedValue>() {
                        if let Ok((_id, path)) = <(String, OwnedObjectPath)>::try_from(val) {
                            if path.as_str() != "/" {
                                return Some(path);
                            }
                        }
                    }
                }
            }
        }

        None
    }

    async fn read_session_bool_property(
        conn: &Connection,
        session_path: &OwnedObjectPath,
        name: &str,
    ) -> Option<bool> {
        let reply = conn
            .call_method(
                Some(LOGIN1_BUS),
                session_path.as_str(),
                Some(DBUS_PROPERTIES_IFACE),
                "Get",
                &(LOGIN1_SESSION_IFACE, name),
            )
            .await
            .ok()?;
        let val = reply.body().deserialize::<OwnedValue>().ok()?;
        bool::try_from(val).ok()
    }

    async fn watch_login1(system_addr: Option<&str>) -> Option<&'static str> {
        let conn = connect_bus(system_addr, true).await?;
        let dbus = DBusProxy::new(&conn).await.ok()?;
        let mut stream = MessageStream::from(&conn);

        if let Ok(rule) = MatchRule::builder()
            .msg_type(MessageType::Signal)
            .interface(LOGIN1_MANAGER_IFACE)
            .and_then(|b| b.member("PrepareForSleep"))
            .map(|b| b.build())
        {
            let _ = dbus.add_match_rule(rule).await;
        }

        let session_path = resolve_login1_session_path(&conn).await;
        if let Some(ref path) = session_path {
            if let Ok(rule) = MatchRule::builder()
                .msg_type(MessageType::Signal)
                .interface(LOGIN1_SESSION_IFACE)
                .and_then(|b| b.member("Lock"))
                .and_then(|b| b.path(path.as_ref()))
                .map(|b| b.build())
            {
                let _ = dbus.add_match_rule(rule).await;
            }
            if let Ok(rule) = MatchRule::builder()
                .msg_type(MessageType::Signal)
                .interface(DBUS_PROPERTIES_IFACE)
                .and_then(|b| b.member("PropertiesChanged"))
                .and_then(|b| b.path(path.as_ref()))
                .map(|b| b.build())
            {
                let _ = dbus.add_match_rule(rule).await;
            }

            // Catch a lock or VT switch that happened while connecting.
            let locked = read_session_bool_property(&conn, path, "LockedHint").await;
            let active = read_session_bool_property(&conn, path, "Active").await;
            if login1_session_property_cancels(locked, active) {
                return Some("login1 session locked or inactive");
            }
        }

        while let Some(item) = stream.next().await {
            let Ok(msg) = item else {
                break;
            };
            let header = msg.header();
            let Some(iface) = header.interface().map(|i| i.as_str()) else {
                continue;
            };
            let Some(member) = header.member().map(|m| m.as_str()) else {
                continue;
            };
            if iface == LOGIN1_MANAGER_IFACE && member == "PrepareForSleep" {
                if msg
                    .body()
                    .deserialize::<bool>()
                    .ok()
                    .is_some_and(login1_prepare_for_sleep_cancels)
                {
                    return Some("login1 PrepareForSleep");
                }
            } else if iface == LOGIN1_SESSION_IFACE && member == "Lock" {
                if session_path
                    .as_ref()
                    .is_some_and(|p| header.path() == Some(p))
                {
                    return Some("login1 Session.Lock");
                }
            } else if iface == DBUS_PROPERTIES_IFACE && member == "PropertiesChanged" {
                let Some(ref path) = session_path else {
                    continue;
                };
                if header.path() != Some(path) {
                    continue;
                }
                let Ok((prop_iface, changed, invalidated)) = msg
                    .body()
                    .deserialize::<(String, HashMap<String, OwnedValue>, Vec<String>)>()
                else {
                    continue;
                };
                if prop_iface != LOGIN1_SESSION_IFACE {
                    continue;
                }
                let mut locked = changed
                    .get("LockedHint")
                    .and_then(|v| bool::try_from(v).ok());
                let mut active = changed.get("Active").and_then(|v| bool::try_from(v).ok());
                if locked.is_none() && invalidated.iter().any(|k| k == "LockedHint") {
                    locked = read_session_bool_property(&conn, path, "LockedHint").await;
                }
                if active.is_none() && invalidated.iter().any(|k| k == "Active") {
                    active = read_session_bool_property(&conn, path, "Active").await;
                }
                if login1_session_property_cancels(locked, active) {
                    return Some("login1 Session property change");
                }
            }
        }
        None
    }

    async fn watch_screensavers(session_addr: Option<&str>) -> Option<&'static str> {
        let conn = connect_bus(session_addr, false).await?;
        let dbus = DBusProxy::new(&conn).await.ok()?;
        let mut stream = MessageStream::from(&conn);

        for iface in ["org.freedesktop.ScreenSaver", "org.gnome.ScreenSaver"] {
            if let Ok(rule) = MatchRule::builder()
                .msg_type(MessageType::Signal)
                .interface(iface)
                .and_then(|b| b.member("ActiveChanged"))
                .map(|b| b.build())
            {
                let _ = dbus.add_match_rule(rule).await;
            }
        }

        while let Some(item) = stream.next().await {
            let Ok(msg) = item else {
                break;
            };
            let header = msg.header();
            let Some(iface) = header.interface().map(|i| i.as_str()) else {
                continue;
            };
            let Some(member) = header.member().map(|m| m.as_str()) else {
                continue;
            };
            if is_watched_screensaver_interface(iface)
                && member == "ActiveChanged"
                && msg
                    .body()
                    .deserialize::<bool>()
                    .ok()
                    .is_some_and(screensaver_active_changed_cancels)
            {
                return Some("ScreenSaver ActiveChanged");
            }
        }
        None
    }
}

#[cfg(target_os = "linux")]
pub use linux::DbusSessionMonitor;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn system_event_decision_rules() {
        assert!(login1_prepare_for_sleep_cancels(true));
        assert!(!login1_prepare_for_sleep_cancels(false));

        assert!(login1_session_property_cancels(Some(true), None));
        assert!(login1_session_property_cancels(Some(true), Some(true)));
        assert!(login1_session_property_cancels(None, Some(false)));
        assert!(login1_session_property_cancels(Some(false), Some(false)));
        assert!(!login1_session_property_cancels(Some(false), Some(true)));
        assert!(!login1_session_property_cancels(None, Some(true)));
        assert!(!login1_session_property_cancels(Some(false), None));
        assert!(!login1_session_property_cancels(None, None));

        assert!(screensaver_active_changed_cancels(true));
        assert!(!screensaver_active_changed_cancels(false));

        assert!(is_watched_screensaver_interface("org.freedesktop.ScreenSaver"));
        assert!(is_watched_screensaver_interface("org.gnome.ScreenSaver"));
        assert!(!is_watched_screensaver_interface("org.example.Other"));
    }

    #[cfg(target_os = "linux")]
    mod linux_dbus_tests {
        use super::super::linux::run_watchers;
        use std::{collections::HashMap, process::Stdio, time::Duration};
        use tokio::io::{AsyncBufReadExt, BufReader};
        use zbus::{
            interface,
            object_server::SignalContext,
            zvariant::{ObjectPath, OwnedObjectPath, Value},
        };

        struct FakeLoginManager {
            session_path: OwnedObjectPath,
        }

        #[interface(name = "org.freedesktop.login1.Manager")]
        impl FakeLoginManager {
            async fn get_session_by_pid(&self, _pid: u32) -> zbus::fdo::Result<OwnedObjectPath> {
                Ok(self.session_path.clone())
            }

            #[zbus(signal)]
            async fn prepare_for_sleep(ctxt: &SignalContext<'_>, start: bool) -> zbus::Result<()>;
        }

        struct FakeLoginSession {
            locked_hint: bool,
            active: bool,
        }

        #[interface(name = "org.freedesktop.login1.Session")]
        impl FakeLoginSession {
            #[zbus(property)]
            fn locked_hint(&self) -> bool {
                self.locked_hint
            }

            #[zbus(property)]
            fn active(&self) -> bool {
                self.active
            }

            #[zbus(signal)]
            async fn lock(ctxt: &SignalContext<'_>) -> zbus::Result<()>;
        }

        struct FakeFreedesktopScreenSaver;

        #[interface(name = "org.freedesktop.ScreenSaver")]
        impl FakeFreedesktopScreenSaver {
            #[zbus(signal)]
            async fn active_changed(ctxt: &SignalContext<'_>, active: bool) -> zbus::Result<()>;
        }

        struct FakeGnomeScreenSaver;

        #[interface(name = "org.gnome.ScreenSaver")]
        impl FakeGnomeScreenSaver {
            #[zbus(signal)]
            async fn active_changed(ctxt: &SignalContext<'_>, active: bool) -> zbus::Result<()>;
        }

        async fn start_isolated_bus() -> (tokio::process::Child, String) {
            let mut daemon = tokio::process::Command::new("dbus-daemon")
                .args(["--session", "--nofork", "--print-address=1"])
                .stdout(Stdio::piped())
                .kill_on_drop(true)
                .spawn()
                .expect("start isolated dbus-daemon");
            let mut address = String::new();
            tokio::time::timeout(
                Duration::from_secs(5),
                BufReader::new(daemon.stdout.take().unwrap()).read_line(&mut address),
            )
            .await
            .expect("dbus-daemon start timeout")
            .unwrap();
            (daemon, address.trim().to_owned())
        }

        #[tokio::test]
        async fn missing_buses_return_cleanly_without_error_or_delay() {
            let (_tx, rx) = tokio::sync::oneshot::channel();
            let res = tokio::time::timeout(
                Duration::from_secs(2),
                run_watchers(
                    Some("unix:path=/nonexistent/keytao-missing-system"),
                    Some("unix:path=/nonexistent/keytao-missing-session"),
                    rx,
                ),
            )
            .await
            .expect("missing buses must not hang");
            assert_eq!(res, None);
        }

        #[tokio::test]
        async fn login1_and_screensaver_signals_cancel_promptly() {
            let (_daemon, addr) = start_isolated_bus().await;
            let server = zbus::connection::Builder::address(addr.as_str())
                .unwrap()
                .build()
                .await
                .unwrap();
            let session_path =
                OwnedObjectPath::from(ObjectPath::try_from("/org/freedesktop/login1/session/_1").unwrap());
            server
                .object_server()
                .at(
                    "/org/freedesktop/login1",
                    FakeLoginManager {
                        session_path: session_path.clone(),
                    },
                )
                .await
                .unwrap();
            server
                .object_server()
                .at(
                    session_path.as_str(),
                    FakeLoginSession {
                        locked_hint: false,
                        active: true,
                    },
                )
                .await
                .unwrap();
            server
                .object_server()
                .at("/org/freedesktop/ScreenSaver", FakeFreedesktopScreenSaver)
                .await
                .unwrap();
            server
                .object_server()
                .at("/org/gnome/ScreenSaver", FakeGnomeScreenSaver)
                .await
                .unwrap();
            server.request_name("org.freedesktop.login1").await.unwrap();
            server
                .request_name("org.freedesktop.ScreenSaver")
                .await
                .unwrap();
            server
                .request_name("org.gnome.ScreenSaver")
                .await
                .unwrap();

            let mgr_ctxt = SignalContext::new(&server, "/org/freedesktop/login1").unwrap();
            let sess_ctxt = SignalContext::new(&server, session_path.as_str()).unwrap();
            let fd_ss_ctxt = SignalContext::new(&server, "/org/freedesktop/ScreenSaver").unwrap();
            let gnome_ss_ctxt = SignalContext::new(&server, "/org/gnome/ScreenSaver").unwrap();

            // 1. PrepareForSleep(false) ignored; PrepareForSleep(true) cancels.
            {
                let (_stop_tx, stop_rx) = tokio::sync::oneshot::channel();
                let addr_clone = addr.clone();
                let task = tokio::spawn(async move {
                    run_watchers(Some(&addr_clone), Some(&addr_clone), stop_rx).await
                });
                tokio::time::sleep(Duration::from_millis(80)).await;
                FakeLoginManager::prepare_for_sleep(&mgr_ctxt, false)
                    .await
                    .unwrap();
                tokio::time::sleep(Duration::from_millis(50)).await;
                assert!(!task.is_finished(), "PrepareForSleep(false) must not cancel");
                FakeLoginManager::prepare_for_sleep(&mgr_ctxt, true)
                    .await
                    .unwrap();
                let reason = tokio::time::timeout(Duration::from_secs(2), task)
                    .await
                    .expect("PrepareForSleep(true) must cancel")
                    .unwrap();
                assert!(reason.is_some());
            }

            // 2. Session.Lock cancels.
            {
                let (_stop_tx, stop_rx) = tokio::sync::oneshot::channel();
                let addr_clone = addr.clone();
                let task = tokio::spawn(async move {
                    run_watchers(Some(&addr_clone), Some(&addr_clone), stop_rx).await
                });
                tokio::time::sleep(Duration::from_millis(80)).await;
                FakeLoginSession::lock(&sess_ctxt).await.unwrap();
                let reason = tokio::time::timeout(Duration::from_secs(2), task)
                    .await
                    .expect("Session.Lock must cancel")
                    .unwrap();
                assert!(reason.is_some());
            }

            // 3. Session PropertiesChanged LockedHint=true and Active=false each cancel.
            for (prop_name, prop_val) in [("LockedHint", true), ("Active", false)] {
                let (_stop_tx, stop_rx) = tokio::sync::oneshot::channel();
                let addr_clone = addr.clone();
                let task = tokio::spawn(async move {
                    run_watchers(Some(&addr_clone), Some(&addr_clone), stop_rx).await
                });
                tokio::time::sleep(Duration::from_millis(80)).await;
                let val = Value::Bool(prop_val);
                let mut changed: HashMap<&str, &Value<'_>> = HashMap::new();
                changed.insert(prop_name, &val);
                zbus::fdo::Properties::properties_changed(
                    &sess_ctxt,
                    "org.freedesktop.login1.Session".try_into().unwrap(),
                    &changed,
                    &[],
                )
                .await
                .unwrap();
                let reason = tokio::time::timeout(Duration::from_secs(2), task)
                    .await
                    .unwrap_or_else(|_| panic!("{prop_name}={prop_val} must cancel"))
                    .unwrap();
                assert!(reason.is_some());
            }

            // 4. org.freedesktop.ScreenSaver and org.gnome.ScreenSaver ActiveChanged(true) cancel.
            {
                let (_stop_tx, stop_rx) = tokio::sync::oneshot::channel();
                let addr_clone = addr.clone();
                let task = tokio::spawn(async move {
                    run_watchers(Some(&addr_clone), Some(&addr_clone), stop_rx).await
                });
                tokio::time::sleep(Duration::from_millis(80)).await;
                FakeFreedesktopScreenSaver::active_changed(&fd_ss_ctxt, false)
                    .await
                    .unwrap();
                tokio::time::sleep(Duration::from_millis(50)).await;
                assert!(!task.is_finished(), "ActiveChanged(false) must not cancel");
                FakeFreedesktopScreenSaver::active_changed(&fd_ss_ctxt, true)
                    .await
                    .unwrap();
                let reason = tokio::time::timeout(Duration::from_secs(2), task)
                    .await
                    .expect("org.freedesktop.ScreenSaver ActiveChanged(true) must cancel")
                    .unwrap();
                assert!(reason.is_some());
            }
            {
                let (_stop_tx, stop_rx) = tokio::sync::oneshot::channel();
                let addr_clone = addr.clone();
                let task = tokio::spawn(async move {
                    run_watchers(Some(&addr_clone), Some(&addr_clone), stop_rx).await
                });
                tokio::time::sleep(Duration::from_millis(80)).await;
                FakeGnomeScreenSaver::active_changed(&gnome_ss_ctxt, true)
                    .await
                    .unwrap();
                let reason = tokio::time::timeout(Duration::from_secs(2), task)
                    .await
                    .expect("org.gnome.ScreenSaver ActiveChanged(true) must cancel")
                    .unwrap();
                assert!(reason.is_some());
            }
        }
    }
}
