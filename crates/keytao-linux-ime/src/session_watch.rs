//! Daemon-wide sleep, screen-lock, and user-session switch watcher for Linux
//! voice dictation (Amendment Rule 10).
//!
//! One listener is started when a dictation begins and torn down as soon as the
//! dictation ends. It connects beside the dictation on its own background
//! thread so a missing bus or service never delays start or raises an error.
//!
//! Watched events:
//! - System bus (`org.freedesktop.login1`):
//!   - `Manager.PrepareForSleep(true)`
//!   - Current session `Session.Lock`
//!   - Current session `PropertiesChanged`: transitions `LockedHint` false → true
//!     or `Active` true → false relative to the initial baseline (initial values
//!     alone never cancel; a session found only via `GetUser.Display` is watched
//!     only when it starts active and unlocked)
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

/// How the `org.freedesktop.login1.Session` object path was discovered.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Login1SessionSource {
    /// Resolved directly via `GetSessionByPID` or `XDG_SESSION_ID` (`GetSession`).
    Direct,
    /// Resolved only through `Manager.GetUser(uid)` -> `User.Display`.
    UserDisplay,
}

/// Tracks the last known `LockedHint` and `Active` properties of a logind
/// session so only real transitions (`LockedHint`: false → true, `Active`:
/// true → false) cancel dictation (Finding 1).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Login1SessionBaseline {
    pub locked_hint: Option<bool>,
    pub active: Option<bool>,
}

impl Login1SessionBaseline {
    /// A session found only via `GetUser.Display` is watched only when it is
    /// active and unlocked at the start; otherwise only sleep and screen saver
    /// are watched.
    pub const fn should_watch_session(self, source: Login1SessionSource) -> bool {
        match source {
            Login1SessionSource::Direct => true,
            Login1SessionSource::UserDisplay => {
                matches!(self.active, Some(true)) && matches!(self.locked_hint, Some(false))
            }
        }
    }

    /// Apply a `PropertiesChanged` update. Never cancels when establishing an
    /// unknown (`None`) baseline; cancels only on `LockedHint` false → true or
    /// `Active` true → false.
    pub fn apply_update(&mut self, locked_hint: Option<bool>, active: Option<bool>) -> bool {
        let mut cancel = false;
        if let Some(new_locked) = locked_hint {
            if self.locked_hint == Some(false) && new_locked {
                cancel = true;
            }
            self.locked_hint = Some(new_locked);
        }
        if let Some(new_active) = active {
            if self.active == Some(true) && !new_active {
                cancel = true;
            }
            self.active = Some(new_active);
        }
        cancel
    }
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
        screensaver_active_changed_cancels, Login1SessionBaseline, Login1SessionSource,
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
        stop_tx: Mutex<Option<(u64, tokio::sync::oneshot::Sender<()>)>>,
        on_cancel: Arc<dyn Fn(u64, &'static str) + Send + Sync>,
    }

