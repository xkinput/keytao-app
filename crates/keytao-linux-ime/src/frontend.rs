use std::{
    collections::BTreeSet,
    fs,
    path::PathBuf,
    sync::mpsc::{self, Receiver, RecvTimeoutError, Sender},
    time::{Duration, Instant},
};

pub enum Event {
    Frontend(&'static str, bool),
    /// Re-check `stopping` without changing readiness.
    Wake,
}

pub struct Frontend {
    name: &'static str,
    events: Sender<Event>,
}

impl Frontend {
    pub fn new(name: &'static str, events: &Sender<Event>) -> Self {
        Self {
            name,
            events: events.clone(),
        }
    }

    pub fn connected(&self) {
        let _ = self.events.send(Event::Frontend(self.name, true));
    }
}

impl Drop for Frontend {
    fn drop(&mut self) {
        let _ = self.events.send(Event::Frontend(self.name, false));
    }
}

struct ReadyFile {
    path: PathBuf,
    pid: u32,
    active: BTreeSet<&'static str>,
}

impl ReadyFile {
    fn publish(&self) -> std::io::Result<()> {
        if self.active.is_empty() {
            return self.remove();
        }
        let pending = self.path.with_extension(format!("ready.{}", self.pid));
        let record = format!(
            "{} {}\n",
            self.pid,
            self.active.iter().copied().collect::<Vec<_>>().join(",")
        );
        fs::write(&pending, record)?;
        let result = fs::rename(&pending, &self.path);
        if result.is_err() {
            let _ = fs::remove_file(pending);
        }
        result
    }

    fn remove(&self) -> std::io::Result<()> {
        match fs::remove_file(&self.path) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            result => result,
        }
    }
}

impl Drop for ReadyFile {
    fn drop(&mut self) {
        let _ = self.remove();
    }
}

/// Cold boot on Linux (fontconfig scan, Rime/libjd dictionary load, and session
/// D-Bus bring-up) can easily take more than a few seconds; a tight deadline
/// causes KWin to hit its 5-crash cap and permanently stop the virtual keyboard.
pub(crate) const STARTUP_DEADLINE: Duration = Duration::from_secs(15);

pub fn wait_for_frontends(
    path: PathBuf,
    events: Receiver<Event>,
    mut remaining: usize,
    // `Some` when no stop wake arrives on `events`: re-check `stopping` this often.
    stop_poll: Option<Duration>,
    stopping: impl Fn() -> bool,
) -> Result<(), String> {
    let mut ready = ReadyFile {
        path,
        pid: std::process::id(),
        active: BTreeSet::new(),
    };
    ready
        .remove()
        .map_err(|e| format!("cannot clear readiness file: {e}"))?;
    let deadline = Instant::now() + STARTUP_DEADLINE;
    loop {
        if stopping() {
            return Ok(());
        }
        // Block until an event, a stop wake or the last sender closing; only
        // the startup deadline and a missing stop wake need a timeout.
        let until_deadline = deadline.checked_duration_since(Instant::now());
        let event = match [until_deadline, stop_poll].into_iter().flatten().min() {
            Some(timeout) => events.recv_timeout(timeout),
            None => events.recv().map_err(|_| RecvTimeoutError::Disconnected),
        };
        match event {
            Ok(Event::Wake) => {}
            Ok(event) => {
                let mut last_stopped = None;
                for event in std::iter::once(event).chain(events.try_iter()) {
                    let Event::Frontend(name, connected) = event else {
                        continue;
                    };
                    if connected {
                        ready.active.insert(name);
                    } else {
                        ready.active.remove(name);
                        remaining -= 1;
                        last_stopped = Some(name);
                    }
                }
                ready
                    .publish()
                    .map_err(|e| format!("cannot publish readiness: {e}"))?;
                if ready.active.is_empty() && (remaining == 0 || Instant::now() >= deadline) {
                    return Err(format!(
                        "no frontend backend is active (last stopped: {})",
                        last_stopped.unwrap_or("none")
                    ));
                }
            }
            Err(RecvTimeoutError::Disconnected) => {
                return Err("no frontend backend is active (all backend threads exited)".into());
            }
            Err(RecvTimeoutError::Timeout) => {
                if ready.active.is_empty() && Instant::now() >= deadline {
                    return Err(format!(
                        "no frontend backend connected within {} seconds",
                        STARTUP_DEADLINE.as_secs()
                    ));
                }
            }
        }
    }
}

