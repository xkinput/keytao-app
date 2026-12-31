//! Bounded, opt-out runtime diagnostics. Never pass input text or key values.
use serde_json::{Map, Value};
use std::{
    collections::{HashMap, VecDeque},
    fs::{self, File, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU8, Ordering},
        Arc, Condvar, Mutex, OnceLock,
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

mod memory;

// Re-export for macros invoked by crates without a direct serde_json import.
#[doc(hidden)]
pub use serde_json as json;

pub const SETTINGS_FILE: &str = "runtime-log.json";
pub const DOWNLOAD_CANCELLED: &str = "下载已取消";
pub const MACOS_INSTALL_AUTH_CANCELLED: &str = "已取消 macOS 安装授权";
pub const WINDOWS_INSTALL_AUTH_CANCELLED: &str = "已取消 Windows 安装授权";
pub const LINUX_INSTALL_AUTH_CANCELLED: &str = "已取消 Linux 安装授权";

const CAPACITY: usize = 2048;
const ROTATE_BYTES: u64 = 2 * 1024 * 1024;
// Reserve space for the fixed session header in a freshly rotated file.
const MAX_RECORD_BYTES: usize = ROTATE_BYTES as usize - 4096;
const FLUSH_INTERVAL: Duration = Duration::from_millis(250);
const SETTINGS_INTERVAL: Duration = Duration::from_secs(5);
const APP_OPERATION_INTERVAL: Duration = Duration::from_millis(250);
static LEVEL: AtomicU8 = AtomicU8::new(0);
static LOGGER: OnceLock<Arc<Logger>> = OnceLock::new();

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Level {
    Off = 0,
    Info = 1,
    Verbose = 2,
}

#[inline]
pub fn enabled(level: Level) -> bool {
    let current = LEVEL.load(Ordering::Relaxed);
    level != Level::Off && current >= level as u8
}

/// Start at most one writer. Log file writes happen on that thread.
/// An initialization or write failure is terminal for this process.
pub fn init(user_data_dir: &Path, tag: &str) {
    init_with_settings_path(user_data_dir, tag, None);
}

pub fn init_desktop_app(user_data_dir: &Path) {
    if cfg!(any(
        target_os = "macos",
        target_os = "windows",
        target_os = "linux"
    )) && process_tag() == "desktop-app"
    {
        init(user_data_dir, "desktop-app");
    }
}

/// Read settings from a separate path while keeping the log in the usual directory.
/// An explicit settings path must be readable and enabled for logging to turn on.
pub fn init_with_settings_path(user_data_dir: &Path, tag: &str, settings_path: Option<&Path>) {
    // Unit tests of this crate deploy for real; the process logger must stay off for them.
    if cfg!(test) {
        return;
    }
    LOGGER.get_or_init(|| {
        let mut logger = Logger::new(&LEVEL);
        if tag == "desktop-app" {
            logger.app_operations = Some(Mutex::new(HashMap::new()));
        }
        let logger = Arc::new(logger);
        let _ = logger.start(
            user_data_dir.to_owned(),
            tag.to_owned(),
            settings_path.map(Path::to_path_buf),
            log_dir,
        );
        logger
    });
}

/// Core entry points also cover frontends whose lifecycle hooks land later.
/// Resolve the executable/process name on the writer, never on the key path.
#[doc(hidden)]
pub fn init_for_engine(user_data_dir: &Path) {
    init(user_data_dir, "engine");
}

pub fn log_event(level: Level, cat: &str, ev: &str, dur_ms: Option<f64>, kv: Map<String, Value>) {
    if !enabled(level) {
        return;
    }
    if let Some(logger) = LOGGER.get() {
        logger.event(level, cat, ev, dur_ms, kv);
    }
}

pub struct AppOperation {
    op: &'static str,
    calls: u64,
    started: Instant,
    before: Option<memory::Snapshot>,
    failed: bool,
}

pub struct AppOperationScope {
    op: &'static str,
    started: Instant,
    operation: Option<AppOperation>,
}

impl AppOperationScope {
    pub fn finish<T, E: std::fmt::Display>(mut self, result: Result<T, E>) -> Result<T, E> {
        if let Err(error) = &result {
            AppOperation::record_failure(
                self.operation.as_mut(),
                self.op,
                self.started.elapsed(),
                error,
            );
        }
        result
    }
}

fn is_user_cancelled(message: &str) -> bool {
    let trimmed = message.trim();
    trimmed == DOWNLOAD_CANCELLED
        || trimmed == MACOS_INSTALL_AUTH_CANCELLED
        || trimmed == WINDOWS_INSTALL_AUTH_CANCELLED
        || trimmed == LINUX_INSTALL_AUTH_CANCELLED
        || trimmed
            .strip_prefix(LINUX_INSTALL_AUTH_CANCELLED)
            .is_some_and(|rest| rest.starts_with('：') || rest.starts_with(':'))
}

impl AppOperation {
    pub fn start(op: &'static str) -> Option<Self> {
        Self::reserve(op).map(|calls| Self {
            op,
            calls,
            before: memory::snapshot(),
            started: Instant::now(),
            failed: false,
        })
    }

    pub fn scope(op: &'static str) -> AppOperationScope {
        AppOperationScope {
            op,
            started: Instant::now(),
            operation: Self::start(op),
        }
    }

    pub fn run<T, E: std::fmt::Display>(
        op: &'static str,
        body: impl FnOnce() -> Result<T, E>,
    ) -> Result<T, E> {
        let scope = Self::scope(op);
        scope.finish(body())
    }

    pub async fn run_async<T, E: std::fmt::Display>(
        op: &'static str,
        body: impl std::future::Future<Output = Result<T, E>>,
    ) -> Result<T, E> {
        let scope = Self::scope(op);
        scope.finish(body.await)
    }

    pub fn record_failure(
        operation: Option<&mut Self>,
        op: &'static str,
        duration: Duration,
        error: &dyn std::fmt::Display,
    ) {
        let home = LOGGER.get().and_then(|logger| logger.home.as_deref());
        Self::record_failure_with(operation, error, home, enabled(Level::Info), |reason| {
            crate::rt_log!(
                Level::Info,
                "error",
                "app_operation_failed",
                dur_ms = duration.as_secs_f64() * 1000.0,
                op = op,
                reason = reason,
            );
        });
    }

    fn record_failure_with(
        operation: Option<&mut Self>,
        error: &dyn std::fmt::Display,
        home: Option<&str>,
        log_enabled: bool,
        emit: impl FnOnce(String),
    ) {
        let raw = error.to_string();
        if is_user_cancelled(&raw) {
            return;
        }
        if let Some(operation) = operation {
            operation.failed = true;
        }
        if !log_enabled {
            return;
        }
        emit(sanitize_error_reason(&raw, home));
    }

    pub fn record_timing(op: &'static str, duration: Duration) {
        if let Some(calls) = Self::reserve(op) {
            crate::rt_log!(
                Level::Info,
                "lifecycle",
                "app_timing",
                dur_ms = duration.as_secs_f64() * 1000.0,
                op = op,
                n = 1,
                calls = calls,
            );
        }
    }

    fn reserve(op: &'static str) -> Option<u64> {
        if !enabled(Level::Info) {
            return None;
        }
        let operations = LOGGER.get()?.app_operations.as_ref()?;
        reserve_operation(
            &mut super::lock_ignore_poison(operations),
            op,
            Instant::now(),
        )
    }
}

impl Drop for AppOperation {
    fn drop(&mut self) {
        if !enabled(Level::Info) {
            return;
        }
        let duration = self.started.elapsed().as_secs_f64() * 1000.0;
        let after = memory::snapshot();
        crate::rt_log!(
            Level::Info,
            "memory",
            "mem",
            dur_ms = duration,
            op = self.op,
            ok = !self.failed,
            n = 1,
            calls = self.calls,
            memory_metric = memory::METRIC,
            phys_footprint_before_bytes = self.before.map(|sample| sample.current),
            phys_footprint_after_bytes = after.map(|sample| sample.current),
            lifetime_peak_before_bytes = self.before.and_then(|sample| sample.peak),
            lifetime_peak_bytes = after.and_then(|sample| sample.peak),
        );
    }
}

struct AppOperationRate {
    calls: u64,
    last_sample: Option<Instant>,
}

fn reserve_operation(
    operations: &mut HashMap<&'static str, AppOperationRate>,
    op: &'static str,
    now: Instant,
) -> Option<u64> {
    let rate = operations.entry(op).or_insert(AppOperationRate {
        calls: 0,
        last_sample: None,
    });
    rate.calls += 1;
    if rate
        .last_sample
        .is_some_and(|last| now.duration_since(last) < APP_OPERATION_INTERVAL)
    {
        return None;
    }
    rate.last_sample = Some(now);
    Some(rate.calls)
}

/// Wait for the queue watermark observed on entry, without fsync.
pub fn flush_blocking(timeout: Duration) {
    if let Some(logger) = LOGGER.get() {
        logger.flush(timeout);
    }
}

#[macro_export]
macro_rules! rt_log {
    ($lvl:expr, $cat:literal, $ev:literal, dur_ms = $dur:expr $(, $k:ident = $v:expr)* $(,)?) => {{
        let level = $lvl;
        if $crate::runtime_log::enabled(level) {
            #[allow(unused_mut)]
            let mut kv = $crate::runtime_log::json::Map::new();
            $(kv.insert(stringify!($k).trim_start_matches("r#").into(), $crate::runtime_log::json::json!($v));)*
            $crate::runtime_log::log_event(level, $cat, $ev, Some($dur), kv);
        }
    }};
    ($lvl:expr, $cat:literal, $ev:literal $(, $k:ident = $v:expr)* $(,)?) => {{
        let level = $lvl;
        if $crate::runtime_log::enabled(level) {
            #[allow(unused_mut)]
            let mut kv = $crate::runtime_log::json::Map::new();
            $(kv.insert(stringify!($k).trim_start_matches("r#").into(), $crate::runtime_log::json::json!($v));)*
            $crate::runtime_log::log_event(level, $cat, $ev, None, kv);
        }
    }};
}

#[derive(Default)]
struct Queue {
    lines: VecDeque<String>,
    dropped: u64,
    submitted: u64,
    completed: u64,
    flush: bool,
    failed: bool,
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn numeric_thread_id() -> u64 {
    extern "C" {
        fn gettid() -> std::os::raw::c_int;
    }
    // SAFETY: gettid takes no arguments and always returns the caller's ID.
    unsafe { gettid() as u64 }
}

#[cfg(target_vendor = "apple")]
fn numeric_thread_id() -> u64 {
    extern "C" {
        fn pthread_threadid_np(thread: *mut std::ffi::c_void, id: *mut u64) -> std::os::raw::c_int;
    }
    let mut id = 0;
    // SAFETY: a null thread selects the caller; id points to a writable u64.
    if unsafe { pthread_threadid_np(std::ptr::null_mut(), &mut id) } == 0 {
        id
    } else {
        rust_thread_id()
    }
}

#[cfg(not(any(target_os = "linux", target_os = "android", target_vendor = "apple")))]
fn numeric_thread_id() -> u64 {
    rust_thread_id()
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
fn rust_thread_id() -> u64 {
    use std::hash::{DefaultHasher, Hash, Hasher};
    // ThreadId::as_u64 is unstable; hashing preserves a numeric, per-thread ID.
    let mut hasher = DefaultHasher::new();
    std::thread::current().id().hash(&mut hasher);
    hasher.finish()
}

impl Queue {
    fn push(&mut self, line: String) {
        self.submitted += 1;
        if line.len() > MAX_RECORD_BYTES {
            self.dropped += 1;
            return;
        }
        if self.lines.len() == CAPACITY {
            self.lines.pop_front();
            self.dropped += 1;
        }
        self.lines.push_back(line);
    }
}

struct Logger {
    level: &'static AtomicU8,
    app_operations: Option<Mutex<HashMap<&'static str, AppOperationRate>>>,
    start: Instant,
    queue: Mutex<Queue>,
    wake: Condvar,
    home: Option<String>,
}

impl Logger {
    fn new(level: &'static AtomicU8) -> Self {
        Self {
            level,
            app_operations: None,
            start: Instant::now(),
            queue: Mutex::new(Queue {
                lines: VecDeque::with_capacity(CAPACITY),
                ..Queue::default()
            }),
            wake: Condvar::new(),
            home: dirs::home_dir().map(|path| path.to_string_lossy().into_owned()),
        }
    }

    fn start(
        self: &Arc<Self>,
        user_dir: PathBuf,
        tag: String,
        settings_path: Option<PathBuf>,
        directory: fn(&Path) -> Option<PathBuf>,
    ) -> io::Result<std::thread::JoinHandle<()>> {
        let worker = Arc::clone(self);
        let required = settings_path.is_some();
        let mut settings = Settings::new(
            settings_path.unwrap_or_else(|| user_dir.join(SETTINGS_FILE)),
            required,
        );
        let initial_level = (tag == "desktop-app").then(|| settings.read());
        self.level.store(
            initial_level.unwrap_or(Level::Info) as u8,
            Ordering::Relaxed,
        );
        let result = std::thread::Builder::new()
            .name("keytao-log".into())
            .spawn(move || {
                let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    worker.run(&user_dir, &tag, settings, initial_level, directory)
                }));
                if !matches!(result, Ok(Ok(()))) {
                    worker.disable();
                }
            });
        if result.is_err() {
            self.disable();
        }
        result
    }

    fn event(
        &self,
        level: Level,
        cat: &str,
        ev: &str,
        dur_ms: Option<f64>,
        kv: Map<String, Value>,
    ) {
        if level == Level::Off || self.level.load(Ordering::Relaxed) < level as u8 {
            return;
        }
        if !matches!(
            cat,
            "lifecycle"
                | "input"
                | "rime"
                | "render"
                | "memory"
                | "ui"
                | "ipc"
                | "error"
                | "prediction"
        ) || !identifier(ev)
        {
            return;
        }
        let line = self.line(level, cat, ev, dur_ms, kv);
        let mut queue = super::lock_ignore_poison(&self.queue);
        if !queue.failed && self.level.load(Ordering::Relaxed) >= level as u8 {
            let was_empty = queue.lines.is_empty() && queue.dropped == 0;
            queue.push(line);
            if was_empty || queue.lines.len() > 256 {
                self.wake.notify_one();
            }
        }
    }

    fn line(
        &self,
        level: Level,
        cat: &str,
        ev: &str,
        dur_ms: Option<f64>,
        mut kv: Map<String, Value>,
    ) -> String {
        let truncated = sanitize_map(&mut kv, self.home.as_deref());
        kv.insert("ts".into(), utc_timestamp(SystemTime::now()).into());
        kv.insert("mono".into(), self.start.elapsed().as_secs_f64().into());
        kv.insert(
            "lvl".into(),
            if level == Level::Verbose {
                "verbose"
            } else {
                "info"
            }
            .into(),
        );
        kv.insert("cat".into(), cat.into());
        kv.insert("ev".into(), ev.into());
        kv.insert("pid".into(), std::process::id().into());
        // Thread names are application-defined, unlike OS/user host names.
        let thread = std::thread::current();
        let mut tid = thread
            .name()
            .map(Value::from)
            .unwrap_or_else(|| numeric_thread_id().into());
        let tid_truncated = sanitize_value(&mut tid, self.home.as_deref());
        kv.insert("tid".into(), tid);
        if let Some(ms) = dur_ms.filter(|ms| ms.is_finite() && *ms >= 0.0) {
            kv.insert("dur_ms".into(), ((ms * 100.0).round() / 100.0).into());
        }
        if truncated || tid_truncated {
            kv.insert("_trunc".into(), true.into());
        }
        let mut line = Value::Object(kv).to_string();
        line.push('\n');
        line
    }

    fn disable(&self) {
        self.level.store(Level::Off as u8, Ordering::Relaxed);
        let mut queue = super::lock_ignore_poison(&self.queue);
        queue.failed = true;
        queue.lines.clear();
        self.wake.notify_all();
    }

    fn flush(&self, timeout: Duration) {
        let start = Instant::now();
        let mut queue = super::lock_ignore_poison(&self.queue);
        let target = queue.submitted;
        queue.flush = true;
        self.wake.notify_all();
        while queue.completed < target && !queue.failed {
            let remaining = timeout.saturating_sub(start.elapsed());
            if remaining.is_zero() {
                break;
            }
            let (next, result) = self
                .wake
                .wait_timeout(queue, remaining)
                .unwrap_or_else(|e| e.into_inner());
            queue = next;
            if result.timed_out() {
                break;
            }
        }
    }

    fn run(
        &self,
        user_dir: &Path,
        tag: &str,
        mut settings: Settings,
        initial_level: Option<Level>,
        directory: fn(&Path) -> Option<PathBuf>,
    ) -> io::Result<()> {
        let tag = if tag == "engine" { process_tag() } else { tag };
        if !matches!(
            tag,
            "android-ime"
                | "android-app"
                | "android-deploy"
                | "ios-ime"
                | "macos-ime"
                | "windows-ime"
                | "windows-ime-server"
                | "linux-ime"
                | "desktop-app"
        ) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid logger tag",
            ));
        }
        let initial_level = initial_level.unwrap_or_else(|| settings.read());
        {
            let mut queue = super::lock_ignore_poison(&self.queue);
            self.level.store(initial_level as u8, Ordering::Relaxed);
            // Startup is asynchronous. A persisted Off switch must discard any
            // events buffered before the initial configuration was available.
            if initial_level == Level::Off {
                queue.lines.clear();
                queue.dropped = 0;
                queue.completed = queue.submitted;
                self.wake.notify_all();
            }
        }
        let dir = directory(user_dir)
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no log directory"))?;
        let header = self.header(tag);
        let mut writer = LogFile::new(dir.join(format!("keytao-{tag}.log")), header)?;
        let mut checked = Instant::now();
        loop {
            let (lines, dropped, target) = {
                let queue = super::lock_ignore_poison(&self.queue);
                let mut queue = self
                    .wake
                    .wait_timeout_while(
                        queue,
                        SETTINGS_INTERVAL.saturating_sub(checked.elapsed()),
                        |queue| queue.completed == queue.submitted && !queue.flush && !queue.failed,
                    )
                    .unwrap_or_else(|e| e.into_inner())
                    .0;
                if queue.completed < queue.submitted
                    && queue.lines.len() <= 256
                    && !queue.flush
                    && !queue.failed
                {
                    queue = self
                        .wake
                        .wait_timeout(queue, FLUSH_INTERVAL)
                        .unwrap_or_else(|e| e.into_inner())
                        .0;
                }
                if queue.failed {
                    return Ok(());
                }
                queue.flush = false;
                (
                    queue.lines.drain(..).collect::<Vec<_>>(),
                    std::mem::take(&mut queue.dropped),
                    queue.submitted,
                )
            };
            if checked.elapsed() >= SETTINGS_INTERVAL {
                if let Some(level) = settings.refresh() {
                    self.level.store(level as u8, Ordering::Relaxed);
                }
                checked = Instant::now();
            }
            // Settings changes govern new producers, not previously accepted
            // lines. In particular a flush watermark must not discard a batch.
            let dropped_line = if dropped > 0 {
                let mut kv = Map::new();
                kv.insert("n".into(), dropped.into());
                Some(self.line(Level::Info, "error", "log_dropped", None, kv))
            } else {
                None
            };
            writer.write_batch(dropped_line.into_iter().chain(lines))?;
            let mut queue = super::lock_ignore_poison(&self.queue);
            queue.completed = target;
            self.wake.notify_all();
        }
    }

    fn header(&self, tag: &str) -> String {
        let mut kv = Map::new();
        let version = include_str!("../../../Cargo.toml")
            .split("[workspace.package]")
            .nth(1)
            .and_then(|section| {
                section
                    .lines()
                    .find_map(|line| line.strip_prefix("version = \""))
            })
            .and_then(|line| line.split('"').next())
            .unwrap_or(env!("CARGO_PKG_VERSION"));
        kv.insert("app_ver".into(), version.into());
        kv.insert("os".into(), std::env::consts::OS.into());
        kv.insert("abi".into(), std::env::consts::ARCH.into());
        // Unknown is explicit; never infer a model from a user-supplied device name.
        kv.insert("device".into(), Value::Null);
        kv.insert(
            "mem_class_mb".into(),
            (tag == "desktop-app")
                .then(memory::mem_class_mb)
                .flatten()
                .into(),
        );
        kv.insert("locale".into(), Value::Null);
        // Diagnostics can start before the engine is loaded. Querying its version
        // here would trigger Windows' delay-load import before the IME has
        // preloaded the bundled DLL, potentially terminating the host process.
        // The engine reports its version in setup_end after initialization.
        kv.insert("librime".into(), Value::Null);
        kv.insert("tag".into(), tag.into());
        self.line(Level::Info, "lifecycle", "session_begin", None, kv)
    }
}