    impl DbusSessionMonitor {
        pub fn new(on_cancel: impl Fn(u64, &'static str) + Send + Sync + 'static) -> Self {
            Self {
                generation: Arc::new(AtomicU64::new(0)),
                stop_tx: Mutex::new(None),
                on_cancel: Arc::new(on_cancel),
            }
        }

        pub fn start(&self, gen_id: u64) {
            if gen_id == 0 {
                return;
            }
            let mut slot = self
                .stop_tx
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if slot
                .as_ref()
                .is_some_and(|(active_gen, _)| *active_gen == gen_id)
            {
                return;
            }
            if let Some((_, old_tx)) = slot.take() {
                let _ = old_tx.send(());
            }
            self.generation.store(gen_id, Ordering::Release);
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
                                on_cancel(gen_id, reason);
                            }
                        }
                    });
                });
            match spawned {
                Ok(_) => {
                    *slot = Some((gen_id, stop_tx));
                }
                Err(error) => {
                    tracing::debug!("voice session watch: failed to spawn thread ({error})");
                }
            }
        }

        pub fn stop(&self) {
            self.generation.store(0, Ordering::Release);
            let tx = self
                .stop_tx
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            if let Some((_, tx)) = tx {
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
        run_watchers_with_ready(system_addr, session_addr, stop_rx, None).await
    }

    pub(crate) async fn run_watchers_with_ready(
        system_addr: Option<&str>,
        session_addr: Option<&str>,
        stop_rx: tokio::sync::oneshot::Receiver<()>,
        mut ready_tx: Option<tokio::sync::oneshot::Sender<()>>,
    ) -> Option<&'static str> {
        let (sys_ready_tx, mut sys_ready_rx) = tokio::sync::oneshot::channel();
        let (sess_ready_tx, mut sess_ready_rx) = tokio::sync::oneshot::channel();
        let mut system_fut = Box::pin(watch_login1(system_addr, Some(sys_ready_tx)));
        let mut session_fut = Box::pin(watch_screensavers(session_addr, Some(sess_ready_tx)));
        let mut system_done = false;
        let mut session_done = false;
        let mut sys_ready = false;
        let mut sess_ready = false;
        tokio::pin!(stop_rx);

        loop {
            if (sys_ready || system_done) && (sess_ready || session_done) {
                if let Some(tx) = ready_tx.take() {
                    let _ = tx.send(());
                }
            }
            if system_done && session_done {
                return None;
            }
            tokio::select! {
                _ = &mut stop_rx => return None,
                _ = &mut sys_ready_rx, if !sys_ready && !system_done => {
                    sys_ready = true;
                }
                _ = &mut sess_ready_rx, if !sess_ready && !session_done => {
                    sess_ready = true;
                }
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

    async fn resolve_login1_session_path(
        conn: &Connection,
    ) -> Option<(OwnedObjectPath, Login1SessionSource)> {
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
                    return Some((path, Login1SessionSource::Direct));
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
                            return Some((path, Login1SessionSource::Direct));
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
                                return Some((path, Login1SessionSource::UserDisplay));
                            }
                        }
                    }
                }
            }
        }

        None
    }

    async fn subscribe_login1_session(dbus: &DBusProxy<'_>, path: &OwnedObjectPath) {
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

    async fn watch_login1(
        system_addr: Option<&str>,
        ready_tx: Option<tokio::sync::oneshot::Sender<()>>,
    ) -> Option<&'static str> {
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

        let mut baseline = Login1SessionBaseline::default();
        let mut watched_session: Option<OwnedObjectPath> = None;
        if let Some((path, source)) = resolve_login1_session_path(&conn).await {
            match source {
                Login1SessionSource::Direct => {
                    subscribe_login1_session(&dbus, &path).await;
                    // Read initial LockedHint/Active purely as baseline; never
                    // cancel because of initial values.
                    baseline = Login1SessionBaseline {
                        locked_hint: read_session_bool_property(&conn, &path, "LockedHint").await,
                        active: read_session_bool_property(&conn, &path, "Active").await,
                    };
                    watched_session = Some(path);
                }
                Login1SessionSource::UserDisplay => {
                    let initial = Login1SessionBaseline {
                        locked_hint: read_session_bool_property(&conn, &path, "LockedHint").await,
                        active: read_session_bool_property(&conn, &path, "Active").await,
                    };
                    if initial.should_watch_session(source) {
                        subscribe_login1_session(&dbus, &path).await;
                        baseline = initial;
                        watched_session = Some(path);
                    }
                }
            }
        }
        if let Some(tx) = ready_tx {
            let _ = tx.send(());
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
                if watched_session
                    .as_ref()
                    .is_some_and(|p| header.path() == Some(p))
                {
                    return Some("login1 Session.Lock");
                }
            } else if iface == DBUS_PROPERTIES_IFACE && member == "PropertiesChanged" {
                let Some(ref path) = watched_session else {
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
                if baseline.apply_update(locked, active) {
                    return Some("login1 Session property change");
                }
            }
        }
        None
    }

    async fn watch_screensavers(
        session_addr: Option<&str>,
        ready_tx: Option<tokio::sync::oneshot::Sender<()>>,
    ) -> Option<&'static str> {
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
        if let Some(tx) = ready_tx {
            let _ = tx.send(());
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

        assert!(screensaver_active_changed_cancels(true));
        assert!(!screensaver_active_changed_cancels(false));

        assert!(is_watched_screensaver_interface("org.freedesktop.ScreenSaver"));
        assert!(is_watched_screensaver_interface("org.gnome.ScreenSaver"));
        assert!(!is_watched_screensaver_interface("org.example.Other"));
    }

    #[test]
    fn only_transitions_cancel_and_user_display_requires_active_unlocked_baseline() {
        // 1. Stuck LockedHint=true or seat-less Active=false at start: repeated
        //    values must NEVER cancel; only real false->true / true->false cancel.
        let mut stuck_locked = Login1SessionBaseline {
            locked_hint: Some(true),
            active: Some(false),
        };
        assert!(stuck_locked.should_watch_session(Login1SessionSource::Direct));
        assert!(!stuck_locked.apply_update(Some(true), None));
        assert!(!stuck_locked.apply_update(None, Some(false)));
        // Unlocking and becoming active update baseline without cancelling.
        assert!(!stuck_locked.apply_update(Some(false), Some(true)));
        // Now false -> true cancels.
        assert!(stuck_locked.apply_update(Some(true), None));
        // And true -> false cancels.
        assert!(stuck_locked.apply_update(None, Some(false)));

        // 2. Unknown baseline: first known value becomes the baseline without cancelling.
        let mut unknown = Login1SessionBaseline::default();
        assert!(!unknown.apply_update(Some(true), Some(false)));
        assert_eq!(unknown.locked_hint, Some(true));
        assert_eq!(unknown.active, Some(false));
        assert!(!unknown.apply_update(Some(true), Some(false)));
        assert!(!unknown.apply_update(Some(false), Some(true)));
        assert!(unknown.apply_update(Some(true), None));

        // 3. Unknown baseline receiving unlocked/active first -> next flip cancels.
        let mut unknown2 = Login1SessionBaseline::default();
        assert!(!unknown2.apply_update(Some(false), Some(true)));
        assert!(unknown2.apply_update(None, Some(false)));

        // 4. GetUser.Display is watched ONLY when active && unlocked at start.
        assert!(Login1SessionBaseline {
            locked_hint: Some(false),
            active: Some(true),
        }
        .should_watch_session(Login1SessionSource::UserDisplay));
        for (locked, active) in [
            (Some(true), Some(true)),
            (Some(false), Some(false)),
            (Some(true), Some(false)),
            (None, Some(true)),
            (Some(false), None),
            (None, None),
        ] {
            assert!(
                !Login1SessionBaseline {
                    locked_hint: locked,
                    active,
                }
                .should_watch_session(Login1SessionSource::UserDisplay),
                "UserDisplay must not be watched for locked={locked:?} active={active:?}"
            );
        }
    }

    #[cfg(target_os = "linux")]
    mod linux_dbus_tests {
        use super::super::linux::{run_watchers, run_watchers_with_ready};
        use std::{collections::HashMap, process::Stdio, time::Duration};
        use tokio::io::{AsyncBufReadExt, BufReader};
        use zbus::{
            interface,
            object_server::SignalContext,
            zvariant::{ObjectPath, OwnedObjectPath, Value},
        };

        struct FakeLoginManager {
            session_by_pid: Option<OwnedObjectPath>,
            user_path: Option<OwnedObjectPath>,
        }

        #[interface(name = "org.freedesktop.login1.Manager")]
        impl FakeLoginManager {
            #[zbus(name = "GetSessionByPID")]
            async fn get_session_by_pid(&self, _pid: u32) -> zbus::fdo::Result<OwnedObjectPath> {
                self.session_by_pid
                    .clone()
                    .ok_or_else(|| zbus::fdo::Error::Failed("no session for pid".into()))
            }

            async fn get_user(&self, _uid: u32) -> zbus::fdo::Result<OwnedObjectPath> {
                self.user_path
                    .clone()
                    .ok_or_else(|| zbus::fdo::Error::Failed("no user".into()))
            }

            #[zbus(signal)]
            async fn prepare_for_sleep(ctxt: &SignalContext<'_>, start: bool) -> zbus::Result<()>;
        }

        struct FakeLoginUser {
            display_id: String,
            display_path: OwnedObjectPath,
        }

        #[interface(name = "org.freedesktop.login1.User")]
        impl FakeLoginUser {
            #[zbus(property)]
            fn display(&self) -> (String, OwnedObjectPath) {
                (self.display_id.clone(), self.display_path.clone())
            }
        }

        struct FakeLoginSession {
            locked_hint: Option<bool>,
            active: Option<bool>,
        }

        #[interface(name = "org.freedesktop.login1.Session")]
        impl FakeLoginSession {
            #[zbus(property)]
            fn locked_hint(&self) -> zbus::fdo::Result<bool> {
                self.locked_hint
                    .ok_or_else(|| zbus::fdo::Error::Failed("unknown LockedHint".into()))
            }

            #[zbus(property)]
            fn active(&self) -> zbus::fdo::Result<bool> {
                self.active
                    .ok_or_else(|| zbus::fdo::Error::Failed("unknown Active".into()))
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

        async fn spawn_watcher_until_ready(
            addr: &str,
        ) -> (
            tokio::sync::oneshot::Sender<()>,
            tokio::task::JoinHandle<Option<&'static str>>,
        ) {
            let (stop_tx, stop_rx) = tokio::sync::oneshot::channel();
            let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
            let addr_owned = addr.to_owned();
            let task = tokio::spawn(async move {
                run_watchers_with_ready(
                    Some(&addr_owned),
                    Some(&addr_owned),
                    stop_rx,
                    Some(ready_tx),
                )
                .await
            });
            tokio::time::timeout(Duration::from_secs(2), ready_rx)
                .await
                .expect("watcher ready timeout")
                .expect("watcher exited before ready");
            (stop_tx, task)
        }

        async fn emit_session_prop(
            sess_ctxt: &SignalContext<'_>,
            prop_name: &str,
            prop_val: bool,
        ) {
            let val = Value::Bool(prop_val);
            let mut changed: HashMap<&str, &Value<'_>> = HashMap::new();
            changed.insert(prop_name, &val);
            zbus::fdo::Properties::properties_changed(
                sess_ctxt,
                "org.freedesktop.login1.Session".try_into().unwrap(),
                &changed,
                &[],
            )
            .await
            .unwrap();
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
            let session_path = OwnedObjectPath::from(
                ObjectPath::try_from("/org/freedesktop/login1/session/_1").unwrap(),
            );
            server
                .object_server()
                .at(
                    "/org/freedesktop/login1",
                    FakeLoginManager {
                        session_by_pid: Some(session_path.clone()),
                        user_path: None,
                    },
                )
                .await
                .unwrap();
            server
                .object_server()
                .at(
                    session_path.as_str(),
                    FakeLoginSession {
                        locked_hint: Some(false),
                        active: Some(true),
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
                let (_stop_tx, task) = spawn_watcher_until_ready(&addr).await;
                FakeLoginManager::prepare_for_sleep(&mgr_ctxt, false)
                    .await
                    .unwrap();
                FakeLoginManager::prepare_for_sleep(&mgr_ctxt, true)
                    .await
                    .unwrap();
                let reason = tokio::time::timeout(Duration::from_secs(2), task)
                    .await
                    .expect("PrepareForSleep(true) must cancel")
                    .unwrap();
                assert_eq!(reason, Some("login1 PrepareForSleep"));
            }

            // 2. Session.Lock cancels (verifies GetSessionByPID name match too).
            {
                let (_stop_tx, task) = spawn_watcher_until_ready(&addr).await;
                FakeLoginSession::lock(&sess_ctxt).await.unwrap();
                let reason = tokio::time::timeout(Duration::from_secs(2), task)
                    .await
                    .expect("Session.Lock must cancel")
                    .unwrap();
                assert_eq!(reason, Some("login1 Session.Lock"));
            }

            // 3. Session PropertiesChanged LockedHint false->true and Active true->false cancel.
            for (prop_name, prop_val) in [("LockedHint", true), ("Active", false)] {
                let (_stop_tx, task) = spawn_watcher_until_ready(&addr).await;
                emit_session_prop(&sess_ctxt, prop_name, prop_val).await;
                let reason = tokio::time::timeout(Duration::from_secs(2), task)
                    .await
                    .unwrap_or_else(|_| panic!("{prop_name}={prop_val} must cancel"))
                    .unwrap();
                assert_eq!(reason, Some("login1 Session property change"));
            }

            // 4. org.freedesktop.ScreenSaver and org.gnome.ScreenSaver ActiveChanged(true) cancel.
            {
                let (_stop_tx, task) = spawn_watcher_until_ready(&addr).await;
                FakeFreedesktopScreenSaver::active_changed(&fd_ss_ctxt, false)
                    .await
                    .unwrap();
                FakeFreedesktopScreenSaver::active_changed(&fd_ss_ctxt, true)
                    .await
                    .unwrap();
                let reason = tokio::time::timeout(Duration::from_secs(2), task)
                    .await
                    .expect("org.freedesktop.ScreenSaver ActiveChanged(true) must cancel")
                    .unwrap();
                assert_eq!(reason, Some("ScreenSaver ActiveChanged"));
            }
            {
                let (_stop_tx, task) = spawn_watcher_until_ready(&addr).await;
                FakeGnomeScreenSaver::active_changed(&gnome_ss_ctxt, true)
                    .await
                    .unwrap();
                let reason = tokio::time::timeout(Duration::from_secs(2), task)
                    .await
                    .expect("org.gnome.ScreenSaver ActiveChanged(true) must cancel")
                    .unwrap();
                assert_eq!(reason, Some("ScreenSaver ActiveChanged"));
            }
        }

        #[tokio::test]
        async fn baseline_values_never_cancel_and_inactive_user_display_is_not_watched() {
            let (_daemon, addr) = start_isolated_bus().await;
            let server = zbus::connection::Builder::address(addr.as_str())
                .unwrap()
                .build()
                .await
                .unwrap();
            let session_path = OwnedObjectPath::from(
                ObjectPath::try_from("/org/freedesktop/login1/session/_2").unwrap(),
            );
            let user_path = OwnedObjectPath::from(
                ObjectPath::try_from("/org/freedesktop/login1/user/_1000").unwrap(),
            );
            server
                .object_server()
                .at(
                    "/org/freedesktop/login1",
                    FakeLoginManager {
                        session_by_pid: Some(session_path.clone()),
                        user_path: Some(user_path.clone()),
                    },
                )
                .await
                .unwrap();
            // Direct session starts with stuck LockedHint=true and seat-less Active=false.
            server
                .object_server()
                .at(
                    session_path.as_str(),
                    FakeLoginSession {
                        locked_hint: Some(true),
                        active: Some(false),
                    },
                )
                .await
                .unwrap();
            server
                .object_server()
                .at(
                    user_path.as_str(),
                    FakeLoginUser {
                        display_id: "2".into(),
                        display_path: session_path.clone(),
                    },
                )
                .await
                .unwrap();
            server
                .object_server()
                .at("/org/freedesktop/ScreenSaver", FakeFreedesktopScreenSaver)
                .await
                .unwrap();
            server.request_name("org.freedesktop.login1").await.unwrap();
            server
                .request_name("org.freedesktop.ScreenSaver")
                .await
                .unwrap();

            let mgr_ctxt = SignalContext::new(&server, "/org/freedesktop/login1").unwrap();
            let sess_ctxt = SignalContext::new(&server, session_path.as_str()).unwrap();

            // 1. Direct session with initial LockedHint=true & Active=false stays alive;
            //    repeated LockedHint=true / Active=false are ignored; only Lock or a real
            //    false->true transition cancels.
            {
                let (_stop_tx, task) = spawn_watcher_until_ready(&addr).await;
                assert!(!task.is_finished(), "initial LockedHint/Active must not cancel");
                emit_session_prop(&sess_ctxt, "LockedHint", true).await;
                emit_session_prop(&sess_ctxt, "Active", false).await;
                emit_session_prop(&sess_ctxt, "LockedHint", false).await;
                emit_session_prop(&sess_ctxt, "LockedHint", true).await;
                let reason = tokio::time::timeout(Duration::from_secs(2), task)
                    .await
                    .expect("LockedHint false->true must cancel")
                    .unwrap();
                assert_eq!(reason, Some("login1 Session property change"));
            }

            // 2. Fallback to GetUser.Display when Display is inactive/locked: session Lock
            //    is ignored and PrepareForSleep(true) is what cancels.
            {
                let mgr_iface = server
                    .object_server()
                    .interface::<_, FakeLoginManager>("/org/freedesktop/login1")
                    .await
                    .unwrap();
                mgr_iface.get_mut().await.session_by_pid = None;
            }
            {
                let (_stop_tx, task) = spawn_watcher_until_ready(&addr).await;
                FakeLoginSession::lock(&sess_ctxt).await.unwrap();
                emit_session_prop(&sess_ctxt, "LockedHint", false).await;
                emit_session_prop(&sess_ctxt, "LockedHint", true).await;
                FakeLoginManager::prepare_for_sleep(&mgr_ctxt, true)
                    .await
                    .unwrap();
                let reason = tokio::time::timeout(Duration::from_secs(2), task)
                    .await
                    .expect("PrepareForSleep(true) must still cancel")
                    .unwrap();
                assert_eq!(
                    reason,
                    Some("login1 PrepareForSleep"),
                    "inactive/locked GetUser.Display session must not be watched"
                );
            }

            // 3. Fallback to GetUser.Display when Display starts active & unlocked:
            //    session IS watched and Lock cancels immediately.
            {
                let sess_iface = server
                    .object_server()
                    .interface::<_, FakeLoginSession>(session_path.as_str())
                    .await
                    .unwrap();
                let mut sess = sess_iface.get_mut().await;
                sess.locked_hint = Some(false);
                sess.active = Some(true);
            }
            {
                let (_stop_tx, task) = spawn_watcher_until_ready(&addr).await;
                FakeLoginSession::lock(&sess_ctxt).await.unwrap();
                let reason = tokio::time::timeout(Duration::from_secs(2), task)
                    .await
                    .expect("active+unlocked GetUser.Display Session.Lock must cancel")
                    .unwrap();
                assert_eq!(reason, Some("login1 Session.Lock"));
            }

            // 4. Unknown initial baseline (Properties.Get errors): first known value
            //    becomes the baseline without cancelling; next true->false cancels.
            {
                let mgr_iface = server
                    .object_server()
                    .interface::<_, FakeLoginManager>("/org/freedesktop/login1")
                    .await
                    .unwrap();
                mgr_iface.get_mut().await.session_by_pid = Some(session_path.clone());
                let sess_iface = server
                    .object_server()
                    .interface::<_, FakeLoginSession>(session_path.as_str())
                    .await
                    .unwrap();
                let mut sess = sess_iface.get_mut().await;
                sess.locked_hint = None;
                sess.active = None;
            }
            {
                let (_stop_tx, task) = spawn_watcher_until_ready(&addr).await;
                assert!(!task.is_finished(), "unknown baseline must not cancel");
                emit_session_prop(&sess_ctxt, "LockedHint", true).await;
                emit_session_prop(&sess_ctxt, "Active", true).await;
                emit_session_prop(&sess_ctxt, "Active", false).await;
                let reason = tokio::time::timeout(Duration::from_secs(2), task)
                    .await
                    .expect("Active true->false after unknown baseline must cancel")
                    .unwrap();
                assert_eq!(reason, Some("login1 Session property change"));
            }
        }
    }
}