pub fn channel() -> (Sender<Event>, Receiver<Event>) {
    mpsc::channel()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn path(label: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("keytao-frontend-{}-{label}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        dir.join("keytao-ime.ready")
    }

    #[test]
    fn an_unavailable_backend_cannot_leave_the_daemon_running() {
        let path = path("unavailable");
        fs::write(&path, "123 wayland\n").unwrap();
        let (tx, rx) = channel();
        drop(Frontend::new("wayland", &tx));
        drop(tx);
        let result = wait_for_frontends(path.clone(), rx, 1, None, || false);
        assert!(result.unwrap_err().contains("last stopped: wayland"));
        assert!(!path.exists());
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_connected_backend_is_published_and_removed_on_exit() {
        let path = path("connected");
        let ready = ReadyFile {
            path: path.clone(),
            pid: 42,
            active: BTreeSet::from(["wayland", "xim"]),
        };
        ready.publish().unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), "42 wayland,xim\n");
        drop(ready);
        assert!(!path.exists());
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_failed_backend_does_not_stop_an_active_fallback() {
        let path = path("fallback");
        let (tx, rx) = channel();
        let xim = Frontend::new("xim", &tx);
        xim.connected();
        drop(Frontend::new("wayland", &tx));
        drop(xim);
        drop(tx);
        let result = wait_for_frontends(path.clone(), rx, 2, None, || false);
        assert!(result.unwrap_err().contains("last stopped: xim"));
        assert!(!path.exists());
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_failed_backend_allows_a_pending_fallback_to_connect() {
        let path = path("pending");
        let (tx, rx) = channel();
        let wayland = Frontend::new("wayland", &tx);
        let ibus = Frontend::new("ibus", &tx);
        wayland.connected();
        drop(wayland);
        ibus.connected();
        drop(ibus);
        drop(tx);
        let result = wait_for_frontends(path.clone(), rx, 2, None, || false);
        assert!(result.unwrap_err().contains("last stopped: ibus"));
        assert!(!path.exists());
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn shutdown_removes_published_readiness() {
        use std::sync::{
            atomic::{AtomicBool, Ordering},
            Arc,
        };
        let path = path("shutdown");
        let (tx, rx) = channel();
        let frontend = Frontend::new("wayland", &tx);
        let stopping = Arc::new(AtomicBool::new(false));
        let stop = stopping.clone();
        let ready_path = path.clone();
        let monitor = std::thread::spawn(move || {
            wait_for_frontends(ready_path, rx, 1, None, || stop.load(Ordering::Relaxed))
        });
        frontend.connected();
        let deadline = Instant::now() + Duration::from_secs(2);
        while !path.exists() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(5));
        }
        let record = fs::read_to_string(&path);
        stopping.store(true, Ordering::Relaxed);
        tx.send(Event::Wake).unwrap();
        assert!(monitor.join().unwrap().is_ok());
        assert_eq!(record.unwrap(), format!("{} wayland\n", std::process::id()));
        assert!(!path.exists());
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn an_idle_daemon_does_not_poll_for_shutdown() {
        use std::sync::{
            atomic::{AtomicBool, AtomicUsize, Ordering},
            Arc,
        };
        let path = path("idle");
        let (tx, rx) = channel();
        let frontend = Frontend::new("wayland", &tx);
        let stopping = Arc::new(AtomicBool::new(false));
        let checks = Arc::new(AtomicUsize::new(0));
        let (stop, counted) = (stopping.clone(), checks.clone());
        let ready_path = path.clone();
        let monitor = std::thread::spawn(move || {
            wait_for_frontends(ready_path, rx, 1, None, || {
                counted.fetch_add(1, Ordering::Relaxed);
                stop.load(Ordering::Relaxed)
            })
        });
        frontend.connected();
        std::thread::sleep(Duration::from_millis(300));
        let idle_checks = checks.load(Ordering::Relaxed);
        stopping.store(true, Ordering::Relaxed);
        tx.send(Event::Wake).unwrap();
        assert!(monitor.join().unwrap().is_ok());
        assert!(idle_checks <= 3, "woke {idle_checks} times in 300 ms idle");
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_stop_without_a_wake_is_seen_on_the_stop_poll() {
        use std::sync::{
            atomic::{AtomicBool, Ordering},
            Arc,
        };
        let path = path("stop-poll");
        let (tx, rx) = channel();
        let frontend = Frontend::new("wayland", &tx);
        let stopping = Arc::new(AtomicBool::new(false));
        let stop = stopping.clone();
        let ready_path = path.clone();
        let (done_tx, done_rx) = mpsc::channel();
        std::thread::spawn(move || {
            let result =
                wait_for_frontends(ready_path, rx, 1, Some(Duration::from_millis(50)), || {
                    stop.load(Ordering::Relaxed)
                });
            let _ = done_tx.send(result);
        });
        frontend.connected();
        // Let the monitor handle the event and block again before the stop.
        std::thread::sleep(Duration::from_millis(100));
        stopping.store(true, Ordering::Relaxed);
        let result = done_rx.recv_timeout(Duration::from_secs(1));
        assert!(matches!(result, Ok(Ok(()))), "stop not seen within 1 s");
        drop(frontend);
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_disconnected_channel_cannot_leave_the_daemon_running() {
        let path = path("disconnected");
        let (tx, rx) = channel();
        drop(tx);
        assert!(wait_for_frontends(path.clone(), rx, 0, None, || false).is_err());
        assert!(!path.exists());
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }
}