fn process_tag() -> &'static str {
    #[cfg(target_os = "android")]
    {
        let command = fs::read("/proc/self/cmdline").unwrap_or_default();
        let name = command.split(|byte| *byte == 0).next().unwrap_or_default();
        return if name.ends_with(b":rime_deployer") {
            "android-deploy"
        } else if name.ends_with(b":ime") || name.is_empty() {
            "android-ime"
        } else {
            "android-app"
        };
    }
    #[cfg(not(target_os = "android"))]
    {
        let exe = std::env::current_exe().ok();
        executable_tag(std::env::consts::OS, exe.as_deref())
    }
}

#[cfg(any(not(target_os = "android"), test))]
fn executable_tag(os: &str, exe: Option<&Path>) -> &'static str {
    let stem = exe.and_then(Path::file_stem).and_then(|s| s.to_str());
    match (os, stem) {
        ("macos", Some("KeyTao" | "keytao-app")) | ("linux", Some("keytao-app")) => "desktop-app",
        ("windows", Some(stem)) if stem.eq_ignore_ascii_case("keytao-app") => "desktop-app",
        ("ios", _) => "ios-ime",
        ("macos", _) => "macos-ime",
        ("windows", _) => "windows-ime",
        ("linux", _) => "linux-ime",
        _ => "desktop-app",
    }
}

fn log_dir(user_dir: &Path) -> Option<PathBuf> {
    #[cfg(target_os = "linux")]
    {
        let _ = user_dir;
        std::env::var_os("XDG_STATE_HOME")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .or_else(|| dirs::home_dir().map(|home| home.join(".local/state")))
            .map(|base| base.join("keytao/log"))
    }
    #[cfg(not(target_os = "linux"))]
    {
        Some(user_dir.join("log"))
    }
}

fn create_private_dir(dir: &Path) -> io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
        if let Some(parent) = dir.parent() {
            fs::create_dir_all(parent)?;
        }
        match fs::DirBuilder::new().mode(0o700).create(dir) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
                fs::set_permissions(dir, fs::Permissions::from_mode(0o700))
            }
            Err(e) => Err(e),
        }
    }
    #[cfg(not(unix))]
    {
        fs::create_dir_all(dir)
    }
}

struct LogFile {
    path: PathBuf,
    file: Option<File>,
    size: u64,
    header: String,
}

impl LogFile {
    fn new(path: PathBuf, header: String) -> io::Result<Self> {
        create_private_dir(
            path.parent()
                .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "missing parent"))?,
        )?;
        let mut writer = Self {
            path,
            file: None,
            size: 0,
            header,
        };
        writer.open()?;
        Ok(writer)
    }

    fn open(&mut self) -> io::Result<()> {
        let mut options = OpenOptions::new();
        options.create(true).append(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
            options.mode(0o600);
            self.file = Some(options.open(&self.path)?);
            self.file
                .as_ref()
                .unwrap()
                .set_permissions(fs::Permissions::from_mode(0o600))?;
        }
        #[cfg(not(unix))]
        {
            self.file = Some(options.open(&self.path)?);
        }
        self.size = self.file.as_ref().unwrap().metadata()?.len();
        Ok(())
    }

    fn rotated(&self, index: u8) -> PathBuf {
        let mut path = self.path.as_os_str().to_owned();
        path.push(format!(".{index}"));
        path.into()
    }

    fn rotate(&mut self) -> io::Result<()> {
        self.file.take();
        for index in [3, 2] {
            match fs::remove_file(self.rotated(index)) {
                Ok(()) => (),
                Err(e) if e.kind() == io::ErrorKind::NotFound => (),
                Err(e) => return Err(e),
            }
        }
        match fs::rename(self.rotated(1), self.rotated(2)) {
            Ok(()) => (),
            Err(e) if e.kind() == io::ErrorKind::NotFound => (),
            Err(e) => return Err(e),
        }
        fs::rename(&self.path, self.rotated(1))?;
        self.open()
    }

    fn write_batch(&mut self, lines: impl Iterator<Item = String>) -> io::Result<()> {
        let mut lines = lines.peekable();
        if lines.peek().is_some() && !self.path.try_exists()? {
            self.file.take();
            self.open()?;
        }
        let mut batch = String::new();
        for line in lines {
            if line.len() + self.header.len() > ROTATE_BYTES as usize {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "log record exceeds file limit",
                ));
            }
            if self.size + batch.len() as u64 + line.len() as u64 > ROTATE_BYTES
                && self.size + batch.len() as u64 > 0
            {
                self.write(&batch)?;
                batch.clear();
                self.rotate()?;
            }
            if self.size == 0 && batch.is_empty() {
                batch.push_str(&self.header);
            }
            batch.push_str(&line);
        }
        self.write(&batch)
    }

    fn write(&mut self, batch: &str) -> io::Result<()> {
        if !batch.is_empty() {
            self.file
                .as_mut()
                .ok_or_else(|| io::Error::other("log file closed"))?
                .write_all(batch.as_bytes())?;
            self.size += batch.len() as u64;
        }
        Ok(())
    }
}

struct Settings {
    path: PathBuf,
    required: bool,
    stamp: Option<(SystemTime, u64)>,
}

impl Settings {
    fn new(path: PathBuf, required: bool) -> Self {
        Self {
            path,
            required,
            stamp: None,
        }
    }
    fn stamp(&self) -> Option<(SystemTime, u64)> {
        fs::metadata(&self.path)
            .ok()
            .and_then(|m| Some((m.modified().ok()?, m.len())))
    }
    fn read(&mut self) -> Level {
        self.read_with_windows_diagnostics(
            cfg!(target_os = "windows")
                && std::env::var("KEYTAO_WINDOWS_IME_DIAGNOSTICS").as_deref() == Ok("1"),
        )
    }
    fn read_with_windows_diagnostics(&mut self, diagnostics: bool) -> Level {
        if !self.required {
            self.stamp = self.stamp();
        }
        let level = match fs::read(&self.path) {
            Err(e) if e.kind() == io::ErrorKind::NotFound && !self.required => Level::Info,
            Ok(bytes) => match serde_json::from_slice::<Value>(&bytes) {
                Ok(value) if value.get("enabled").and_then(Value::as_bool) == Some(true) => {
                    match value.get("level").and_then(Value::as_str) {
                        Some("info") => Level::Info,
                        Some("verbose") => Level::Verbose,
                        _ => Level::Off,
                    }
                }
                _ => Level::Off,
            },
            Err(_) => Level::Off,
        };
        if diagnostics && level == Level::Info {
            Level::Verbose
        } else {
            level
        }
    }
    fn refresh(&mut self) -> Option<Level> {
        // A mirror's ACL can change without changing its modification time or size.
        (self.required || self.stamp() != self.stamp).then(|| self.read())
    }
}

fn identifier(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn sanitize_map(map: &mut Map<String, Value>, home: Option<&str>) -> bool {
    let mut truncated = false;
    map.retain(|key, value| {
        if !identifier(key)
            || matches!(
                key.as_str(),
                "ts" | "mono" | "lvl" | "cat" | "ev" | "pid" | "tid" | "dur_ms" | "_trunc"
            )
        {
            return false;
        }
        // Also protect the bridge against accidentally passing a whole IME state.
        let normalized = key.replace('_', "").to_ascii_lowercase();
        if matches!(
            normalized.as_str(),
            "preedit"
                | "candidate"
                | "candidates"
                | "candidatetext"
                | "committed"
                | "commit"
                | "committext"
                | "clipboard"
                | "clipboardtext"
                | "key"
                | "keycode"
                | "keysym"
                | "keyvalue"
                | "editorinfo"
                | "text"
        ) {
            return false;
        }
        truncated |= sanitize_value(value, home);
        true
    });
    truncated
}

fn sanitize_error_reason(raw: &str, home: Option<&str>) -> String {
    const MARKERS: [&str; 16] = [
        "authorization",
        "cookie",
        "bearer",
        "basic ",
        "token",
        "password",
        "passwd",
        "secret",
        "api-key",
        "api_key",
        "apikey",
        "signature",
        "/users/",
        "/home/",
        "\\users\\",
        "\\\\",
    ];

    let mut text = raw.replace(['\r', '\n'], " ");
    if let Some(home) = home
        .map(|home| home.trim_end_matches(['/', '\\']))
        .filter(|home| !home.is_empty() && !(home.len() == 2 && home.as_bytes()[1] == b':'))
    {
        let slash = home.replace('\\', "/");
        let backslash = home.replace('/', "\\");
        text = text.replace(home, "~");
        if slash != home {
            text = text.replace(&slash, "~");
        }
        if backslash != home {
            text = text.replace(&backslash, "~");
        }
    }

    let mut cleaned = String::with_capacity(text.len());
    let mut cursor = 0;
    while cursor < text.len() {
        let rest = &text[cursor..];
        let lower_rest = rest.to_ascii_lowercase();
        let next_url = ["http://", "https://"]
            .into_iter()
            .filter_map(|scheme| lower_rest.find(scheme).map(|pos| (pos, scheme.len())))
            .min_by_key(|(pos, _)| *pos);
        let Some((pos, _)) = next_url else {
            cleaned.push_str(rest);
            break;
        };
        cleaned.push_str(&rest[..pos]);
        let url_tail = &rest[pos..];
        let url_end = url_tail
            .find(|ch: char| ch.is_whitespace() || matches!(ch, '"' | '\'' | ')'))
            .unwrap_or(url_tail.len());
        let url = &url_tail[..url_end];
        let cut = url.find(['?', '#']).unwrap_or(url.len());
        cleaned.push_str(&url[..cut]);
        cursor += pos + url_end;
    }

    let mut result = cleaned.trim().to_owned();
    let lower = result.to_ascii_lowercase();
    let mut cut = MARKERS.iter().filter_map(|marker| lower.find(marker)).min();
    let mut scan = 0;
    while scan < lower.len() {
        let rest = &lower[scan..];
        let next_url = ["http://", "https://"]
            .into_iter()
            .filter_map(|scheme| rest.find(scheme).map(|pos| (pos, scheme.len())))
            .min_by_key(|(pos, _)| *pos);
        let Some((pos, scheme_len)) = next_url else {
            break;
        };
        let after_scheme = &rest[pos + scheme_len..];
        let auth_end = after_scheme
            .find(|ch: char| ch == '/' || ch.is_whitespace() || matches!(ch, '"' | '\'' | ')'))
            .unwrap_or(after_scheme.len());
        if after_scheme[..auth_end].contains('@') {
            let url_start = scan + pos;
            cut = Some(cut.map_or(url_start, |prev| prev.min(url_start)));
            break;
        }
        scan += pos + scheme_len + auth_end;
    }
    if let Some(pos) = cut {
        result.truncate(pos);
        result.push_str("<redacted>");
    }
    if let Some((end, _)) = result.char_indices().nth(128) {
        result.truncate(end);
    }
    result
}

fn sanitize_value(value: &mut Value, home: Option<&str>) -> bool {
    match value {
        Value::String(text) => {
            if let Some(home) = home.filter(|home| !home.is_empty()) {
                if text.contains(home) {
                    *text = text.replace(home, "<user>");
                }
            }
            if let Some((end, _)) = text.char_indices().nth(128) {
                text.truncate(end);
                true
            } else {
                false
            }
        }
        Value::Array(values) => values.iter_mut().fold(false, |truncated, value| {
            sanitize_value(value, home) || truncated
        }),
        Value::Object(map) => sanitize_map(map, home),
        _ => false,
    }
}

fn utc_timestamp(time: SystemTime) -> String {
    let millis = time
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    let seconds = millis / 1000;
    let days = (seconds / 86400) as i64;
    // Gregorian civil date from days since the Unix epoch, using 400-year eras.
    let shifted = days + 719468;
    let era = shifted / 146097;
    let day_of_era = shifted - era * 146097;
    let year_of_era =
        (day_of_era - day_of_era / 1460 + day_of_era / 36524 - day_of_era / 146096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let month_index = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * month_index + 2) / 5 + 1;
    let month = month_index + if month_index < 10 { 3 } else { -9 };
    let year = era * 400 + year_of_era + i64::from(month <= 2);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}.{:03}Z",
        seconds / 3600 % 24,
        seconds / 60 % 60,
        seconds % 60,
        millis % 1000
    )
}

/// Approximate duration percentiles in eleven logarithmic buckets.
pub struct DurationHistogram {
    data: Mutex<HistogramData>,
    bounds: &'static [f64],
}

struct HistogramData {
    buckets: [u32; STAGE_BUCKETS.len()],
    max: f64,
    count: u32,
}

const BUCKETS: [f64; 11] = [
    0.25,
    0.5,
    1.0,
    2.0,
    4.0,
    8.0,
    16.0,
    32.0,
    64.0,
    128.0,
    f64::INFINITY,
];

const STAGE_BUCKETS: [f64; 13] = [
    0.25, 0.5, 1.0, 2.0, 4.0, 8.0, 12.0, 16.0, 24.0, 32.0, 64.0, 128.0, f64::INFINITY,
];

impl Default for DurationHistogram {
    fn default() -> Self {
        Self::new()
    }
}

impl DurationHistogram {
    pub const fn new() -> Self {
        Self::with_bounds(&BUCKETS)
    }

    const fn with_bounds(bounds: &'static [f64]) -> Self {
        Self {
            data: Mutex::new(HistogramData {
                buckets: [0; STAGE_BUCKETS.len()],
                max: 0.0,
                count: 0,
            }),
            bounds,
        }
    }

    pub fn record(&self, ms: f64) {
        if !ms.is_finite() || ms < 0.0 {
            return;
        }
        let mut data = super::lock_ignore_poison(&self.data);
        let bucket = self.bounds.iter().position(|bound| ms <= *bound).unwrap();
        data.buckets[bucket] = data.buckets[bucket].saturating_add(1);
        data.count = data.count.saturating_add(1);
        data.max = data.max.max(ms);
    }

    fn take(&self) -> Option<Map<String, Value>> {
        let mut data = super::lock_ignore_poison(&self.data);
        if data.count == 0 {
            return None;
        }
        let percentile = |percent: u64| {
            let rank = (u64::from(data.count) * percent).div_ceil(100);
            let mut cumulative = 0u64;
            for (index, count) in data.buckets.iter().enumerate() {
                cumulative += u64::from(*count);
                if cumulative >= rank {
                    return self.bounds[index].min(data.max);
                }
            }
            data.max
        };
        let mut kv = Map::new();
        kv.insert("n".into(), data.count.into());
        kv.insert("p50".into(), percentile(50).into());
        kv.insert("p95".into(), percentile(95).into());
        kv.insert("max".into(), data.max.into());
        kv.insert("buckets".into(), json::json!(data.buckets[..self.bounds.len()]));
        *data = HistogramData {
            buckets: [0; STAGE_BUCKETS.len()],
            max: 0.0,
            count: 0,
        };
        Some(kv)
    }
}

// ponytail: shortcut: One process-wide schema slot misattributes concurrent sessions
// on different schemas; use per-session stats if needed.
static KEY_STATS: Mutex<KeyStats> = Mutex::new(KeyStats::new());

struct KeyStats {
    schema: String,
    engine: DurationHistogram,
    e2e: DurationHistogram,
    stages: [DurationHistogram; KEY_STAGES.len()],
    keys: u32,
    staged_keys: u32,
}

const KEY_STAGES: [&str; 4] = ["ffi", "decode", "client_ipc", "panel_update"];

impl KeyStats {
    const fn new() -> Self {
        Self {
            schema: String::new(),
            engine: DurationHistogram::new(),
            e2e: DurationHistogram::new(),
            stages: [const { DurationHistogram::with_bounds(&STAGE_BUCKETS) }; KEY_STAGES.len()],
            keys: 0,
            staged_keys: 0,
        }
    }

    fn record_engine(
        &mut self,
        schema: &str,
        ms: f64,
        mut emit: impl FnMut(&str, Map<String, Value>),
    ) {
        if self.schema != schema {
            self.drain(&mut emit);
            self.schema.clear();
            self.schema.push_str(schema);
        }
        self.engine.record(ms);
        self.keys += 1;
        if self.keys == 100 {
            self.drain(emit);
        }
    }

    fn record_stages(
        &mut self,
        schema: &str,
        ms: f64,
        stages: [f64; KEY_STAGES.len()],
        mut emit: impl FnMut(&str, Map<String, Value>),
    ) {
        if !schema.is_empty() && self.schema != schema {
            self.drain(&mut emit);
            self.schema.clear();
            self.schema.push_str(schema);
        }
        self.e2e.record(ms);
        for (histogram, elapsed) in self.stages.iter().zip(stages) {
            histogram.record(elapsed);
        }
        self.staged_keys += 1;
        if self.staged_keys == 100 {
            self.drain(emit);
        }
    }

    fn drain(&mut self, mut emit: impl FnMut(&str, Map<String, Value>)) {
        for (ev, histogram) in [("process_key", &self.engine), ("keystroke", &self.e2e)] {
            if let Some(mut kv) = histogram.take() {
                if ev == "keystroke" {
                    let mut stages = Map::new();
                    for (name, histogram) in KEY_STAGES.iter().zip(&self.stages) {
                        if let Some(stage) = histogram.take() {
                            stages.insert((*name).into(), Value::Object(stage));
                        }
                    }
                    if !stages.is_empty() {
                        stages.insert("bucket_upper_ms".into(), json::json!(STAGE_BUCKETS));
                        kv.insert("stages".into(), Value::Object(stages));
                    }
                }
                if self.schema.is_empty() {
                    continue;
                }
                kv.insert("schema".into(), self.schema.as_str().into());
                emit(ev, kv);
            }
        }
        self.keys = 0;
        self.staged_keys = 0;
    }
}

fn emit_key_stats(ev: &str, kv: Map<String, Value>) {
    log_event(
        Level::Info,
        if ev == "keystroke" { "input" } else { "rime" },
        ev,
        None,
        kv,
    );
}

pub(crate) fn record_engine_key(schema: &str, ms: f64) {
    if enabled(Level::Info) {
        super::lock_ignore_poison(&KEY_STATS).record_engine(schema, ms, emit_key_stats);
    }
}

pub fn record_keystroke(ms: f64) {
    if enabled(Level::Info) {
        super::lock_ignore_poison(&KEY_STATS).e2e.record(ms);
    }
}

pub fn record_keystroke_stages(schema: &str, ms: f64, stages: [f64; KEY_STAGES.len()]) {
    if enabled(Level::Info) && ms.is_finite() && ms >= 0.0 {
        super::lock_ignore_poison(&KEY_STATS).record_stages(schema, ms, stages, emit_key_stats);
    }
}

pub fn drain_key_stats() {
    if enabled(Level::Info) {
        super::lock_ignore_poison(&KEY_STATS).drain(emit_key_stats);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        alloc::{GlobalAlloc, Layout, System},
        cell::Cell,
        sync::atomic::AtomicU64,
    };

    struct CountingAllocator;
    thread_local! {
        static COUNT_ALLOCATIONS: Cell<bool> = const { Cell::new(false) };
        static ALLOCATIONS: Cell<usize> = const { Cell::new(0) };
    }
    #[global_allocator]
    static ALLOCATOR: CountingAllocator = CountingAllocator;
    unsafe impl GlobalAlloc for CountingAllocator {
        unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
            let _ = COUNT_ALLOCATIONS.try_with(|count| {
                if count.get() {
                    let _ = ALLOCATIONS.try_with(|n| n.set(n.get() + 1));
                }
            });
            System.alloc(layout)
        }
        unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
            System.dealloc(ptr, layout);
        }
        unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
            let _ = COUNT_ALLOCATIONS.try_with(|count| {
                if count.get() {
                    let _ = ALLOCATIONS.try_with(|n| n.set(n.get() + 1));
                }
            });
            System.realloc(ptr, layout, size)
        }
    }

    struct TempDir(PathBuf);
    impl TempDir {
        fn new() -> Self {
            static NEXT: AtomicU64 = AtomicU64::new(0);
            loop {
                let path = std::env::temp_dir().join(format!(
                    "keytao-runtime-log-{}-{}-{}",
                    std::process::id(),
                    SystemTime::now()
                        .duration_since(UNIX_EPOCH)
                        .unwrap()
                        .as_nanos(),
                    NEXT.fetch_add(1, Ordering::Relaxed)
                ));
                match fs::create_dir(&path) {
                    Ok(()) => return Self(path),
                    Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                    Err(e) => panic!("temp directory: {e}"),
                }
            }
        }
        fn file(&self) -> PathBuf {
            self.0.join("log/keytao-test.log")
        }
    }
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn local_logger() -> Logger {
        Logger::new(Box::leak(Box::new(AtomicU8::new(Level::Info as u8))))
    }

    #[cfg(any(
        target_os = "linux",
        target_os = "windows",
        target_os = "macos",
        target_os = "android",
        target_os = "ios"
    ))]
    #[test]
    fn writer_starts_and_flushes_without_waiting_for_the_engine() {
        let dir = TempDir::new();
        // Engine startup may still be loading its DLL or holding its API lock.
        // Logging must neither call the native API nor wait for that work.
        let engine_guard = crate::rime::rime_api_lock();
        let logger = Arc::new(local_logger());
        let handle = logger
            .start(dir.0.clone(), "windows-ime".into(), None, |root| {
                Some(root.join("log"))
            })
            .unwrap();
        logger.event(Level::Info, "lifecycle", "before_engine", None, Map::new());
        logger.flush(Duration::from_secs(2));
        let written = fs::read_to_string(dir.0.join("log/keytao-windows-ime.log"));
        // Release the engine before cleanup so a regression cannot hang tests.
        drop(engine_guard);
        logger.disable();
        handle.join().unwrap();

        let written = written.expect("diagnostics must write before engine startup completes");
        let records: Vec<Value> = written
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(records.len(), 2);
        assert_eq!(records[0]["ev"], "session_begin");
        assert!(records[0]["librime"].is_null());
        assert_eq!(records[1]["ev"], "before_engine");
    }

    #[test]
    fn windows_ime_server_logger_writes_ipc_events() {
        let dir = TempDir::new();
        let logger = Arc::new(local_logger());
        let handle = logger
            .start(dir.0.clone(), "windows-ime-server".into(), None, |root| {
                Some(root.join("log"))
            })
            .unwrap();
        logger.event(Level::Info, "ipc", "client_authenticated", None, Map::new());
        logger.flush(Duration::from_secs(2));
        let level = logger.level.load(Ordering::Relaxed);
        logger.disable();
        handle.join().unwrap();

        assert!(level >= Level::Info as u8);
        let written = fs::read_to_string(dir.0.join("log/keytao-windows-ime-server.log")).unwrap();
        assert!(written.contains("\"tag\":\"windows-ime-server\""));
        assert!(written.contains("\"ev\":\"client_authenticated\""));
    }

    #[test]
    fn thread_identity_preserves_named_threads() {
        let tid = std::thread::Builder::new()
            .name("keytao-named-test".into())
            .spawn(|| {
                let line = local_logger().line(Level::Info, "rime", "test", None, Map::new());
                serde_json::from_str::<Value>(&line).unwrap()["tid"].clone()
            })
            .unwrap()
            .join()
            .unwrap();
        assert_eq!(tid, "keytao-named-test");
    }

    #[test]
    fn thread_identity_distinguishes_unnamed_threads() {
        let barrier = std::sync::Barrier::new(3);
        std::thread::scope(|scope| {
            let record = || {
                assert!(std::thread::current().name().is_none());
                let logger = local_logger();
                let read_tid = || {
                    let line = logger.line(Level::Info, "rime", "test", None, Map::new());
                    serde_json::from_str::<Value>(&line).unwrap()["tid"].clone()
                };
                let first = read_tid();
                let second = read_tid();
                // Keep both threads alive so the OS cannot reuse their IDs.
                barrier.wait();
                assert_eq!(first, second);
                first.as_u64().expect("unnamed thread ID must be numeric")
            };
            let first = scope.spawn(record);
            let second = scope.spawn(record);
            barrier.wait();
            let first = first.join().unwrap();
            let second = second.join().unwrap();
            assert_ne!(first, 0);
            assert_ne!(second, 0);
            assert_ne!(first, second);
        });
    }

    #[test]
    fn disabled_macro_allocates_nothing_and_short_circuits() {
        // Logger tests use isolated levels; the process logger never starts in unit tests.
        assert_eq!(LEVEL.load(Ordering::Relaxed), Level::Off as u8);
        let evaluated = Cell::new(false);
        ALLOCATIONS.with(|n| n.set(0));
        COUNT_ALLOCATIONS.with(|count| count.set(true));
        for _ in 0..100 {
            assert!(!enabled(Level::Off));
            assert!(!enabled(Level::Info));
            assert!(!enabled(Level::Verbose));
            crate::rt_log!(
                Level::Info,
                "rime",
                "disabled",
                msg = {
                    evaluated.set(true);
                    "unused".repeat(200)
                }
            );
            crate::rt_log!(
                Level::Verbose,
                "rime",
                "disabled",
                dur_ms = {
                    evaluated.set(true);
                    1.0
                },
                msg = "unused".repeat(200)
            );
            crate::rt_log!(
                Level::Off,
                "rime",
                "disabled",
                msg = {
                    evaluated.set(true);
                    "unused".repeat(200)
                }
            );
            crate::rt_log!(
                Level::Off,
                "rime",
                "disabled",
                dur_ms = {
                    evaluated.set(true);
                    1.0
                },
                msg = "unused".repeat(200)
            );
        }
        COUNT_ALLOCATIONS.with(|count| count.set(false));
        assert!(!evaluated.get());
        assert_eq!(ALLOCATIONS.with(Cell::get), 0);
        let logger = local_logger();
        logger.level.store(0, Ordering::Relaxed);
        logger.event(Level::Info, "rime", "disabled", None, Map::new());
        assert!(super::super::lock_ignore_poison(&logger.queue)
            .lines
            .is_empty());
    }

    #[test]
    fn overflow_drops_oldest_and_reports_exact_count_before_batch() {
        let dir = TempDir::new();
        let logger = local_logger();
        let mut queue = Queue::default();
        for index in 0..CAPACITY + 7 {
            queue.push(format!("{{\"index\":{index}}}\n"));
        }
        assert_eq!(queue.lines.len(), CAPACITY);
        assert_eq!(queue.dropped, 7);
        assert_eq!(queue.lines.front().unwrap(), "{\"index\":7}\n");
        assert_eq!(
            queue.lines.back().unwrap(),
            &format!("{{\"index\":{}}}\n", CAPACITY + 6)
        );
        let mut kv = Map::new();
        kv.insert("n".into(), queue.dropped.into());
        let dropped = logger.line(Level::Info, "error", "log_dropped", None, kv);
        let mut writer = LogFile::new(dir.file(), "{\"ev\":\"session_begin\"}\n".into()).unwrap();
        writer
            .write_batch(std::iter::once(dropped).chain(queue.lines))
            .unwrap();
        let contents = fs::read_to_string(dir.file()).unwrap();
        let record: Value = serde_json::from_str(contents.lines().nth(1).unwrap()).unwrap();
        assert_eq!(record["ev"], "log_dropped");
        assert_eq!(record["n"], 7);
        assert_eq!(contents.lines().nth(2).unwrap(), "{\"index\":7}");
    }

    #[test]
    fn oversized_record_is_dropped_without_disabling_the_queue() {
        let mut queue = Queue::default();
        queue.push("x".repeat(MAX_RECORD_BYTES + 1));
        queue.push("{\"ev\":\"next\"}\n".into());
        assert_eq!(queue.submitted, 2);
        assert_eq!(queue.dropped, 1);
        assert_eq!(queue.lines.len(), 1);
        assert!(!queue.failed);
        assert_eq!(queue.lines.front().unwrap(), "{\"ev\":\"next\"}\n");
    }

    #[test]
    fn rotation_keeps_three_files_and_removes_log_3() {
        let dir = TempDir::new();
        let header = "{\"ev\":\"session_begin\"}\n";
        let mut writer = LogFile::new(dir.file(), header.into()).unwrap();
        fs::write(writer.rotated(3), "stale").unwrap();
        for index in 0..4 {
            let prefix = format!("{{\"file\":{index},\"padding\":\"");
            let line = format!(
                "{}{}\"}}\n",
                prefix,
                "x".repeat(ROTATE_BYTES as usize - header.len() - prefix.len() - 4)
            );
            writer.write_batch(std::iter::once(line)).unwrap();
            assert!(fs::metadata(dir.file()).unwrap().len() <= ROTATE_BYTES);
        }
        for (path, expected) in [
            (dir.file(), 3),
            (writer.rotated(1), 2),
            (writer.rotated(2), 1),
        ] {
            let contents = fs::read_to_string(path).unwrap();
            assert_eq!(contents.lines().count(), 2);
            assert!(contents.starts_with(header));
            let record: Value = serde_json::from_str(contents.lines().nth(1).unwrap()).unwrap();
            assert_eq!(record["file"], expected);
        }
        assert!(!writer.rotated(3).exists());
    }

    #[test]
    fn cleared_log_is_recreated_only_for_a_nonempty_batch() {
        let dir = TempDir::new();
        let header = "{\"ev\":\"session_begin\"}\n";
        let mut writer = LogFile::new(dir.file(), header.into()).unwrap();
        writer
            .write_batch(std::iter::once("{\"ev\":\"before_clear\"}\n".into()))
            .unwrap();
        fs::remove_file(dir.file()).unwrap();
        writer.write_batch(std::iter::empty()).unwrap();
        assert!(!dir.file().exists());
        let next = "{\"ev\":\"after_clear\"}\n";
        writer.write_batch(std::iter::once(next.into())).unwrap();
        assert_eq!(
            fs::read_to_string(dir.file()).unwrap(),
            format!("{header}{next}")
        );
        assert_eq!(writer.size, (header.len() + next.len()) as u64);
    }

    #[test]
    fn unwritable_dir_turns_off_without_panic_or_retry() {
        let dir = TempDir::new();
        let blocked = dir.0.join("blocked");
        fs::write(&blocked, "not a directory").unwrap();
        let logger = Arc::new(local_logger());
        // Exercise the same asynchronous start/error boundary used by init.
        let handle = logger
            .start(blocked, "ios-ime".into(), None, |root| {
                Some(root.join("log"))
            })
            .unwrap();
        assert!(handle.join().is_ok());
        logger.event(Level::Info, "error", "ignored", None, Map::new());
        logger.flush(Duration::from_millis(10));
        assert_eq!(logger.level.load(Ordering::Relaxed), 0);
        let queue = super::super::lock_ignore_poison(&logger.queue);
        assert!(queue.failed);
        assert!(queue.lines.is_empty());
    }

    #[test]
    fn writer_flushes_accepted_batch_even_after_level_turns_off() {
        let dir = TempDir::new();
        let logger = Arc::new(local_logger());
        let handle = logger
            .start(dir.0.clone(), "ios-ime".into(), None, |root| {
                Some(root.join("log"))
            })
            .unwrap();
        let path = dir.0.join("log/keytao-ios-ime.log");
        let deadline = Instant::now() + Duration::from_secs(2);
        while !path.exists() && Instant::now() < deadline {
            std::thread::yield_now();
        }
        logger.event(Level::Info, "rime", "accepted", Some(1.0), Map::new());
        logger.level.store(0, Ordering::Relaxed);
        logger.flush(Duration::from_secs(2));
        logger.disable();
        handle.join().unwrap();
        let content = fs::read_to_string(path).unwrap();
        let lines: Vec<Value> = content
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0]["ev"], "session_begin");
        assert_eq!(lines[0]["tag"], "ios-ime");
        assert_eq!(lines[1]["ev"], "accepted");
    }

    #[test]
    fn persisted_off_discards_events_buffered_before_initial_read() {
        let dir = TempDir::new();
        fs::write(
            dir.0.join("runtime-log.json"),
            r#"{"enabled":false,"level":"info"}"#,
        )
        .unwrap();
        let logger = Arc::new(local_logger());
        logger.event(Level::Info, "rime", "startup", None, Map::new());
        let handle = logger
            .start(dir.0.clone(), "ios-ime".into(), None, |root| {
                Some(root.join("log"))
            })
            .unwrap();
        logger.flush(Duration::from_secs(2));
        let level = logger.level.load(Ordering::Relaxed);
        logger.disable();
        handle.join().unwrap();
        assert_eq!(level, 0);
        let content = fs::read_to_string(dir.0.join("log/keytao-ios-ime.log")).unwrap();
        assert!(content.is_empty());
    }

    #[test]
    fn settings_path_override_disables_logger() {
        assert_settings_override_disables_logger(Some(r#"{"enabled":false,"level":"info"}"#));
    }

    #[test]
    fn missing_settings_path_override_disables_logger() {
        assert_settings_override_disables_logger(None);
    }

    fn assert_settings_override_disables_logger(contents: Option<&str>) {
        let private = TempDir::new();
        let public = TempDir::new();
        let settings_path = public.0.join(SETTINGS_FILE);
        if let Some(contents) = contents {
            fs::write(&settings_path, contents).unwrap();
        }
        let logger = Arc::new(local_logger());
        logger.event(Level::Info, "rime", "startup", None, Map::new());
        let handle = logger
            .start(
                private.0.clone(),
                "windows-ime".into(),
                Some(settings_path),
                |root| Some(root.join("log")),
            )
            .unwrap();
        logger.flush(Duration::from_secs(2));
        let level = logger.level.load(Ordering::Relaxed);
        logger.disable();
        handle.join().unwrap();

        assert_eq!(level, Level::Off as u8);
        let content = fs::read_to_string(private.0.join("log/keytao-windows-ime.log")).unwrap();
        assert!(content.is_empty());
    }

    #[test]
    fn long_values_are_unicode_truncated_and_paths_redacted_recursively() {
        let mut kv = serde_json::json!({
            "msg": "字".repeat(129), "nested": {"values": ["🙂".repeat(200)]},
            "path": "/Users/example/data", "preedit": "private", "keysym": 99,
            "cat": "override", "dur_ms": 999
        })
        .as_object()
        .unwrap()
        .clone();
        assert!(sanitize_map(&mut kv, Some("/Users/example")));
        assert_eq!(kv["msg"].as_str().unwrap().chars().count(), 128);
        assert_eq!(
            kv["nested"]["values"][0].as_str().unwrap().chars().count(),
            128
        );
        assert_eq!(kv["path"], "<user>/data");
        for key in ["preedit", "keysym", "cat", "dur_ms"] {
            assert!(!kv.contains_key(key));
        }
        let logger = local_logger();
        kv.insert("long".into(), "x".repeat(129).into());
        let line: Value =
            serde_json::from_str(&logger.line(Level::Info, "rime", "truncation", Some(1.236), kv))
                .unwrap();
        assert_eq!(line["_trunc"], true);
        assert_eq!(line["dur_ms"], 1.24);
        assert_eq!(line["cat"], "rime");
    }

    #[test]
    fn settings_default_disable_reload_and_delete() {
        let dir = TempDir::new();
        let path = dir.0.join("runtime-log.json");
        let mut settings = Settings::new(path.clone(), false);
        assert_eq!(settings.read(), Level::Info);
        fs::write(&path, r#"{"enabled":false,"level":"info"}"#).unwrap();
        assert_eq!(settings.refresh(), Some(Level::Off));
        assert_eq!(settings.refresh(), None);
        fs::write(&path, r#"{"enabled":true,"level":"verbose"}"#).unwrap();
        assert_eq!(settings.refresh(), Some(Level::Verbose));
        fs::remove_file(path).unwrap();
        assert_eq!(settings.refresh(), Some(Level::Info));
    }

    #[test]
    fn required_settings_refresh_when_mirror_becomes_readable_or_unreadable() {
        let dir = TempDir::new();
        let path = dir.0.join(SETTINGS_FILE);
        fs::create_dir(&path).unwrap();
        let mut settings = Settings::new(path.clone(), true);
        assert_eq!(settings.read_with_windows_diagnostics(true), Level::Off);
        fs::remove_dir(&path).unwrap();
        fs::write(&path, r#"{"enabled":true,"level":"verbose"}"#).unwrap();
        assert_eq!(settings.refresh(), Some(Level::Verbose));
        fs::remove_file(path).unwrap();
        assert_eq!(settings.refresh(), Some(Level::Off));
    }

    #[test]
    fn windows_diagnostics_raises_info_without_overriding_disabled_settings() {
        let dir = TempDir::new();
        let path = dir.0.join("runtime-log.json");
        let mut settings = Settings::new(path.clone(), false);
        assert_eq!(settings.read_with_windows_diagnostics(false), Level::Info);
        assert_eq!(settings.read_with_windows_diagnostics(true), Level::Verbose);
        for (contents, expected) in [
            (r#"{"enabled":true,"level":"info"}"#, Level::Verbose),
            (r#"{"enabled":true,"level":"verbose"}"#, Level::Verbose),
            (r#"{"enabled":false,"level":"info"}"#, Level::Off),
            (r#"{"enabled":false,"level":"verbose"}"#, Level::Off),
            (r#"{"enabled":true,"level":"invalid"}"#, Level::Off),
            ("invalid json", Level::Off),
        ] {
            fs::write(&path, contents).unwrap();
            assert_eq!(settings.read_with_windows_diagnostics(true), expected);
        }
    }

    #[test]
    fn histogram_drains_counts_percentiles_and_max() {
        let histogram = DurationHistogram::new();
        for _ in 0..95 {
            histogram.record(1.0);
        }
        for _ in 0..5 {
            histogram.record(80.0);
        }
        histogram.record(f64::NAN);
        let data = histogram.take().unwrap();
        assert_eq!(data["n"], 100);
        assert_eq!(data["p50"], 1.0);
        assert_eq!(data["p95"], 1.0);
        assert_eq!(data["max"], 80.0);
        assert!(histogram.take().is_none());
    }

    #[test]
    fn key_stats_schema_change_drains_under_old_schema() {
        let mut stats = KeyStats::new();
        let mut events = Vec::new();
        stats.record_engine("old", 1.0, |ev, kv| events.push((ev.to_owned(), kv)));
        stats.e2e.record(3.0);
        stats.record_engine("new", 2.0, |ev, kv| events.push((ev.to_owned(), kv)));
        assert_eq!(events.len(), 2);
        assert_eq!(events[0].0, "process_key");
        assert_eq!(events[1].0, "keystroke");
        for (_, data) in &events {
            assert_eq!(data["schema"], "old");
            assert_eq!(data["n"], 1);
        }
        assert_eq!(events[0].1["max"], 1.0);
        assert_eq!(events[1].1["max"], 3.0);
        stats.drain(|ev, kv| events.push((ev.to_owned(), kv)));
        assert_eq!(events.len(), 3);
        assert_eq!(events[2].1["schema"], "new");
        assert_eq!(events[2].1["n"], 1);
        assert_eq!(events[2].1["max"], 2.0);
    }

    #[test]
    fn staged_keystrokes_drain_with_their_schema_and_finer_buckets() {
        let mut stats = KeyStats::new();
        let mut events = Vec::new();
        for ms in [11.0, 15.0, 21.0] {
            stats.record_stages("old", 30.0, [ms, 1.0, 2.0, 3.0], |_, kv| events.push(kv));
        }
        for _ in 0..100 {
            stats.record_stages("new", 2.0, [1.0, 0.5, 0.5, f64::NAN], |_, kv| events.push(kv));
        }
        assert_eq!(events.len(), 2);
        assert_eq!(events[0]["schema"], "old");
        assert_eq!(events[0]["stages"]["ffi"]["n"], 3);
        assert_eq!(events[0]["stages"]["ffi"]["buckets"][6], 1);
        assert_eq!(events[0]["stages"]["ffi"]["buckets"][8], 1);
        assert_eq!(events[1]["schema"], "new");
        assert_eq!(events[1]["n"], 100);
        assert!(events[1]["stages"].get("panel_update").is_none());
    }

    #[test]
    fn key_stats_discards_samples_without_schema() {
        let mut stats = KeyStats::new();
        let mut events = Vec::new();
        stats.record_engine("", 1.0, |ev, kv| events.push((ev.to_owned(), kv)));
        stats.e2e.record(3.0);
        stats.drain(|ev, kv| events.push((ev.to_owned(), kv)));
        assert!(events.is_empty());
        assert_eq!(stats.keys, 0);
        assert!(stats.engine.take().is_none());
        assert!(stats.e2e.take().is_none());

        stats.e2e.record(5.0);
        stats.record_engine("schema", 2.0, |ev, kv| events.push((ev.to_owned(), kv)));
        stats.e2e.record(4.0);
        stats.drain(|ev, kv| events.push((ev.to_owned(), kv)));
        assert_eq!(events.len(), 2);
        for (_, data) in &events {
            assert_eq!(data["schema"], "schema");
            assert_eq!(data["n"], 1);
        }
        assert_eq!(events[0].1["max"], 2.0);
        assert_eq!(events[1].1["max"], 4.0);
    }

    #[test]
    fn key_stats_drained_buckets_sum_to_count() {
        let mut stats = KeyStats::new();
        let mut events = Vec::new();
        for ms in 0..100 {
            stats.record_engine("schema", f64::from(ms), |_, kv| events.push(kv));
            stats.e2e.record(f64::from(ms) * 2.0);
        }
        assert_eq!(events.len(), 2);
        for data in events {
            let sum: u64 = data["buckets"]
                .as_array()
                .unwrap()
                .iter()
                .map(|count| count.as_u64().unwrap())
                .sum();
            assert_eq!(sum, data["n"].as_u64().unwrap());
        }
    }

    #[test]
    fn utc_format_handles_epoch_leap_day_and_milliseconds() {
        assert_eq!(utc_timestamp(UNIX_EPOCH), "1970-01-01T00:00:00.000Z");
        assert_eq!(
            utc_timestamp(UNIX_EPOCH + Duration::from_millis(1709251199123)),
            "2024-02-29T23:59:59.123Z"
        );
    }

    #[cfg(unix)]
    #[test]
    fn directory_and_file_permissions_are_private() {
        use std::os::unix::fs::PermissionsExt;
        let dir = TempDir::new();
        let writer = LogFile::new(dir.file(), String::new()).unwrap();
        assert_eq!(
            fs::metadata(dir.file().parent().unwrap())
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o700
        );
        assert_eq!(
            fs::metadata(writer.path).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }

    #[test]
    fn sanitize_error_reason_table() {
        let sensitive_cases: &[(&str, Option<&str>, &[&str])] = &[
            // Round 1 examples
            (
                "HTTP 401: Authorization: Bearer topsecret123",
                Some("/Users/alice"),
                &["topsecret123"],
            ),
            (
                "Authorization: Basic dXNlcjpwYXNz\nnext-detail",
                Some("/Users/alice"),
                &["dXNlcjpwYXNz"],
            ),
            (
                "Authorization: CustomScheme secret1 secret2",
                Some("/Users/alice"),
                &["secret1", "secret2"],
            ),
            (
                "Bearer  double-space-secret",
                Some("/Users/alice"),
                &["double-space-secret"],
            ),
            (
                "Basic   triple-space-secret",
                Some("/Users/alice"),
                &["triple-space-secret"],
            ),
            (
                "open file:///Users/bob/secret.zip failed",
                Some("/Users/alice"),
                &["bob", "secret.zip"],
            ),
            (
                "open /users/alice smith/Library/KeyTao/a.json failed",
                Some("/Users/Alice Smith"),
                &["alice", "smith"],
            ),
            (
                r"open C:\users\alice smith\AppData\Local\KeyTao\a.json failed",
                Some(r"C:\Users\Alice Smith"),
                &["alice", "smith"],
            ),
            (
                "open /home/charlie/.local/share/keytao failed",
                Some("/Users/alice"),
                &["charlie"],
            ),
            // Round 2 examples
            (
                "HTTP 407 Proxy-Authorization: Basic dXNlcjpwYXNz",
                Some("/Users/alice"),
                &["dXNlcjpwYXNz"],
            ),
            (
                "HTTP 407 Proxy-Authorization: Bearer topsecret123",
                Some("/Users/alice"),
                &["topsecret123"],
            ),
            (
                "header authorization=Bearer topsecret123 failed",
                Some("/Users/alice"),
                &["topsecret123"],
            ),
            (
                "HTTP 401 Cookie: a=1; session=supersecret999; other=2",
                Some("/Users/alice"),
                &["supersecret999"],
            ),
            (
                "open /Users/Alice Marie Smith/Library/KeyTao/a.json failed",
                None,
                &["alice", "marie", "smith"],
            ),
            (
                "open file:///Users/Alice Marie Smith/secret.zip failed",
                None,
                &["alice", "marie", "smith"],
            ),
            ("cannot read /Users/Alice Smith", None, &["alice", "smith"]),
            (
                r"home dir C:\Users\Alice Smith",
                None,
                &["alice", "smith"],
            ),
            (
                r"access \\fileserver\Alice Smith denied",
                None,
                &["fileserver", "alice", "smith"],
            ),
            (
                "open file:///Users/(work)alice/secret.zip failed",
                None,
                &["alice", "secret.zip"],
            ),
            (
                "open file:///Users/alice/PrivateNotes.txt failed",
                Some("/Users/alice"),
                &["alice"],
            ),
            // URLs and remaining secret markers
            (
                "GET https://user:pass@dl.example.com/a.zip?sig=topsecret failed",
                Some("/Users/alice"),
                &["user", "pass", "topsecret"],
            ),
            (
                "GET https://dl.example.com/a.zip?sig=topsecret#frag failed",
                Some("/Users/alice"),
                &["topsecret", "frag"],
            ),
            (
                "HTTP 401 token=xyz987 password=pw1 passwd=pw2 api-key=k1 api_key=k2 apikey=k3 signature=s1",
                Some("/Users/alice"),
                &["xyz987", "pw1", "pw2", "k1", "k2", "k3", "s1"],
            ),
        ];
        for &(raw, home, forbidden) in sensitive_cases {
            let out = sanitize_error_reason(raw, home);
            let lower = out.to_ascii_lowercase();
            for &bad in forbidden {
                assert!(
                    !lower.contains(bad),
                    "leaked `{bad}` in `{out}` for input `{raw}`"
                );
            }
        }
        assert_eq!(
            sanitize_error_reason(
                "GET https://dl.example.com/a.zip?sig=topsecret#frag failed",
                Some("/Users/alice"),
            ),
            "GET https://dl.example.com/a.zip failed"
        );
        assert_eq!(
            sanitize_error_reason(
                r"open C:/Users/Alice/AppData/a.json and C:\Users\Alice\b.json",
                Some(r"C:\Users\Alice"),
            ),
            r"open ~/AppData/a.json and ~\b.json"
        );
        assert_eq!(sanitize_error_reason(&"x".repeat(200), None).chars().count(), 128);

        // Normal reasons must stay complete.
        assert_eq!(
            sanitize_error_reason(
                "万象发布包包含不支持的文件：lua/data/predict.userdb.txt",
                Some("/Users/alice"),
            ),
            "万象发布包包含不支持的文件：lua/data/predict.userdb.txt"
        );
        assert_eq!(
            sanitize_error_reason(
                "/Users/alice/Library/KeyTao/packages/wanxiang.yaml: No such file or directory (os error 2)",
                Some("/Users/alice"),
            ),
            "~/Library/KeyTao/packages/wanxiang.yaml: No such file or directory (os error 2)"
        );
        assert_eq!(
            sanitize_error_reason(
                "/usr/share/rime-data/default.yaml: No such file or directory (os error 2)",
                Some("/Users/alice"),
            ),
            "/usr/share/rime-data/default.yaml: No such file or directory (os error 2)"
        );
    }

    #[test]
    fn app_operation_cancelled_errors_are_not_logged_as_failures() {
        let mut emitted = Vec::new();
        for cancel in [
            DOWNLOAD_CANCELLED,
            MACOS_INSTALL_AUTH_CANCELLED,
            WINDOWS_INSTALL_AUTH_CANCELLED,
            LINUX_INSTALL_AUTH_CANCELLED,
            "已取消 Linux 安装授权：\nRequest dismissed",
        ] {
            let mut op = AppOperation {
                op: "cancel_probe_op",
                calls: 1,
                started: Instant::now(),
                before: None,
                failed: false,
            };
            AppOperation::record_failure_with(
                Some(&mut op),
                &cancel,
                Some("/Users/alice"),
                true,
                |reason| emitted.push(reason),
            );
            assert!(!op.failed, "cancelled operation must keep ok=true for {cancel}");
            // Prevent Drop from touching global logger
            std::mem::forget(op);
        }
        assert!(
            emitted.is_empty(),
            "cancelled operations must not emit app_operation_failed: {emitted:?}"
        );
    }

    #[test]
    fn app_operation_failure_writes_sanitized_reason_to_log() {
        let dir = TempDir::new();
        let logger = Arc::new(local_logger());
        let handle = logger
            .start(dir.0.clone(), "desktop-app".into(), None, |root| {
                Some(root.join("log"))
            })
            .unwrap();
        let path = dir.0.join("log/keytao-desktop-app.log");
        let deadline = Instant::now() + Duration::from_secs(2);
        while !path.exists() && Instant::now() < deadline {
            std::thread::yield_now();
        }
        let reason = sanitize_error_reason(
            "读取 /Users/alice/private.zip 失败 Bearer my-secret-token",
            Some("/Users/alice"),
        );
        let mut kv = Map::new();
        kv.insert("op".into(), "install_wanxiang_package".into());
        kv.insert("reason".into(), reason.into());
        logger.event(
            Level::Info,
            "error",
            "app_operation_failed",
            Some(12.3),
            kv,
        );
        logger.flush(Duration::from_secs(2));
        logger.disable();
        handle.join().unwrap();

        let content = fs::read_to_string(path).unwrap();
        let lines: Vec<Value> = content
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        let failed = lines
            .iter()
            .find(|line| line["ev"] == "app_operation_failed")
            .expect("app_operation_failed event written");
        assert_eq!(failed["cat"], "error");
        assert_eq!(failed["op"], "install_wanxiang_package");
        let logged_reason = failed["reason"].as_str().unwrap();
        assert!(!logged_reason.contains("alice"));
        assert!(!logged_reason.contains("my-secret-token"));
        assert!(logged_reason.contains("~/private.zip"));
        assert!(logged_reason.contains("<redacted>"));
    }
}
#[test]
fn desktop_app_executables_have_a_separate_log() {
    for (os, exe, expected) in [
        ("macos", "KeyTao.app/Contents/MacOS/KeyTao", "desktop-app"),
        (
            "macos",
            "KeyTaoIME.app/Contents/MacOS/KeyTaoIME",
            "macos-ime",
        ),
        ("windows", "KeyTao-App.exe", "desktop-app"),
        ("windows", "keytao-windows-ime-server.exe", "windows-ime"),
        ("linux", "keytao-app", "desktop-app"),
        ("linux", "keytao-linux-ime", "linux-ime"),
        ("ios", "KeyTao.app/KeyTao", "ios-ime"),
    ] {
        assert_eq!(executable_tag(os, Some(Path::new(exe))), expected);
    }
    assert_eq!(executable_tag("macos", None), "macos-ime");
}

#[test]
fn app_operation_throttle_is_per_operation() {
    let now = Instant::now();
    let mut starts = HashMap::new();
    assert_eq!(reserve_operation(&mut starts, "deploy", now), Some(1));
    assert_eq!(reserve_operation(&mut starts, "deploy", now), None);
    assert_eq!(reserve_operation(&mut starts, "install", now), Some(1));
    assert_eq!(
        reserve_operation(&mut starts, "deploy", now + APP_OPERATION_INTERVAL),
        Some(3)
    );
}

#[cfg(any(target_os = "macos", target_os = "windows", target_os = "linux"))]
#[test]
fn reads_current_and_lifetime_process_memory() {
    let sample = memory::snapshot().unwrap();
    assert!(sample.current > 0);
    assert!(sample.peak.unwrap() > 0);
    assert!(memory::mem_class_mb().unwrap() > 0);
}
