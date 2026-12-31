#![cfg(not(target_os = "android"))]

#[cfg(target_os = "macos")]
mod voice;
#[cfg(target_os = "macos")]
pub use voice::*;

#[cfg(target_os = "ios")]
mod handwriting;
#[cfg(target_os = "ios")]
pub use handwriting::*;

use std::ffi::CStr;
use std::ffi::CString;
use std::os::raw::c_char;
use std::os::raw::c_void;
use std::panic::AssertUnwindSafe;
use std::path::{Path, PathBuf};
use std::sync::{
    Arc, Mutex, MutexGuard, PoisonError, RwLock, RwLockReadGuard, RwLockWriteGuard, TryLockError,
};

use keytao_core::{
    key_policy, DeploymentState, EngineCapabilities, ImeRuntime, ImeRuntimeSession, ImeState,
    InputContextPolicy, KeyProcessResult, ReloadStamp,
};
use keytao_theme::{
    resolve_theme_from_paths, resolve_theme_from_paths_with_system_scheme, resolved_theme_json,
    EffectiveColorScheme, ThemeResolver,
};

// ── Module-level runtime ─────────────────────────────────────────────────────

struct Global {
    initialized: bool,
    /// The directories the runtime was initialized for, so that a repeated
    /// keytao_init() for the same ones is recognized as a no-op.
    dirs: Option<InitDirs>,
    runtime: Option<ImeRuntime>,
    focused: Option<ImeRuntimeSession>,
    /// Optional frontend-supplied folder for `.keytao-input-habits` (Small 6).
    input_habits_dir: Option<PathBuf>,
}

#[derive(Clone, PartialEq, Eq)]
struct InitDirs {
    user: PathBuf,
    shared: String,
}

/// Everything the exported functions read out of before they call keytao-core.
///
/// It is only ever held for as long as a field copy takes: a call that kept it
/// across a keytao-core call would hold every other export up for the length of
/// a deployment, and a panic in there would poison the lock the whole library
/// depends on. Handles and runtimes are cloned out, and the clone is what the
/// core call runs on.
static GLOBAL: Mutex<Global> = Mutex::new(Global {
    initialized: false,
    dirs: None,
    runtime: None,
    focused: None,
    input_habits_dir: None,
});

type StateCallback = (extern "C" fn(*mut c_void), usize);
static STATE_CALLBACK: Mutex<Option<StateCallback>> = Mutex::new(None);
static CUSTOM_PREDICTION_PROVIDER: Mutex<Option<Arc<CustomPredictionProvider>>> = Mutex::new(None);

type PredictFn = unsafe extern "C" fn(*const c_char, *mut c_void) -> *mut c_char;
type FreePredictionFn = unsafe extern "C" fn(*mut c_char);
type CancelPredictionFn = unsafe extern "C" fn(*mut c_void);

static CUSTOM_PREDICTION_CANCEL: Mutex<Option<(CancelPredictionFn, usize)>> = Mutex::new(None);

struct CustomPredictionProvider {
    predict: PredictFn,
    free: FreePredictionFn,
    context: usize,
}

impl keytao_core::PredictionProvider for CustomPredictionProvider {
    fn predict(
        &self,
        request: &keytao_core::PredictionRequest,
    ) -> Result<Vec<keytao_core::PredictionItem>, String> {
        self.predict_cancellable(request, &keytao_core::PredictionCancel::new())
    }

    fn predict_cancellable(
        &self,
        request: &keytao_core::PredictionRequest,
        cancel: &keytao_core::PredictionCancel,
    ) -> Result<Vec<keytao_core::PredictionItem>, String> {
        if cancel.is_cancelled() {
            return Ok(Vec::new());
        }
        if let Some((cancel_fn, cancel_ctx)) = *lock_ignore_poison(&CUSTOM_PREDICTION_CANCEL) {
            cancel.on_cancel(move || unsafe {
                cancel_fn(std::ptr::with_exposed_provenance_mut(cancel_ctx));
            });
        }
        if cancel.is_cancelled() {
            return Ok(Vec::new());
        }
        let mut payload = serde_json::json!({"context": request.context});
        if !request.habits.is_empty() {
            payload["habits"] = serde_json::json!(request.habits);
        }
        if let Some(composing) = &request.composing {
            let mut obj = serde_json::json!({
                "input": composing.input,
                "candidates": composing.candidates,
            });
            if let Some(preedit) = composing.preedit.as_deref() {
                obj["preedit"] = serde_json::json!(preedit);
            }
            if let Some(prefix) = composing.selected_prefix.as_deref() {
                obj["selectedPrefix"] = serde_json::json!(prefix);
            }
            payload["composing"] = obj;
        }
        let payload = CString::new(payload.to_string()).map_err(|e| e.to_string())?;
        let raw = unsafe {
            (self.predict)(
                payload.as_ptr(),
                std::ptr::with_exposed_provenance_mut(self.context),
            )
        };
        if raw.is_null() {
            return Ok(Vec::new());
        }
        let items = serde_json::from_slice(unsafe { CStr::from_ptr(raw) }.to_bytes());
        unsafe { (self.free)(raw) };
        if cancel.is_cancelled() {
            return Ok(Vec::new());
        }
        items.map_err(|_| "Invalid custom prediction response".into())
    }
}

struct DeploymentStatus {
    root: PathBuf,
    state: DeploymentState,
    hint: Option<&'static str>,
}

static DEPLOYMENT_STATUS: Mutex<Option<DeploymentStatus>> = Mutex::new(None);

fn update_deployment_status(
    root: &Path,
    update: impl FnOnce(&mut DeploymentState),
) -> Option<&'static str> {
    let mut status = lock_ignore_poison(&DEPLOYMENT_STATUS);
    if status.as_ref().is_none_or(|status| status.root != root) {
        let mut state = DeploymentState::default();
        state.hint(root);
        *status = Some(DeploymentStatus {
            root: root.to_path_buf(),
            state,
            hint: None,
        });
    }
    let status = status.as_mut().unwrap();
    update(&mut status.state);
    status.hint = status.state.hint(root);
    status.hint
}

/// Serializes keytao_init(). Frontends do initialize concurrently — iOS runs a
/// synchronous and an asynchronous startup path against the same engine — and
/// two inits interleaving would install one init's runtime under the other's
/// session. Taken before `SESSION_EPOCH` and `GLOBAL`, never while holding one.
static INIT_LOCK: Mutex<()> = Mutex::new(());

/// Which generation of handles keytao_create_session() is currently handing
/// out. It is bumped whenever keytao_init() switched librime to different
/// directories: sessions created before that point belong to a librime instance
/// that no longer exists, so they stop answering instead of composing against
/// the wrong deployment.
///
/// The counter is behind an `RwLock` rather than an atomic because a check on
/// its own would only be advisory: a call that read the epoch just before a
/// switch would still walk into keytao-core and have its engine rebuilt on the
/// new deployment. Every session call holds it for reading for as long as it is
/// inside keytao-core and keytao_init() bumps it under the write guard, so a
/// retired handle can never be in flight while librime goes down.
///
/// Lock order: `INIT_LOCK` → `SESSION_EPOCH` → `GLOBAL` → keytao-core. Nothing
/// may take `SESSION_EPOCH` while holding `GLOBAL` or a keytao-core lock.
/// `RELOAD_SIGNAL`, `THEME_SOURCES` and `UI_CAPABILITIES` are leaves: they are
/// never held while any of the above is.
static SESSION_EPOCH: RwLock<u64> = RwLock::new(0);

/// The reload signal keytao_init() installed for the directories it brought up,
/// plus the signature of the deployment that is currently in memory.
///
/// It sits outside `GLOBAL` because checking it stats and reads a file: a stamp
/// poll on a timer thread must not be able to hold a key up behind a disk read.
static RELOAD_SIGNAL: Mutex<Option<ReloadSignal>> = Mutex::new(None);

struct ReloadSignal {
    path: PathBuf,
    /// Signature of the stamp the deployment in memory was loaded for. `None`
    /// means nothing has ever been loaded for this signal.
    loaded: Option<String>,
}

impl ReloadSignal {
    /// The deployment keytao_init() is about to load is the one on disk now, so
    /// a stamp that already exists is not a request to reload again right away.
    fn new(user_dir: &Path) -> Self {
        let path = ReloadStamp::path(user_dir);
        let loaded = ReloadStamp::signature_at(&path);
        Self { path, loaded }
    }
}

struct SessionHandle {
    session: ImeRuntimeSession,
    epoch: u64,
}

impl SessionHandle {
    fn new(session: ImeRuntimeSession, epoch: u64) -> Self {
        session.set_state_callback(Some(Arc::new(|| {
            let callback = *lock_ignore_poison(&STATE_CALLBACK);
            if let Some((callback, ctx)) = callback {
                callback(std::ptr::with_exposed_provenance_mut(ctx));
            }
        })));
        Self { session, epoch }
    }
}

/// A handle that is still current, plus the read guard that keeps keytao_init()
/// from retiring it while the call below is inside keytao-core.
struct ActiveSession<'a> {
    handle: &'a SessionHandle,
    _epoch: RwLockReadGuard<'a, u64>,
}

impl std::ops::Deref for ActiveSession<'_> {
    type Target = SessionHandle;

    fn deref(&self) -> &SessionHandle {
        self.handle
    }
}

/// Poisoning must not outlive the call that caused it: [`guard`] already
/// contained the panic and returned a failure to the caller, and refusing every
/// later call would leave the user without an input method until the process
/// restarts.
fn lock_ignore_poison<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn read_ignore_poison<T>(lock: &RwLock<T>) -> RwLockReadGuard<'_, T> {
    lock.read().unwrap_or_else(PoisonError::into_inner)
}

fn write_ignore_poison<T>(lock: &RwLock<T>) -> RwLockWriteGuard<'_, T> {
    lock.write().unwrap_or_else(PoisonError::into_inner)
}

/// Create a session, giving a lost directory race one more chance.
///
/// keytao-core brings librime up for the runtime's own directories before it
/// creates a session and only reports this failure when something switched
/// librime again in the window in between, so the answer is to ask a second
/// time rather than to hand the frontend a null handle. A second failure is
/// reported: retrying past that would be a loop against whoever keeps
/// switching.
fn create_session_retrying_a_switch(runtime: &ImeRuntime) -> Result<ImeRuntimeSession, String> {
    retry_once_on_directory_switch(|| runtime.create_session())
}

fn retry_once_on_directory_switch<T>(attempt: impl Fn() -> Result<T, String>) -> Result<T, String> {
    match attempt() {
        Err(e) if librime_switched_directories(&e) => attempt(),
        result => result,
    }
}

/// Whether keytao-core refused because librime is up for a different pair of
/// data directories. keytao-core reports its failures as strings, so the
/// message is the only thing there is to recognize it by.
fn librime_switched_directories(error: &str) -> bool {
    error.contains("other data directories")
}

/// Theme sources for the JSON state helpers plus the resolver built from them.
/// Holding a resolver (instead of the raw paths) keeps the key path free of
/// YAML parsing and disk reads: it only re-reads when the theme files change.
struct ThemeSources {
    default_theme_path: Option<PathBuf>,
    user_theme_path: Option<PathBuf>,
    /// Color scheme the platform observed, so the IME process never has to probe
    /// the system for it. `None` falls back to keytao-theme's own detection.
    system_scheme: Option<EffectiveColorScheme>,
    resolver: ThemeResolver,
}

impl ThemeSources {
    fn new(
        default_theme_path: Option<PathBuf>,
        user_theme_path: Option<PathBuf>,
        system_scheme: Option<EffectiveColorScheme>,
    ) -> Self {
        Self {
            resolver: ThemeResolver::with_system_scheme(
                default_theme_path.clone(),
                user_theme_path.clone(),
                system_scheme,
            ),
            default_theme_path,
            user_theme_path,
            system_scheme,
        }
    }
}

static THEME_SOURCES: Mutex<Option<ThemeSources>> = Mutex::new(None);

/// What the frontend can render, declared through keytao_set_ui_capabilities().
/// `None` keeps the soft-keyboard shape the JSON API has always produced.
static UI_CAPABILITIES: Mutex<Option<keytao_theme::UiCapabilities>> = Mutex::new(None);

fn current_ui_capabilities() -> keytao_theme::UiCapabilities {
    if let Some(capabilities) = lock_ignore_poison(&UI_CAPABILITIES).as_ref() {
        return capabilities.clone();
    }
    // A candidate bar above a soft keyboard cannot go vertical.
    keytao_theme::UiCapabilities {
        supports_vertical: false,
        ..keytao_theme::UiCapabilities::full_custom()
    }
}

// ── Panic boundary ────────────────────────────────────────────────────────────

/// Run `body` and turn a panic into `default`.
///
/// Unwinding out of an `extern "C"` function aborts the process, which for an
/// input method means the frontend disappears mid-typing, so every exported
/// function funnels through here.
fn guard<T>(name: &str, default: T, body: impl FnOnce() -> T) -> T {
    let started =
        (!matches!(
            name,
            "keytao_log_enabled"
                | "keytao_log_event"
                | "keytao_log_keystroke"
                | "keytao_log_keystroke_stages"
                | "keytao_log_drain_key_stats"
                | "keytao_log_flush"
        ) && keytao_core::runtime_log::enabled(keytao_core::runtime_log::Level::Verbose))
        .then(std::time::Instant::now);
    match std::panic::catch_unwind(AssertUnwindSafe(body)) {
        Ok(value) => {
            if let Some(started) = started {
                let _ = std::panic::catch_unwind(AssertUnwindSafe(|| {
                    keytao_core::rt_log!(
                        keytao_core::runtime_log::Level::Verbose,
                        "rime",
                        "ffi",
                        dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                        fn = name
                    );
                }));
            }
            value
        }
        Err(payload) => {
            let message = panic_message(&payload);
            let _ = std::panic::catch_unwind(AssertUnwindSafe(|| {
                keytao_core::rt_log!(
                    keytao_core::runtime_log::Level::Info,
                    "error",
                    "ffi_panic",
                    fn = name,
                    msg = message
                );
            }));
            log_error(format_args!("{name}: panicked: {message}"));
            default
        }
    }
}

/// Report an error the way an ABI boundary has to: without a way to unwind.
///
/// `eprintln!` panics when the write fails, and reporting happens after
/// [`guard`] already caught one panic, outside its `catch_unwind`. A closed or
/// full stderr would turn the log line itself into the panic that crosses
/// `extern "C"` and aborts the process, so io errors are dropped and a panic
/// from formatting is caught by a boundary of its own.
fn log_error(args: std::fmt::Arguments<'_>) {
    let _ = std::panic::catch_unwind(AssertUnwindSafe(|| {
        use std::io::Write;
        let mut stderr = std::io::stderr().lock();
        let _ = stderr.write_fmt(args);
        let _ = stderr.write_all(b"\n");
    }));
}

fn panic_message(payload: &Box<dyn std::any::Any + Send>) -> &str {
    if let Some(message) = payload.downcast_ref::<&'static str>() {
        message
    } else if let Some(message) = payload.downcast_ref::<String>() {
        message.as_str()
    } else {
        "unknown panic"
    }
}

// ── Public C API ──────────────────────────────────────────────────────────────

/// Whether a runtime log level is enabled (0 = off, 1 = info, 2 = verbose).
/// Invalid levels are disabled.
#[no_mangle]
pub extern "C" fn keytao_log_enabled(level: i32) -> bool {
    guard("keytao_log_enabled", false, || {
        let level = match level {
            1 => keytao_core::runtime_log::Level::Info,
            2 => keytao_core::runtime_log::Level::Verbose,
            _ => return false,
        };
        keytao_core::runtime_log::enabled(level)
    })
}

/// Record a runtime event. `dur_ms` may be NaN to omit the duration;
/// `kv_json` may be null, otherwise it must be a UTF-8 JSON object.
/// `cat` and `ev` must be non-null, null-terminated UTF-8 strings.
/// Fields must contain only metadata, never typed, candidate or committed text.
#[no_mangle]
pub extern "C" fn keytao_log_event(
    level: i32,
    cat: *const c_char,
    ev: *const c_char,
    dur_ms: f64,
    kv_json: *const c_char,
) {
    guard("keytao_log_event", (), || {
        let level = match level {
            1 => keytao_core::runtime_log::Level::Info,
            2 => keytao_core::runtime_log::Level::Verbose,
            _ => return,
        };
        if !keytao_core::runtime_log::enabled(level) {
            return;
        }
        let (Ok(cat), Ok(ev)) = (c_string_arg(cat, "cat"), c_string_arg(ev, "ev")) else {
            return;
        };
        let kv = if kv_json.is_null() {
            serde_json::Map::new()
        } else {
            let Ok(json) = c_string_arg(kv_json, "kv_json") else {
                return;
            };
            let Ok(kv) = serde_json::from_str::<serde_json::Map<String, serde_json::Value>>(&json)
            else {
                return;
            };
            kv
        };
        keytao_core::runtime_log::log_event(
            level,
            &cat,
            &ev,
            (!dur_ms.is_nan()).then_some(dur_ms),
            kv,
        );
    });
}

#[no_mangle]
pub extern "C" fn keytao_log_keystroke(ms: f64) {
    guard("keytao_log_keystroke", (), || {
        keytao_core::runtime_log::record_keystroke(ms);
    });
}

#[no_mangle]
pub unsafe extern "C" fn keytao_log_keystroke_stages(
    schema: *const c_char,
    ms: f64,
    ffi_ms: f64,
    decode_ms: f64,
    client_ms: f64,
    panel_ms: f64,
) {
    guard("keytao_log_keystroke_stages", (), || {
        if schema.is_null() {
            return;
        }
        if let Ok(schema) = unsafe { CStr::from_ptr(schema) }.to_str() {
            keytao_core::runtime_log::record_keystroke_stages(
                schema,
                ms,
                [ffi_ms, decode_ms, client_ms, panel_ms],
            );
        }
    });
}

#[no_mangle]
pub extern "C" fn keytao_log_drain_key_stats() {
    guard("keytao_log_drain_key_stats", (), || {
        keytao_core::runtime_log::drain_key_stats();
    });
}

/// Wait up to `timeout_ms` for queued runtime log events to be written, without fsync.
#[no_mangle]
pub extern "C" fn keytao_log_flush(timeout_ms: u32) {
    guard("keytao_log_flush", (), || {
        keytao_core::runtime_log::flush_blocking(std::time::Duration::from_millis(
            timeout_ms as u64,
        ));
    });
}

/// Run the macOS executable's `--deploy` entry without initializing a session.
/// Terminates the process without running librime's static destructors.
#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn keytao_run_deploy_child_main() -> ! {
    let code = guard("keytao_run_deploy_child_main", 1, || {
        keytao_core::deploy_child::run_deploy_child_main_with_prepare(|root| {
            keytao_app_core::package_migration::migrate_default_if_needed(
                root,
                Path::new(&keytao_core::default_shared_data_dir()),
            )
            .map(|_| ())
            .map_err(|error| error.to_string())
        })
    });
    keytao_core::deploy_child::exit_deploy_child(code)
}

/// Run the macOS executable's read-only `--preview-candidates` entry.
/// Terminates the process without running librime's static destructors.
#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn keytao_run_preview_child_main() -> ! {
    let code = guard("keytao_run_preview_child_main", 1, || {
        keytao_core::deploy_child::run_preview_child_main()
    });
    keytao_core::deploy_child::exit_deploy_child(code)
}

/// Atomically consume a Lua/script `.keytao-redeploy` trigger file if present.
#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn keytao_claim_redeploy_request() -> bool {
    guard("keytao_claim_redeploy_request", false, || {
        deployment_root()
            .is_some_and(|root| keytao_core::deploy_child::claim_redeploy_request(&root))
    })
}

/// Atomically consume a Lua `.keytao-action.json` trigger file, stage it for the
/// GUI app, and write its `keytao://ime/...` URL into `buf` (NUL-terminated).
#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn keytao_claim_lua_action_url(buf: *mut c_char, cap: usize) -> bool {
    guard("keytao_claim_lua_action_url", false, || {
        const QUICK_ADD_URL: &[u8] = b"keytao://ime/quick-add";
        if buf.is_null() || cap <= QUICK_ADD_URL.len() {
            return false;
        }
        let Some(root) = deployment_root() else {
            return false;
        };
        let Some(request) = keytao_core::deploy_child::claim_lua_action(&root) else {
            return false;
        };
        if keytao_core::lua_action::stage_quick_add_action(&root, &request).is_err() {
            return false;
        }
        let len = QUICK_ADD_URL.len();
        unsafe {
            std::ptr::copy_nonoverlapping(QUICK_ADD_URL.as_ptr(), buf as *mut u8, len);
            *buf.add(len) = 0;
        }
        true
    })
}

/// Queue a captured macOS menu action; only the wake-up URL leaves the input method.
#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn keytao_stage_candidate_word_action(request_json: *const c_char) -> bool {
    guard("keytao_stage_candidate_word_action", false, || {
        let Ok(json) = c_string_arg(request_json, "request_json") else {
            return false;
        };
        let Ok(request) = serde_json::from_str(&json) else {
            return false;
        };
        deployment_root().is_some_and(|root| {
            keytao_core::lua_action::stage_quick_add_action(&root, &request).is_ok()
        })
    })
}

/// Redeploy through the macOS executable itself, with a 600-second timeout.
/// Returns true only for a successful exit and a valid success protocol result.
#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn keytao_run_deploy_child() -> bool {
    guard("keytao_run_deploy_child", false, || {
        let result = std::env::current_exe()
            .map_err(|error| format!("cannot locate the input method executable: {error}"))
            .and_then(|exe| {
                keytao_core::deploy_child::run_deploy_child(
                    &exe,
                    std::time::Duration::from_secs(600),
                )
            })
            .and_then(|()| keytao_core::ReloadStamp::write_default().map(|_| ()));
        match result {
            Ok(()) => true,
            Err(error) => {
                if let Some(root) = deployment_root() {
                    update_deployment_status(&root, DeploymentState::failed);
                }
                log_error(format_args!("keytao_run_deploy_child: {error}"));
                false
            }
        }
    })
}

/// Read the enabled flag before an IME creates its process-wide runtime.
#[no_mangle]
pub extern "C" fn keytao_engine_enabled_at(user_dir: *const c_char) -> bool {
    guard("keytao_engine_enabled_at", true, || {
        c_string_arg(user_dir, "user_dir")
            .map(|user_dir| keytao_core::engine_choice::is_enabled(Path::new(&user_dir)))
            .unwrap_or(true)
    })
}

/// Read the installed offline speech model for the engine selected in
/// `<user_root>/keytao-ime.json` (iOS `user_root`, typically `<AppGroup>/keytao`,
/// with models stored beside it under `<AppGroup>/speech-models`; defaults to
/// SenseVoice when unset). Returns JSON `{"path","version"}` or null.
/// Free with `keytao_free_string()`.
#[no_mangle]
pub extern "C" fn keytao_speech_installed_model_json(user_root: *const c_char) -> *mut c_char {
    guard(
        "keytao_speech_installed_model_json",
        std::ptr::null_mut(),
        || {
            let Ok(user_root) = c_string_arg(user_root, "user_root") else {
                return std::ptr::null_mut();
            };
            let trimmed = user_root.trim();
            if trimmed.is_empty() {
                return std::ptr::null_mut();
            }
            let control_root = Path::new(trimmed);
            let models_root = keytao_core::speech_models::ios_models_dir(control_root);
            let Some(installed) = keytao_core::speech_models::read_selected(
                &models_root,
                control_root,
                keytao_core::ai_shortcuts::AiShortcutPlatform::Unsupported,
            ) else {
                return std::ptr::null_mut();
            };
            let payload = serde_json::json!({
                "path": installed.model_path.to_string_lossy(),
                "version": installed.version,
            });
            serde_json::to_string(&payload)
                .ok()
                .as_deref()
                .map_or(std::ptr::null_mut(), to_cstring)
        },
    )
}

/// Read resolved macOS AI shortcuts for `user_dir` as JSON.
/// Free with keytao_free_string().
#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn keytao_ai_shortcuts_json_at(user_dir: *const c_char) -> *mut c_char {
    guard("keytao_ai_shortcuts_json_at", std::ptr::null_mut(), || {
        let Ok(user_dir) = c_string_arg(user_dir, "user_dir") else {
            return std::ptr::null_mut();
        };
        let resolved = keytao_core::ai_shortcuts::resolve_ai_shortcuts_for_root(
            Path::new(&user_dir),
            keytao_core::ai_shortcuts::AiShortcutPlatform::MacOs,
        );
        serde_json::to_string(&resolved)
            .ok()
            .as_deref()
            .map_or(std::ptr::null_mut(), to_cstring)
    })
}

/// Initialize the Rime runtime. Must be called once before any other function.
/// Both `user_dir` and `shared_dir` must be non-null UTF-8 strings.
/// Returns true on success.
///
/// Calls are serialized. A repeat for the running directories keeps its
/// session unless an isolated reload is pending. Switching to different
/// control directories retires old handles, which must be recreated with
/// keytao_create_session().
#[no_mangle]
pub extern "C" fn keytao_init(user_dir: *const c_char, shared_dir: *const c_char) -> bool {
    guard("keytao_init", false, || {
        let user = match c_string_arg(user_dir, "user_dir") {
            Ok(value) => value,
            Err(e) => {
                log_error(format_args!("keytao_init: {e}"));
                return false;
            }
        };
        let shared = match c_string_arg(shared_dir, "shared_dir") {
            Ok(value) => value,
            Err(e) => {
                log_error(format_args!("keytao_init: {e}"));
                return false;
            }
        };
        #[cfg(target_os = "ios")]
        keytao_core::runtime_log::init(Path::new(&user), "ios-ime");
        #[cfg(not(target_os = "ios"))]
        keytao_core::runtime_log::init_for_engine(Path::new(&user));

        let _serialized = lock_ignore_poison(&INIT_LOCK);
        let dirs = InitDirs {
            user: PathBuf::from(&user),
            shared: shared.clone(),
        };
        update_deployment_status(&dirs.user, |_| {});
        let (previous, previous_runtime, same_ready_runtime) = {
            let g = lock_ignore_poison(&GLOBAL);
            (
                g.dirs.clone(),
                g.runtime.clone(),
                g.initialized && g.dirs.as_ref() == Some(&dirs),
            )
        };
        if same_ready_runtime
            && previous_runtime
                .as_ref()
                .is_some_and(ImeRuntime::is_initialized)
        {
            if stamp_changed_peek().is_some() {
                return reload_now(false)
                    || previous_runtime
                        .as_ref()
                        .is_some_and(ImeRuntime::is_initialized);
            }
            return true;
        }

        let switching = previous.as_ref().is_some_and(|previous| *previous != dirs);
        // No session call may be inside keytao-core while librime is taken down
        // and brought back up, so the whole rebuild runs under the write guard.
        // `GLOBAL` was released above: it is only ever taken below this lock.
        let mut epoch = write_ignore_poison(&SESSION_EPOCH);
        // A package switch during startup has to remain pending.
        let signal_at_start = ReloadSignal::new(&dirs.user);
        let habits_dir = lock_ignore_poison(&GLOBAL).input_habits_dir.clone();
        let mut runtime = ImeRuntime::with_dirs(user, shared).with_ime_host();
        if let Some(habits_dir) = habits_dir {
            runtime = runtime.with_habits_dir(habits_dir);
        }
        #[cfg(target_os = "macos")]
        if let Some(provider) = keytao_app_core::prediction::HttpPredictionProvider::for_macos() {
            runtime.set_prediction_provider(Some(Arc::new(provider)));
        }
        if let Err(e) = runtime.init_without_deploy() {
            log_error(format_args!("keytao_init: runtime init failed: {e}"));
            retire_unavailable_runtime(previous_runtime.as_ref(), &mut epoch);
            return false;
        }
        match create_session_retrying_a_switch(&runtime) {
            Ok(session) => drop(session),
            Err(e) => {
                log_error(format_args!(
                    "keytao_init: runtime.create_session failed: {e}"
                ));
                retire_unavailable_runtime(previous_runtime.as_ref(), &mut epoch);
                return false;
            }
        };
        if switching {
            // Validation failures leave the old librime untouched. Retire its
            // handles only once initialization really switched deployments.
            *epoch += 1;
            clear_global();
        }
        drop(epoch);

        // Reads the stamp, so it is built before the lock is taken.
        *lock_ignore_poison(&RELOAD_SIGNAL) = Some(signal_at_start);
        update_deployment_status(&dirs.user, |_| {});
        let provider = lock_ignore_poison(&CUSTOM_PREDICTION_PROVIDER);
        if let Some(provider) = provider.as_ref() {
            runtime.set_prediction_provider(Some(provider.clone()));
        }
        let mut g = lock_ignore_poison(&GLOBAL);
        g.initialized = true;
        g.dirs = Some(dirs);
        g.runtime = Some(runtime);
        true
    })
}

fn retire_unavailable_runtime(previous: Option<&ImeRuntime>, epoch: &mut u64) {
    if previous.is_some_and(|runtime| !runtime.is_initialized()) {
        *epoch += 1;
        clear_global();
    }
}

/// Forget the runtime and the reload signal, for when librime went
/// down under them. The pieces are dropped after the lock is released.
fn clear_global() {
    lock_ignore_poison(&RELOAD_SIGNAL).take();
    let (runtime, focused) = {
        let mut g = lock_ignore_poison(&GLOBAL);
        g.initialized = false;
        g.dirs = None;
        (g.runtime.take(), g.focused.take())
    };
    drop(focused);
    drop(runtime);
}

#[no_mangle]
pub extern "C" fn keytao_is_initialized() -> bool {
    guard("keytao_is_initialized", false, || {
        lock_ignore_poison(&GLOBAL).initialized
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_pool_generation() -> u64 {
    guard("keytao_session_pool_generation", u64::MAX, || {
        lock_ignore_poison(&GLOBAL)
            .runtime
            .as_ref()
            .map_or(u64::MAX, ImeRuntime::generation)
    })
}

/// Redeploy Rime data through the shared runtime. Every session created through
/// this library drops its engine first, so librime re-reads the deployment
/// instead of serving its cached config and dictionaries.
#[no_mangle]
pub extern "C" fn keytao_reload() -> bool {
    guard("keytao_reload", false, || reload_now(false))
}

fn reload_now(require_change: bool) -> bool {
    // A reload finalizes librime and brings it back up for the runtime it was
    // started from. Held for reading so that keytao_init() cannot switch to
    // other directories while this one is in flight: the reload would otherwise
    // finish by pointing librime back at the directories the switch just left,
    // and mark that deployment as loaded on top of it.
    let _epoch = read_ignore_poison(&SESSION_EPOCH);
    let runtime = {
        let g = lock_ignore_poison(&GLOBAL);
        if !g.initialized {
            return false;
        }
        let Some(runtime) = g.runtime.clone() else {
            return false;
        };
        runtime
    };

    let loading = begin_reload();

    match runtime.reload_without_deploy_changed() {
        Ok(changed) => {
            if let Some((path, signature)) = loading {
                mark_deployment_loaded(&path, signature);
            }
            changed || !require_change
        }
        Err(e) if e == keytao_core::PACKAGE_SWITCH_PENDING => false,
        Err(e) => {
            if !matches!(
                e.as_str(),
                "Rime deployment is busy" | "Rime generation changed"
            ) {
                if let Some(root) = deployment_root() {
                    update_deployment_status(&root, DeploymentState::failed);
                }
            }
            log_error(format_args!("keytao_reload: runtime reload failed: {e}"));
            false
        }
    }
}

/// Where keytao_init() installed the reload signal, copied out so that the stat
/// and read that follow happen without the lock held.
fn watched_stamp_path() -> Option<PathBuf> {
    lock_ignore_poison(&RELOAD_SIGNAL)
        .as_ref()
        .map(|signal| signal.path.clone())
}

/// Signature of the stamp the loaded deployment corresponds to, next to the
/// path it was read from.
fn loaded_deployment() -> Option<(PathBuf, Option<String>)> {
    lock_ignore_poison(&RELOAD_SIGNAL)
        .as_ref()
        .map(|signal| (signal.path.clone(), signal.loaded.clone()))
}

/// The stamp a reload that starts now is going to load, to be handed to
/// [`mark_deployment_loaded`] once it succeeded.
///
/// It has to be read *before* the reload: committing whatever is on disk
/// afterwards would mark a deployment that finished while the reload was
/// running as loaded, and the frontend would keep serving the old dictionaries
/// until the next deploy.
fn begin_reload() -> Option<(PathBuf, Option<String>)> {
    let path = watched_stamp_path()?;
    let signature = ReloadStamp::signature_at(&path);
    Some((path, signature))
}

/// Record `signature` as the deployment now in memory, unless keytao_init()
/// swapped the signal out for a different directory in the meantime.
fn mark_deployment_loaded(path: &Path, signature: Option<String>) {
    let mut signal = lock_ignore_poison(&RELOAD_SIGNAL);
    if let Some(signal) = signal.as_mut() {
        if signal.path == path {
            signal.loaded = signature;
        }
    }
}

/// Path of the reload signal inside `user_dir`, for frontends that watch the
/// file before keytao_init() has succeeded. Free with keytao_free_string().
#[no_mangle]
pub extern "C" fn keytao_reload_stamp_path_at(user_dir: *const c_char) -> *mut c_char {
    guard("keytao_reload_stamp_path_at", std::ptr::null_mut(), || {
        let Ok(user_dir) = c_string_arg(user_dir, "user_dir") else {
            return std::ptr::null_mut();
        };
        to_cstring(&ReloadStamp::path(&PathBuf::from(user_dir)).to_string_lossy())
    })
}

/// Report the stamp the current runtime has applied, including option-only changes.
#[no_mangle]
pub extern "C" fn keytao_loaded_reload_stamp_signature() -> *mut c_char {
    guard("keytao_loaded_reload_stamp_signature", std::ptr::null_mut(), || {
        loaded_deployment()
            .and_then(|(_, signature)| signature)
            .as_deref()
            .map_or(std::ptr::null_mut(), to_cstring)
    })
}

/// The pending reload request, without marking it as seen: the stamp path and
/// the signature that differs from what is loaded.
fn stamp_changed_peek() -> Option<(PathBuf, String)> {
    let (path, loaded) = loaded_deployment()?;
    // A missing stamp is not a reload request, so only an existing one that
    // differs from what was last loaded counts.
    let current = ReloadStamp::signature_at(&path)?;
    (loaded.as_deref() != Some(current.as_str())).then_some((path, current))
}

/// Reload when the app requested one, returning true only if a reload actually
/// ran. Cheap enough for a timer, but not for the key path: it stats a file.
#[no_mangle]
pub extern "C" fn keytao_reload_if_stamp_changed() -> bool {
    guard("keytao_reload_if_stamp_changed", false, || {
        // The request is only marked as seen once the reload really ran, so a
        // transient failure is retried on the next tick instead of swallowed.
        stamp_changed_peek().is_some() && reload_now(true)
    })
}

#[no_mangle]
pub extern "C" fn keytao_isolated_schema_state_at(
    user_dir: *const c_char,
    shared_dir: *const c_char,
) -> i32 {
    guard("keytao_isolated_schema_state_at", 0, || {
        let Ok(user_dir) = c_string_arg(user_dir, "user_dir") else {
            return 0;
        };
        let user_dir = Path::new(&user_dir);
        let shared_dir = optional_path_arg(shared_dir);
        let shared_dir = shared_dir.as_deref().unwrap_or(user_dir);
        #[cfg(target_os = "ios")]
        let selected_libjd_ready = (keytao_core::engine_choice::preferred(user_dir)
            == keytao_core::engine_choice::PackageEngine::LibjdEngine)
            .then(|| keytao_core::active_libjd_schema(user_dir).is_some());
        #[cfg(not(target_os = "ios"))]
        let selected_libjd_ready = None;
        isolated_keyboard_schema_state(selected_libjd_ready, || {
            keytao_core::isolated_ime_schema_state(user_dir, shared_dir)
        })
    })
}

fn isolated_keyboard_schema_state(
    selected_libjd_ready: Option<bool>,
    rime_state: impl FnOnce() -> Option<keytao_core::SchemaInstallState>,
) -> i32 {
    if selected_libjd_ready == Some(true) {
        return 2;
    }
    let allow_rime = selected_libjd_ready.is_none();
    match rime_state() {
        None if allow_rime => -1,
        None => 0,
        Some(state) if allow_rime && state.deployed => 2,
        Some(state) => i32::from(state.installed),
    }
}

fn deployment_root() -> Option<PathBuf> {
    let root = lock_ignore_poison(&GLOBAL)
        .dirs
        .as_ref()
        .map(|dirs| dirs.user.clone());
    root.or_else(|| {
        lock_ignore_poison(&DEPLOYMENT_STATUS)
            .as_ref()
            .map(|status| status.root.clone())
    })
}

/// Cached shared key gate, including failed initialization before a session exists.
#[no_mangle]
pub extern "C" fn keytao_deployment_blocks_input() -> bool {
    guard("keytao_deployment_blocks_input", false, || {
        lock_ignore_poison(&DEPLOYMENT_STATUS)
            .as_ref()
            .is_some_and(|status| status.state.blocks_input(&status.root))
    })
}

/// Whether the process currently holds a live usable input session for the active root.
#[no_mangle]
pub extern "C" fn keytao_has_usable_input_session() -> bool {
    guard("keytao_has_usable_input_session", false, || {
        deployment_root().is_some_and(|root| keytao_core::has_usable_input_session(&root))
    })
}

/// Release any idle background spare session (for example before system sleep).
#[no_mangle]
pub extern "C" fn keytao_release_spare_session() {
    guard("keytao_release_spare_session", (), || {
        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        if let Some(runtime) = lock_ignore_poison(&GLOBAL).runtime.clone() {
            runtime.release_spare_session();
        }
    });
}

/// Whether the deployment sentinel belongs to a live deployer. This reads the filesystem.
#[no_mangle]
pub extern "C" fn keytao_deployment_in_progress_at(user_dir: *const c_char) -> bool {
    guard("keytao_deployment_in_progress_at", false, || {
        c_string_arg(user_dir, "user_dir")
            .is_ok_and(|root| keytao_core::deployment_in_progress(Path::new(&root)))
    })
}

/// Read the scheme name and work stage for a keyboard options panel.
#[no_mangle]
pub extern "C" fn keytao_scheme_operation_progress_at(user_dir: *const c_char) -> *mut c_char {
    guard("keytao_scheme_operation_progress_at", std::ptr::null_mut(), || {
        c_string_arg(user_dir, "user_dir")
            .ok()
            .and_then(|root| keytao_core::scheme_operation_progress_message(Path::new(&root)))
            .as_deref()
            .map_or(std::ptr::null_mut(), to_cstring)
    })
}

/// Read the shared deployment hint off the key thread. Free with keytao_free_string().
/// Returns null once the transient hint expires.
#[no_mangle]
pub extern "C" fn keytao_deployment_hint() -> *mut c_char {
    guard("keytao_deployment_hint", std::ptr::null_mut(), || {
        let Some(root) = deployment_root() else {
            return std::ptr::null_mut();
        };
        DeploymentState::display_hint(&root, update_deployment_status(&root, |_| {}))
            .as_deref()
            .map(to_cstring)
            .unwrap_or(std::ptr::null_mut())
    })
}

/// Record a key before waiting for deployment or engine rebuilding.
#[no_mangle]
pub extern "C" fn keytao_deployment_key_pressed() {
    guard("keytao_deployment_key_pressed", (), || {
        if let Some(root) = deployment_root() {
            update_deployment_status(&root, |state| state.key_pressed(&root));
        }
    });
}

/// Clear deployment presentation when focus or the input session changes.
#[no_mangle]
pub extern "C" fn keytao_deployment_reset_input() {
    guard("keytao_deployment_reset_input", (), || {
        if let Some(root) = deployment_root() {
            update_deployment_status(&root, DeploymentState::reset_input);
        }
    });
}

/// Remember a session clone for focused-first prewarming without retaining a raw handle.
#[no_mangle]
pub extern "C" fn keytao_set_focused_session(session: *mut c_void) {
    guard("keytao_set_focused_session", (), || {
        let Some(handle) = session_handle(session) else {
            return;
        };
        let previous = lock_ignore_poison(&GLOBAL)
            .focused
            .replace(handle.session.clone());
        drop(previous);
    });
}

/// Register a process-wide notification for prewarm and prediction state changes.
/// The worker callback must enqueue work and return. Its context must outlive
/// any in-flight callbacks.
#[no_mangle]
pub extern "C" fn keytao_set_state_callback(cb: Option<extern "C" fn(*mut c_void)>, ctx: *mut c_void) {
    guard("keytao_set_state_callback", (), || {
        *lock_ignore_poison(&STATE_CALLBACK) = cb.map(|callback| (callback, ctx.expose_provenance()));
    });
}

/// Register async prediction notifications using the same slot as keytao_set_state_callback.
#[no_mangle]
pub extern "C" fn keytao_set_prediction_callback(
    cb: Option<extern "C" fn(*mut c_void)>,
    ctx: *mut c_void,
) {
    keytao_set_state_callback(cb, ctx);
}

/// Install a process-wide provider, or clear it with a null predict function.
/// Both functions run on the prediction worker. The request is borrowed for
/// the duration of the call. Return null or a JSON array string.
///
/// # Safety
/// The callbacks and context must remain valid for any in-flight calls after
/// replacement. Each non-null response must be a NUL-terminated string owned
/// by the provider and valid until freed with `free`.
#[no_mangle]
pub unsafe extern "C" fn keytao_set_custom_prediction_provider(
    predict: Option<unsafe extern "C" fn(*const c_char, *mut c_void) -> *mut c_char>,
    free: Option<unsafe extern "C" fn(*mut c_char)>,
    ctx: *mut c_void,
) {
    guard("keytao_set_custom_prediction_provider", (), || {
        let mut current = lock_ignore_poison(&CUSTOM_PREDICTION_PROVIDER);
        *current = predict.zip(free).map(|(predict, free)| {
            Arc::new(CustomPredictionProvider {
                predict,
                free,
                context: ctx.expose_provenance(),
            })
        });
        let runtime = lock_ignore_poison(&GLOBAL).runtime.clone();
        if let Some(runtime) = runtime {
            runtime.set_prediction_provider(
                current
                    .clone()
                    .map(|provider| provider as Arc<dyn keytao_core::PredictionProvider>),
            );
        }
    });
}

/// Register an optional cancellation callback for the active custom prediction
/// provider so in-flight mobile HTTP requests abort immediately when superseded.
///
/// # Safety
/// The callback and context must remain valid until replaced or cleared.
#[no_mangle]
pub unsafe extern "C" fn keytao_set_custom_prediction_cancel(
    cancel: Option<unsafe extern "C" fn(*mut c_void)>,
    ctx: *mut c_void,
) {
    guard("keytao_set_custom_prediction_cancel", (), || {
        *lock_ignore_poison(&CUSTOM_PREDICTION_CANCEL) =
            cancel.map(|cancel| (cancel, ctx.expose_provenance()));
    });
}

/// Run an AI transform on a background thread. Free the response with keytao_string_free.
///
/// # Safety
/// A non-null request must point to a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn keytao_ai_transform_json(request_json: *const c_char) -> *mut c_char {
    guard("keytao_ai_transform_json", std::ptr::null_mut(), || {
        #[cfg(target_os = "macos")]
        let response = {
            use keytao_app_core::prediction::{ai_transform_json, HttpAiTransformClient};
            static CLIENT: std::sync::OnceLock<Option<HttpAiTransformClient>> =
                std::sync::OnceLock::new();
            let request = c_string_arg(request_json, "request_json").ok();
            ai_transform_json(
                CLIENT.get_or_init(HttpAiTransformClient::for_macos).as_ref(),
                request.as_deref(),
            )
        };
        #[cfg(not(target_os = "macos"))]
        let response = {
            let _ = request_json;
            r#"{"ok":false,"error":"此平台暂不支持通过 C 接口调用 AI 服务。"}"#.to_owned()
        };
        CString::new(response).map_or(std::ptr::null_mut(), CString::into_raw)
    })
}

/// # Safety
/// The pointer must be null or an owned string returned by KeyTao FFI.
#[no_mangle]
pub unsafe extern "C" fn keytao_string_free(ptr: *mut c_char) {
    unsafe { keytao_free_string(ptr) };
}

/// Override the folder storing `.keytao-input-habits` (Small 6).
/// Pass null or an empty string to revert to `user_dir` from `keytao_init()`.
/// May be called before or after `keytao_init()`.
#[no_mangle]
pub extern "C" fn keytao_set_input_habits_dir(dir: *const c_char) {
    guard("keytao_set_input_habits_dir", (), || {
        let parsed = if dir.is_null() {
            None
        } else {
            let Ok(text) = c_string_arg(dir, "dir") else {
                return;
            };
            let trimmed = text.trim();
            (!trimmed.is_empty()).then(|| PathBuf::from(trimmed))
        };
        let runtime = {
            let mut g = lock_ignore_poison(&GLOBAL);
            g.input_habits_dir = parsed.clone();
            g.runtime.clone()
        };
        if let Some(runtime) = runtime {
            runtime.set_habits_dir(parsed);
        }
    });
}

/// Compare the in-memory input-habits store with the file on disk (called off
/// the key path when an input field gets focus or the keyboard is shown).
#[no_mangle]
pub extern "C" fn keytao_sync_input_habits() {
    guard("keytao_sync_input_habits", (), || {
        let runtime = lock_ignore_poison(&GLOBAL).runtime.clone();
        if let Some(runtime) = runtime {
            runtime.sync_input_habits();
        }
    });
}

/// Return the one-time memory reminder step for the running runtime's root
/// directory (0 = none). Call on a background queue only.
#[no_mangle]
pub extern "C" fn keytao_memory_reminder_step() -> u32 {
    guard("keytao_memory_reminder_step", 0, || {
        let runtime = lock_ignore_poison(&GLOBAL).runtime.clone();
        runtime.and_then(|rt| rt.memory_reminder_step()).unwrap_or(0)
    })
}

/// Record `shownKeyboard = max(existing, step)` in `.keytao-memory-notice.json`
/// for the running runtime's root directory. The lock is released before
/// returning. Call on a background queue only.
#[no_mangle]
pub extern "C" fn keytao_memory_reminder_shown(step: u32) -> bool {
    guard("keytao_memory_reminder_shown", false, || {
        let runtime = lock_ignore_poison(&GLOBAL).runtime.clone();
        runtime.is_some_and(|rt| rt.mark_memory_reminder_shown(step))
    })
}

/// Clear prediction history and invalidate any visible or pending predictions.
#[no_mangle]
pub extern "C" fn keytao_clear_prediction_context() {
    guard("keytao_clear_prediction_context", (), || {
        let runtime = lock_ignore_poison(&GLOBAL).runtime.clone();
        if let Some(runtime) = runtime {
            runtime.clear_prediction_context();
        }
    });
}

/// Record that the user deleted or undid what was just written in the host
/// editor (e.g. iPhone Backspace without composition, macOS Cmd+Backspace or
/// Cmd+Z). Discards any held-back habit pair and clears prediction context
/// without touching disk.
#[no_mangle]
pub extern "C" fn keytao_session_discard_prediction_after_delete(session: *mut c_void) {
    guard("keytao_session_discard_prediction_after_delete", (), || {
        if let Some(handle) = session_handle(session) {
            handle.session.discard_prediction_after_delete();
        }
    });
}

/// Record that a key press was left to the application rather than consumed by
/// the IME (discards held-back habit pair on Backspace/Delete, breaks chain on
/// Enter/Space/navigation, and clears any post-commit prediction overlay without
/// disk I/O).
#[no_mangle]
pub extern "C" fn keytao_session_key_left_to_application(
    session: *mut c_void,
    keyval: u32,
    modifiers: u32,
) {
    guard("keytao_session_key_left_to_application", (), || {
        if let Some(handle) = session_handle(session) {
            handle.session.key_left_to_application(keyval, modifiers);
        }
    });
}

/// Tell the prediction overlay that the user is actively interacting with the
/// current list (e.g., touched on iOS), preventing an in-flight AI reply from
/// swapping or reordering the visible items.
#[no_mangle]
pub extern "C" fn keytao_session_mark_prediction_in_use(session: *mut c_void) {
    guard("keytao_session_mark_prediction_in_use", (), || {
        if let Some(handle) = session_handle(session) {
            handle.session.mark_prediction_in_use();
        }
    });
}

/// Forget one habit suggestion (all stored entries that would produce it for
/// the current context) and return the updated state JSON. Free with
/// `keytao_free_string()`.
#[no_mangle]
pub extern "C" fn keytao_session_forget_habit_suggestion_json(
    session: *mut c_void,
    text: *const c_char,
) -> *mut c_char {
    guard(
        "keytao_session_forget_habit_suggestion_json",
        std::ptr::null_mut(),
        || {
            let Some(handle) = session_handle(session) else {
                return std::ptr::null_mut();
            };
            let Ok(text) = c_string_arg(text, "text") else {
                return std::ptr::null_mut();
            };
            match handle.session.forget_habit_suggestion(&text) {
                Some(state) => to_cstring(&state_json(state, true)),
                None => std::ptr::null_mut(),
            }
        },
    )
}

/// Rebuild sessions in focused-first order. Call on a background worker after reload.
/// Returns true only when at least one session was rebuilt.
#[no_mangle]
pub extern "C" fn keytao_prewarm() -> bool {
    guard("keytao_prewarm", false, || {
        let _epoch = read_ignore_poison(&SESSION_EPOCH);
        let (runtime, focused) = {
            let g = lock_ignore_poison(&GLOBAL);
            (g.runtime.clone(), g.focused.clone())
        };
        let Some(runtime) = runtime else {
            return false;
        };
        match runtime.prewarm(focused.as_ref()) {
            Ok(rebuilt) => {
                if let Some(root) = deployment_root() {
                    update_deployment_status(&root, |_| {});
                }
                rebuilt
            }
            Err(error) => {
                if !matches!(
                    error.as_str(),
                    "Rime deployment is busy"
                        | "Rime generation changed"
                        | "Rime engine build timed out"
                ) {
                    if let Some(root) = deployment_root() {
                        update_deployment_status(&root, DeploymentState::failed);
                    }
                }
                log_error(format_args!("keytao_prewarm: {error}"));
                false
            }
        }
    })
}

/// Create a per-client input session. Returns null if keytao_init() has not
/// completed successfully. Destroy with keytao_destroy_session().
///
/// The session belongs to the directories keytao_init() was last called with;
/// a later init for different ones retires it, and every call on it then
/// returns null or false.
#[no_mangle]
pub extern "C" fn keytao_create_session() -> *mut c_void {
    guard("keytao_create_session", std::ptr::null_mut(), || {
        // Taken before `GLOBAL` and held across the core call, so the handle
        // cannot be stamped with an epoch that keytao_init() retires while the
        // session it belongs to is still being created.
        let epoch = read_ignore_poison(&SESSION_EPOCH);
        let runtime = {
            let g = lock_ignore_poison(&GLOBAL);
            if !g.initialized {
                return std::ptr::null_mut();
            }
            let Some(runtime) = g.runtime.clone() else {
                return std::ptr::null_mut();
            };
            runtime
        };

        match create_session_retrying_a_switch(&runtime) {
            Ok(session) => Box::into_raw(Box::new(SessionHandle::new(session, *epoch))).cast(),
            Err(e) => {
                log_error(format_args!(
                    "keytao_create_session: runtime.create_session failed: {e}"
                ));
                std::ptr::null_mut()
            }
        }
    })
}

#[no_mangle]
pub extern "C" fn keytao_try_create_spare_session() -> *mut c_void {
    guard(
        "keytao_try_create_spare_session",
        std::ptr::null_mut(),
        || {
            let epoch = match SESSION_EPOCH.try_write() {
                Ok(epoch) => epoch,
                Err(TryLockError::Poisoned(error)) => error.into_inner(),
                Err(TryLockError::WouldBlock) => return std::ptr::null_mut(),
            };
            let Some(runtime) = lock_ignore_poison(&GLOBAL).runtime.clone() else {
                return std::ptr::null_mut();
            };
            match runtime.try_create_spare_session() {
                Ok(session) => {
                    Box::into_raw(Box::new(SessionHandle::new(session, *epoch))).cast()
                }
                Err(_) => std::ptr::null_mut(),
            }
        },
    )
}

/// Destroy a session created by keytao_create_session(). Retired handles are
/// freed too; only their librime session is already gone.
#[no_mangle]
pub extern "C" fn keytao_destroy_session(session: *mut c_void) {
    guard("keytao_destroy_session", (), || {
        if session.is_null() {
            return;
        }
        // Dropping the handle destroys a librime session, so it must not run
        // while keytao_init() is finalizing librime: a destroy that lands after
        // the finalize would be handing a stale id to a fresh librime, which
        // recycles session ids.
        #[cfg(target_os = "macos")]
        let _epoch = write_ignore_poison(&SESSION_EPOCH);
        #[cfg(not(target_os = "macos"))]
        let _epoch = read_ignore_poison(&SESSION_EPOCH);
        unsafe {
            drop(Box::from_raw(session as *mut SessionHandle));
        }
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_candidate_is_user_phrase(
    session: *mut c_void,
    index: u32,
) -> bool {
    guard("keytao_session_candidate_is_user_phrase", false, || {
        let Some(handle) = session_handle(session) else {
            return false;
        };
        handle
            .session
            .candidate_is_user_phrase_on_page(index as usize)
            .unwrap_or(false)
    })
}

/// Return the source of a candidate on the current page. Free with keytao_free_string().
#[no_mangle]
pub extern "C" fn keytao_session_candidate_word_action_json(session: *mut c_void, index: usize) -> *mut c_char {
    session_json("keytao_session_candidate_word_action_json", session, |s| {
        serde_json::to_string(&s.candidate_word_action(index)?).ok()
    })
}

/// Return the source of an expanded candidate by absolute index. Free with keytao_free_string().
#[no_mangle]
pub extern "C" fn keytao_session_candidate_word_action_global_json(session: *mut c_void, index: usize) -> *mut c_char {
    session_json("keytao_session_candidate_word_action_global_json", session, |s| {
        serde_json::to_string(&s.candidate_word_action_global(index)?).ok()
    })
}

/// Read the literal input without applying the schema's preedit formatting.
/// Free the returned string with keytao_free_string().
#[no_mangle]
pub extern "C" fn keytao_session_raw_input(session: *mut c_void) -> *mut c_char {
    guard("keytao_session_raw_input", std::ptr::null_mut(), || {
        session_handle(session)
            .and_then(|handle| handle.session.raw_input())
            .map_or(std::ptr::null_mut(), |code| to_cstring(&code))
    })
}

/// Return the package key backing this session's currently loaded engine in memory
/// without disk I/O, rebuilding, or waiting for locks or builds (returns NULL if unavailable or busy).
/// Free the returned string with keytao_free_string().
#[no_mangle]
pub extern "C" fn keytao_session_loaded_package_key(session: *mut c_void) -> *mut c_char {
    guard("keytao_session_loaded_package_key", std::ptr::null_mut(), || {
        session_handle(session)
            .and_then(|handle| handle.session.loaded_package_key())
            .map_or(std::ptr::null_mut(), |key| to_cstring(&key))
    })
}

/// Return whether a per-client session is in ASCII mode.
#[no_mangle]
pub extern "C" fn keytao_session_get_ascii_mode(session: *mut c_void) -> bool {
    guard("keytao_session_get_ascii_mode", false, || {
        let Some(handle) = session_handle(session) else {
            return false;
        };
        handle.session.is_ascii_mode()
    })
}

// ── Engine capabilities ───────────────────────────────────────────────────────

/// Logical English input (ASCII or the configured English dictionary schema).
/// The existing get_ascii_mode export continues to mean raw pass-through.
#[no_mangle]
pub extern "C" fn keytao_session_get_english_mode(session: *mut c_void) -> bool {
    guard("keytao_session_get_english_mode", false, || {
        session_handle(session).is_some_and(|handle| handle.session.is_english_mode())
    })
}

// The values are written as plain literals rather than shifts because these go
// through cbindgen into `#define`s, and Swift's importer only picks up macros
// whose body is a literal — `(1 << 4)` would arrive in Swift as nothing at all.

/// Bit 0. `RimeSelectCandidateOnCurrentPage` is there: tapping a candidate
/// selects it. Without this bit a tap can only send the schema's
/// `menu/select_keys` character, which schemas without select keys type into
/// the composition instead — so the frontend must not offer tap-to-select.
pub const KEYTAO_CAP_CANDIDATE_SELECTION: u32 = 1;
/// Bit 1. `RimeSelectCandidate`: selection by index into the whole candidate
/// list, what keytao_session_select_candidate_global_json() needs.
pub const KEYTAO_CAP_GLOBAL_CANDIDATE_SELECTION: u32 = 2;
/// Bit 2. `RimeHighlightCandidateOnCurrentPage`: moving the highlight without
/// committing. Without this bit hover and arrow-key highlighting do nothing.
pub const KEYTAO_CAP_CANDIDATE_HIGHLIGHT: u32 = 4;
/// Bit 3. `RimeDeleteCandidateOnCurrentPage`, the "forget this phrase" gesture.
pub const KEYTAO_CAP_CANDIDATE_DELETION: u32 = 8;
/// Bit 4. `RimeChangePage`: paging through librime. Without this bit paging
/// replays the `-`/`=` bindings of the default `key_binder` preset, which many
/// schemas never import — so the frontend must not offer page up/down controls.
pub const KEYTAO_CAP_NATIVE_PAGING: u32 = 16;

fn capability_bits(capabilities: EngineCapabilities) -> u32 {
    let mut bits = 0;
    for (bit, present) in [
        (
            KEYTAO_CAP_CANDIDATE_SELECTION,
            capabilities.candidate_selection,
        ),
        (
            KEYTAO_CAP_GLOBAL_CANDIDATE_SELECTION,
            capabilities.global_candidate_selection,
        ),
        (
            KEYTAO_CAP_CANDIDATE_HIGHLIGHT,
            capabilities.candidate_highlight,
        ),
        (
            KEYTAO_CAP_CANDIDATE_DELETION,
            capabilities.candidate_deletion,
        ),
        (KEYTAO_CAP_NATIVE_PAGING, capabilities.native_paging),
    ] {
        if present {
            bits |= bit;
        }
    }
    bits
}

/// What the linked librime can do through its own entry points, as a mask of
/// the `KEYTAO_CAP_*` bits.
///
/// A missing capability degrades to a synthesized key stroke whose meaning
/// depends on the schema — a select key, `-`/`=`, `Escape` — so a control that
/// needs one must be hidden rather than shown and quietly typing characters
/// into the composition.
///
/// Answerable before keytao_init(): it only inspects the ABI.
#[no_mangle]
pub extern "C" fn keytao_engine_capabilities() -> u32 {
    guard("keytao_engine_capabilities", 0, || {
        capability_bits(keytao_core::engine_capabilities())
    })
}

/// The `KEYTAO_CAP_*` mask for the librime a session is composing against.
///
/// Zero — every control disabled — for a null or retired handle, which is the
/// safe answer: a handle that cannot reach librime cannot select or page
/// either.
#[no_mangle]
pub extern "C" fn keytao_session_capabilities(session: *mut c_void) -> u32 {
    guard("keytao_session_capabilities", 0, || {
        session_handle(session)
            .map(|handle| capability_bits(handle.session.capabilities()))
            .unwrap_or(0)
    })
}

// ── key_policy, the one implementation every frontend shares ──────────────────

/// The X11 keysym a soft keyboard key should send, or 0 when the text is not a
/// single typable character and has to be committed directly instead.
///
/// Latin-1 maps onto itself and everything else uses X11's `0x01000000 | cp`
/// encoding, so `（` (U+FF08) never arrives as `XK_BackSpace`.
#[no_mangle]
pub extern "C" fn keytao_text_to_keysym(text: *const c_char) -> u32 {
    guard("keytao_text_to_keysym", 0, || {
        let Ok(text) = c_string_arg(text, "text") else {
            return 0;
        };
        key_policy::keysym_for_text(&text).unwrap_or(0)
    })
}

/// Whether a keysym is `Return` or keypad `Return`.
#[no_mangle]
pub extern "C" fn keytao_key_policy_is_enter(keyval: u32) -> bool {
    guard("keytao_key_policy_is_enter", false, || {
        key_policy::is_enter_key(keyval)
    })
}

/// Fixed soft cool grey (`#8B93A1`) RGBA packed as `0xRRGGBBAA` for still
/// own-word sparkle icons across all themes.
#[no_mangle]
pub extern "C" fn keytao_theme_habit_sparkle_rgba() -> u32 {
    let c = keytao_theme::ai_card::HABIT_SPARKLE_COLOR;
    (u32::from(c.red) << 24)
        | (u32::from(c.green) << 16)
        | (u32::from(c.blue) << 8)
        | u32::from(c.alpha)
}

/// Whether a key must be handed straight to the application instead of librime.
///
/// `ascii_mode` deliberately plays no part: English mode still needs librime's
/// `ascii_composer` to see the key, and Control/Alt chords carry Rime's own
/// switcher hotkeys, so only window-system modifiers pass through early.
#[no_mangle]
pub extern "C" fn keytao_key_policy_should_bypass(
    session: *mut c_void,
    keyval: u32,
    modifiers: u32,
) -> bool {
    guard("keytao_key_policy_should_bypass", false, || {
        let Some(handle) = session_handle(session) else {
            return false;
        };
        handle.session.should_bypass_key(keyval, modifiers)
    })
}

/// Map a Unicode scalar offset into `text` to a UTF-16 code unit offset, the
/// unit IMKit, TSF and Android's InputConnection count in.
#[no_mangle]
pub extern "C" fn keytao_utf16_offset_from_chars(text: *const c_char, char_offset: u32) -> u32 {
    guard("keytao_utf16_offset_from_chars", 0, || {
        let Ok(text) = c_string_arg(text, "text") else {
            return 0;
        };
        keytao_core::utf16_offset_from_chars(&text, char_offset as usize) as u32
    })
}

// ── Theme ─────────────────────────────────────────────────────────────────────

/// What the frontend's candidate panel can actually render. A soft keyboard bar
/// and an IMKit panel disagree on this, and the theme layer needs to know which
/// one it is building a model for.
#[no_mangle]
pub extern "C" fn keytao_set_ui_capabilities(
    supports_custom_colors: bool,
    supports_vertical: bool,
    supports_hover: bool,
    supports_shadow: bool,
    supports_separator: bool,
    system_lookup_table_only: bool,
) {
    guard("keytao_set_ui_capabilities", (), || {
        let mut capabilities = lock_ignore_poison(&UI_CAPABILITIES);
        *capabilities = Some(keytao_theme::UiCapabilities {
            supports_custom_colors,
            supports_vertical,
            supports_hover,
            supports_shadow,
            supports_separator,
            system_lookup_table_only,
        });
    })
}

/// Configure optional default/user theme paths used by JSON state helpers.
#[no_mangle]
pub extern "C" fn keytao_set_theme_paths(
    default_theme_path: *const c_char,
    user_theme_path: *const c_char,
) {
    guard("keytao_set_theme_paths", (), || {
        let default_path = optional_path_arg(default_theme_path);
        let user_path = optional_path_arg(user_theme_path);
        let mut sources = lock_ignore_poison(&THEME_SOURCES);
        let system_scheme = sources.as_ref().and_then(|sources| sources.system_scheme);
        install_theme_sources(&mut sources, default_path, user_path, system_scheme);
    })
}

/// Tell the JSON state helpers which color scheme the platform is showing, so
/// the IME process never probes the system itself. Pass null to go back to
/// keytao-theme's own detection.
#[no_mangle]
pub extern "C" fn keytao_set_system_color_scheme(system_color_scheme: *const c_char) {
    guard("keytao_set_system_color_scheme", (), || {
        let system_scheme = optional_effective_color_scheme_arg(system_color_scheme);
        let mut sources = lock_ignore_poison(&THEME_SOURCES);
        let (default_path, user_path) = sources
            .as_ref()
            .map(|sources| {
                (
                    sources.default_theme_path.clone(),
                    sources.user_theme_path.clone(),
                )
            })
            .unwrap_or((None, None));
        install_theme_sources(&mut sources, default_path, user_path, system_scheme);
    })
}

/// Rebuild the resolver only when the sources really changed: an unconditional
/// rebuild would throw away the parsed theme on every call and put YAML parsing
/// back on the key path.
fn install_theme_sources(
    slot: &mut Option<ThemeSources>,
    default_theme_path: Option<PathBuf>,
    user_theme_path: Option<PathBuf>,
    system_scheme: Option<EffectiveColorScheme>,
) {
    let unchanged = slot.as_ref().is_some_and(|sources| {
        sources.default_theme_path == default_theme_path
            && sources.user_theme_path == user_theme_path
            && sources.system_scheme == system_scheme
    });
    if unchanged {
        return;
    }
    *slot = Some(ThemeSources::new(
        default_theme_path,
        user_theme_path,
        system_scheme,
    ));
}

/// Resolve theme YAML from the optional default and user paths and return a
/// normalized JSON theme. The caller must free the string with
/// keytao_free_string().
#[no_mangle]
pub extern "C" fn keytao_resolve_theme_json(
    default_theme_path: *const c_char,
    user_theme_path: *const c_char,
) -> *mut c_char {
    guard("keytao_resolve_theme_json", std::ptr::null_mut(), || {
        let default_path = optional_path_arg(default_theme_path);
        let user_path = optional_path_arg(user_theme_path);
        let theme = resolve_theme_from_paths(default_path.as_deref(), user_path.as_deref());
        theme_json_cstring(&theme)
    })
}

/// Resolve theme YAML with a platform-provided system color scheme and return a
/// normalized JSON theme. The caller must free the string with
/// keytao_free_string().
#[no_mangle]
pub extern "C" fn keytao_resolve_theme_json_with_system_scheme(
    default_theme_path: *const c_char,
    user_theme_path: *const c_char,
    system_color_scheme: *const c_char,
) -> *mut c_char {
    guard(
        "keytao_resolve_theme_json_with_system_scheme",
        std::ptr::null_mut(),
        || {
            let default_path = optional_path_arg(default_theme_path);
            let user_path = optional_path_arg(user_theme_path);
            let Some(system_scheme) = optional_effective_color_scheme_arg(system_color_scheme)
            else {
                let theme = resolve_theme_from_paths(default_path.as_deref(), user_path.as_deref());
                return theme_json_cstring(&theme);
            };
            let theme = resolve_theme_from_paths_with_system_scheme(
                default_path.as_deref(),
                user_path.as_deref(),
                system_scheme,
            );
            theme_json_cstring(&theme)
        },
    )
}

/// Resolve desktop renderer metadata and candidate metric scaling in Rust.
#[no_mangle]
pub extern "C" fn keytao_resolve_renderer_theme_json_with_system_scheme(
    default_theme_path: *const c_char,
    user_theme_path: *const c_char,
    system_color_scheme: *const c_char,
) -> *mut c_char {
    guard(
        "keytao_resolve_renderer_theme_json_with_system_scheme",
        std::ptr::null_mut(),
        || {
            let default_path = optional_path_arg(default_theme_path);
            let user_path = optional_path_arg(user_theme_path);
            let theme = match optional_effective_color_scheme_arg(system_color_scheme) {
                Some(scheme) => resolve_theme_from_paths_with_system_scheme(
                    default_path.as_deref(),
                    user_path.as_deref(),
                    scheme,
                ),
                None => resolve_theme_from_paths(default_path.as_deref(), user_path.as_deref()),
            };
            renderer_theme_json_cstring(&theme)
        },
    )
}

/// Persist the mobile theme color scheme and optionally its accent. A null
/// accent preserves the key; an empty accent removes it.
#[no_mangle]
pub extern "C" fn keytao_write_theme_ui(
    path: *const c_char,
    color_scheme: *const c_char,
    accent_hex: *const c_char,
) -> bool {
    guard("keytao_write_theme_ui", false, || {
        write_theme_appearance(path, color_scheme, accent_hex, None, std::ptr::null())
    })
}

/// Persist mobile appearance. A negative radius clears the override; non-finite
/// radii are rejected. Null colors preserve their keys; empty colors clear them.
#[no_mangle]
pub extern "C" fn keytao_write_theme_appearance(
    path: *const c_char,
    color_scheme: *const c_char,
    accent_hex: *const c_char,
    corner_radius: f32,
    background_hex: *const c_char,
) -> bool {
    guard("keytao_write_theme_appearance", false, || {
        if !corner_radius.is_finite() {
            return false;
        }
        write_theme_appearance(
            path,
            color_scheme,
            accent_hex,
            Some((corner_radius >= 0.0).then_some(corner_radius)),
            background_hex,
        )
    })
}

fn write_theme_appearance(
    path: *const c_char,
    color_scheme: *const c_char,
    accent_hex: *const c_char,
    corner_radius: Option<Option<f32>>,
    background_hex: *const c_char,
) -> bool {
    let Some(path) = optional_path_arg(path) else {
        return false;
    };
    let Ok(color_scheme) = c_string_arg(color_scheme, "color_scheme") else {
        return false;
    };
    let color_scheme = match color_scheme.trim().to_ascii_lowercase().as_str() {
        "auto" => keytao_theme::UiColorScheme::Auto,
        "light" => keytao_theme::UiColorScheme::Light,
        "dark" => keytao_theme::UiColorScheme::Dark,
        _ => return false,
    };
    let color = |value: *const c_char, name| {
        if value.is_null() {
            Ok(None)
        } else {
            c_string_arg(value, name).map(Some)
        }
    };
    let (Ok(accent_hex), Ok(background_hex)) = (
        color(accent_hex, "accent_hex"),
        color(background_hex, "background_hex"),
    ) else {
        return false;
    };
    let ok = keytao_theme::write_theme_appearance_to_path(
        &path,
        color_scheme,
        accent_hex,
        corner_radius,
        background_hex,
    )
    .is_ok();
    if ok {
        invalidate_cached_theme();
    }
    ok
}

/// Fit measured candidate widths into a horizontal row.
///
/// # Safety
/// The two input arrays and the output array must be valid for `count` floats.
#[no_mangle]
pub unsafe extern "C" fn keytao_fit_candidate_widths(
    natural: *const f32,
    minimum: *const f32,
    count: usize,
    selected: usize,
    available: f32,
    output: *mut f32,
) -> bool {
    guard("keytao_fit_candidate_widths", false, || {
        if count == 0 {
            return true;
        }
        if natural.is_null() || minimum.is_null() || output.is_null()
            || count > isize::MAX as usize / std::mem::size_of::<f32>()
        {
            return false;
        }
        let natural = unsafe { std::slice::from_raw_parts(natural, count) };
        let minimum = unsafe { std::slice::from_raw_parts(minimum, count) };
        let widths = keytao_theme::panel_hit::fit_candidate_widths(natural, minimum, selected, available);
        unsafe { std::ptr::copy_nonoverlapping(widths.as_ptr(), output, count) };
        true
    })
}

/// Returns NULL when an existing keyboard file cannot be read, so the caller
/// does not cache the bundled default as the user's layout.
#[no_mangle]
pub extern "C" fn keytao_resolve_keyboard_json(
    default_keyboard_path: *const c_char,
    user_keyboard_path: *const c_char,
) -> *mut c_char {
    guard("keytao_resolve_keyboard_json", std::ptr::null_mut(), || {
        let default_path = optional_path_arg(default_keyboard_path);
        let user_path = optional_path_arg(user_keyboard_path);
        let keyboard = match keytao_theme::resolve_keyboard_from_paths(
            default_path.as_deref(),
            user_path.as_deref(),
        ) {
            Ok(keyboard) => keyboard,
            Err(e) => {
                log_error(format_args!(
                    "keytao_resolve_keyboard_json: read failed: {e}"
                ));
                return std::ptr::null_mut();
            }
        };
        match keytao_theme::resolved_keyboard_json(&keyboard) {
            Ok(json) => to_cstring(&json),
            Err(e) => {
                log_error(format_args!(
                    "keytao_resolve_keyboard_json: serialize failed: {e}"
                ));
                std::ptr::null_mut()
            }
        }
    })
}

#[no_mangle]
pub extern "C" fn keytao_list_keyboards_json(user_keyboard_path: *const c_char) -> *mut c_char {
    guard("keytao_list_keyboards_json", std::ptr::null_mut(), || {
        let Some(user_path) = optional_path_arg(user_keyboard_path) else {
            return to_cstring("[]");
        };
        match keytao_theme::keyboard_store::list_keyboards(&user_path)
            .and_then(|list| serde_json::to_string(&list).map_err(|e| e.to_string()))
        {
            Ok(json) => to_cstring(&json),
            Err(e) => {
                log_error(format_args!("keytao_list_keyboards_json failed: {e}"));
                to_cstring("[]")
            }
        }
    })
}

#[no_mangle]
pub extern "C" fn keytao_apply_keyboard(
    user_keyboard_path: *const c_char,
    keyboard_id: *const c_char,
) -> bool {
    guard("keytao_apply_keyboard", false, || {
        let Some(user_path) = optional_path_arg(user_keyboard_path) else {
            return false;
        };
        if keyboard_id.is_null() {
            return false;
        }
        let Ok(id) = unsafe { std::ffi::CStr::from_ptr(keyboard_id) }.to_str() else {
            return false;
        };
        match keytao_theme::keyboard_store::apply_keyboard(&user_path, id) {
            Ok(_) => true,
            Err(e) => {
                log_error(format_args!("keytao_apply_keyboard failed: {e}"));
                false
            }
        }
    })
}

/// Return the visible themes as JSON. Free the result with keytao_free_string.
#[no_mangle]
pub extern "C" fn keytao_list_themes_json(theme_path: *const c_char) -> *mut c_char {
    let json = guard("keytao_list_themes_json", None, || {
        let path = optional_path_arg(theme_path)?;
        match keytao_theme::theme_store::list_switcher_themes(&path)
            .and_then(|list| serde_json::to_string(&list).map_err(|e| e.to_string()))
        {
            Ok(json) => Some(json),
            Err(e) => {
                log_error(format_args!("keytao_list_themes_json failed: {e}"));
                None
            }
        }
    });
    to_cstring(json.as_deref().unwrap_or("[]"))
}

#[no_mangle]
pub extern "C" fn keytao_apply_theme(theme_path: *const c_char, theme_id: *const c_char) -> bool {
    guard("keytao_apply_theme", false, || {
        let Some(path) = optional_path_arg(theme_path) else {
            return false;
        };
        let Ok(id) = c_string_arg(theme_id, "theme_id") else {
            return false;
        };
        // ponytail: App and IME theme writes are last-writer-wins across processes.
        match keytao_theme::theme_store::apply_theme(&path, &id) {
            Ok(()) => {
                invalidate_cached_theme();
                true
            }
            Err(e) => {
                log_error(format_args!("keytao_apply_theme failed: {e}"));
                false
            }
        }
    })
}

/// Refresh the compiled theme.yaml from its active source (for example when an
/// upgraded binary updates a built-in preset) without overwriting custom themes
/// or manual edits. Returns true when theme.yaml was updated on disk.
#[no_mangle]
pub extern "C" fn keytao_refresh_current_theme(theme_path: *const c_char) -> bool {
    guard("keytao_refresh_current_theme", false, || {
        let Some(path) = optional_path_arg(theme_path) else {
            return false;
        };
        if !path.is_file() {
            return false;
        }
        match keytao_theme::theme_store::refresh_current_theme(&path) {
            Ok(changed) => {
                if changed {
                    invalidate_cached_theme();
                }
                changed
            }
            Err(e) => {
                log_error(format_args!("keytao_refresh_current_theme failed: {e}"));
                false
            }
        }
    })
}

fn theme_json_cstring(theme: &keytao_theme::ResolvedImeTheme) -> *mut c_char {
    match resolved_theme_json(theme) {
        Ok(json) => to_cstring(&json),
        Err(e) => {
            log_error(format_args!(
                "keytao_resolve_theme_json: serialize failed: {e}"
            ));
            to_cstring("{}")
        }
    }
}

fn renderer_theme_json_cstring(theme: &keytao_theme::ResolvedImeTheme) -> *mut c_char {
    match keytao_theme::resolved_renderer_theme_json(&keytao_theme::scaled_candidate_panel(theme)) {
        Ok(json) => to_cstring(&json),
        Err(error) => {
            log_error(format_args!(
                "keytao_resolve_renderer_theme_json: serialize failed: {error}"
            ));
            std::ptr::null_mut()
        }
    }
}

// ── JSON session API ──────────────────────────────────────────────────────────

fn session_json(
    name: &str,
    session: *mut c_void,
    action: impl FnOnce(&ImeRuntimeSession) -> Option<String>,
) -> *mut c_char {
    guard(name, std::ptr::null_mut(), || {
        let Some(handle) = session_handle(session) else {
            return std::ptr::null_mut();
        };
        action(&handle.session)
            .map(|json| to_cstring(&json))
            .unwrap_or(std::ptr::null_mut())
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_state_json(session: *mut c_void) -> *mut c_char {
    session_json("keytao_session_state_json", session, |s| {
        Some(state_json(s.state(), false))
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_process_key_json(
    session: *mut c_void,
    keyval: u32,
    modifiers: u32,
) -> *mut c_char {
    session_json("keytao_session_process_key_json", session, |s| {
        s.process_key_result(keyval, modifiers).map(result_json)
    })
}

/// Send a confirmed solo Shift, Control or Alt tap as a single press/release batch.
#[no_mangle]
pub extern "C" fn keytao_session_process_modifier_tap_json(
    session: *mut c_void,
    keyval: u32,
) -> *mut c_char {
    session_json("keytao_session_process_modifier_tap_json", session, |s| {
        if !matches!(keyval, 0xffe1..=0xffe4 | 0xffe9..=0xffea) {
            return None;
        }
        s.process_keys_result(&[(keyval, 0), (keyval, keytao_core::RIME_RELEASE_MASK)])
            .map(result_json)
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_process_key_with_panel_json(
    session: *mut c_void,
    keyval: u32,
    modifiers: u32,
    panel_visible: bool,
    vertical: bool,
) -> *mut c_char {
    session_json("keytao_session_process_key_with_panel_json", session, |s| {
        let keyval = if panel_visible && matches!(keyval, key_policy::XK_LEFT..=key_policy::XK_DOWN)
        {
            let panel = if vertical {
                key_policy::CandidatePanelLayout::Vertical
            } else {
                key_policy::CandidatePanelLayout::Horizontal
            };
            key_policy::candidate_arrow_key(keyval, modifiers, &s.state(), panel)
        } else {
            keyval
        };
        s.process_key_result(keyval, modifiers).map(result_json)
    })
}

/// Handle `Return` the way every frontend must: librime decides, and only if it
/// passes the key back is the raw input committed.
#[no_mangle]
pub extern "C" fn keytao_session_process_enter_json(session: *mut c_void) -> *mut c_char {
    session_json("keytao_session_process_enter_json", session, |s| {
        s.process_enter().map(result_json)
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_select_candidate_json(
    session: *mut c_void,
    index: u32,
) -> *mut c_char {
    session_json("keytao_session_select_candidate_json", session, |s| {
        s.select_candidate_on_page(index as usize)
            .map(|state| state_json(state, true))
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_delete_candidate_json(
    session: *mut c_void,
    index: u32,
) -> *mut c_char {
    session_json("keytao_session_delete_candidate_json", session, |s| {
        s.delete_candidate_on_page_result(index as usize)
            .map(|(state, deleted)| state_json(state, deleted))
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_select_candidate_global_json(
    session: *mut c_void,
    index: u32,
) -> *mut c_char {
    session_json(
        "keytao_session_select_candidate_global_json",
        session,
        |s| {
            s.select_candidate_global(index as usize)
                .map(|state| state_json(state, true))
        },
    )
}

#[no_mangle]
pub extern "C" fn keytao_session_all_candidates_json(
    session: *mut c_void,
    limit: u32,
) -> *mut c_char {
    session_json("keytao_session_all_candidates_json", session, |s| {
        s.all_candidates_limited(limit as usize)
            .map(|candidates| serde_json::to_string(&candidates).unwrap_or_else(|_| "[]".into()))
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_list_schemas_json(session: *mut c_void) -> *mut c_char {
    session_json("keytao_session_list_schemas_json", session, |s| {
        let value = s.list_schemas()?;
        match serde_json::to_string(&value) {
            Ok(json) => Some(json),
            Err(error) => {
                log_error(format_args!(
                    "keytao_session_list_schemas_json: serialize failed: {error}"
                ));
                None
            }
        }
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_list_switcher_packages_json(session: *mut c_void) -> *mut c_char {
    session_json("keytao_session_list_switcher_packages_json", session, |s| {
        serde_json::to_string(&s.list_switcher_packages()).ok()
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_select_package_schema_json(
    session: *mut c_void,
    package_key: *const c_char,
    schema_id: *const c_char,
) -> *mut c_char {
    session_json("keytao_session_select_package_schema_json", session, |s| {
        let package_key = c_string_arg(package_key, "package_key").ok()?;
        let schema_id = c_string_arg(schema_id, "schema_id").ok()?;
        let result = s.select_package_schema(&package_key, &schema_id)?;
        Some(state_json(result.state, result.accepted))
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_schema_switches_json(session: *mut c_void) -> *mut c_char {
    session_json("keytao_session_schema_switches_json", session, |s| {
        let value = s.schema_switches()?;
        match serde_json::to_string(&value) {
            Ok(json) => Some(json),
            Err(error) => {
                log_error(format_args!(
                    "keytao_session_schema_switches_json: serialize failed: {error}"
                ));
                None
            }
        }
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_current_schema_json(session: *mut c_void) -> *mut c_char {
    session_json("keytao_session_current_schema_json", session, |s| {
        let value = s.current_schema()?;
        match serde_json::to_string(&value) {
            Ok(json) => Some(json),
            Err(error) => {
                log_error(format_args!(
                    "keytao_session_current_schema_json: serialize failed: {error}"
                ));
                None
            }
        }
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_select_schema_json(
    session: *mut c_void,
    schema_id: *const c_char,
) -> *mut c_char {
    session_json("keytao_session_select_schema_json", session, |s| {
        let schema_id = c_string_arg(schema_id, "schema_id").ok()?;
        match s.select_schema(&schema_id) {
            Ok(state) => Some(state_json(state, false)),
            Err(error) => {
                log_error(format_args!("keytao_session_select_schema_json: {error}"));
                None
            }
        }
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_get_option(
    session: *mut c_void,
    option_name: *const c_char,
) -> bool {
    guard("keytao_session_get_option", false, || {
        let Some(handle) = session_handle(session) else {
            return false;
        };
        let Ok(option_name) = c_string_arg(option_name, "option_name") else {
            return false;
        };
        handle.session.get_option(&option_name)
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_set_option_json(
    session: *mut c_void,
    option_name: *const c_char,
    enabled: bool,
) -> *mut c_char {
    session_json("keytao_session_set_option_json", session, |s| {
        let option_name = c_string_arg(option_name, "option_name").ok()?;
        s.set_option(&option_name, enabled)
            .map(|state| state_json(state, false))
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_set_switch_options_json(
    session: *mut c_void,
    options_json: *const c_char,
) -> *mut c_char {
    session_json("keytao_session_set_switch_options_json", session, |s| {
        let raw = c_string_arg(options_json, "options_json").ok()?;
        let pairs = keytao_core::parse_switch_option_updates_json(&raw)?;
        s.set_schema_switch_options(&pairs)
            .map(|state| state_json(state, false))
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_change_page_json(
    session: *mut c_void,
    backward: bool,
) -> *mut c_char {
    session_json("keytao_session_change_page_json", session, |s| {
        s.change_page(backward).map(|state| state_json(state, true))
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_reset_json(session: *mut c_void) -> *mut c_char {
    session_json("keytao_session_reset_json", session, |s| {
        s.reset().map(|state| state_json(state, true))
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_commit_composition_json(session: *mut c_void) -> *mut c_char {
    session_json("keytao_session_commit_composition_json", session, |s| {
        s.commit_composition().map(|state| state_json(state, true))
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_clear_composition_json(session: *mut c_void) -> *mut c_char {
    session_json("keytao_session_clear_composition_json", session, |s| {
        s.clear_composition().map(|state| state_json(state, true))
    })
}

/// Declare what the current input context allows. Password and PIN fields pass
/// `composing = false`, which stops keys from reaching librime at all, so no
/// preedit appears and nothing is learned. Returns the state to apply.
///
/// A null return means there was no state to hand back — the handle was
/// retired, or no engine was up — **not** that the policy was rejected. The
/// policy is recorded either way and applies to every later key, so a frontend
/// must never read null as "still composing" and fall back to sending the
/// password to librime.
#[no_mangle]
pub extern "C" fn keytao_session_set_input_policy_json(
    session: *mut c_void,
    composing: bool,
    learning: bool,
) -> *mut c_char {
    session_json("keytao_session_set_input_policy_json", session, |s| {
        s.set_input_policy(InputContextPolicy {
            composing,
            learning,
            allow_explicit_word_actions: false,
        })
        .map(|state| state_json(state, true))
    })
}

#[no_mangle]
pub extern "C" fn keytao_session_set_ascii_mode_json(
    session: *mut c_void,
    enabled: bool,
) -> *mut c_char {
    session_json("keytao_session_set_ascii_mode_json", session, |s| {
        s.set_ascii_mode(enabled)
            .map(|state| state_json(state, true))
    })
}

/// Add a user word directly from the mobile IME word card without launching the containing app.
///
/// Writes to the user dictionary under `.keytao-user-words.lock` using streaming O(1) memory,
/// and invalidates the isolated deployment receipt when a new word is added so the containing
/// app deploys it automatically on next launch.
///
/// Returns a newly allocated JSON string (`{ok, word, code, alreadyExists, message, needsDeploy}`
/// or `{ok: false, error}`). Free with `keytao_free_string()`.
#[no_mangle]
pub extern "C" fn keytao_quick_add_user_word_json(
    user_dir: *const c_char,
    package_key: *const c_char,
    schema_id: *const c_char,
    word: *const c_char,
    code: *const c_char,
) -> *mut c_char {
    guard("keytao_quick_add_user_word_json", std::ptr::null_mut(), || {
        fn decode_required(
            ptr: *const c_char,
            missing: &str,
            invalid_utf8: &str,
            max_len: usize,
            too_long: &str,
        ) -> Result<String, String> {
            if ptr.is_null() {
                return Err(missing.into());
            }
            let cstr = unsafe { CStr::from_ptr(ptr) };
            let bytes = cstr.to_bytes();
            if bytes.len() > max_len {
                return Err(too_long.into());
            }
            std::str::from_utf8(bytes)
                .map(str::to_owned)
                .map_err(|_| invalid_utf8.into())
        }

        fn decode_optional(
            ptr: *const c_char,
            invalid_utf8: &str,
            max_len: usize,
            too_long: &str,
        ) -> Result<Option<String>, String> {
            if ptr.is_null() {
                return Ok(None);
            }
            let cstr = unsafe { CStr::from_ptr(ptr) };
            let bytes = cstr.to_bytes();
            if bytes.len() > max_len {
                return Err(too_long.into());
            }
            let text = std::str::from_utf8(bytes).map_err(|_| invalid_utf8.to_string())?;
            let trimmed = text.trim();
            Ok((!trimmed.is_empty()).then(|| trimmed.to_owned()))
        }

        let payload = (|| -> Result<serde_json::Value, String> {
            let dir = decode_required(
                user_dir,
                "缺少输入法数据目录",
                "输入法数据目录编码无效",
                keytao_core::user_words::QUICK_ADD_MAX_PATH_BYTES,
                "输入法数据目录路径过长",
            )?;
            if dir.trim().is_empty() {
                return Err("缺少输入法数据目录".into());
            }
            let pkg = decode_optional(package_key, "方案包标识编码无效", 256, "方案包标识过长")?;
            let schema = decode_optional(schema_id, "方案标识编码无效", 256, "方案标识过长")?;
            let word_text = decode_required(
                word,
                "Word must be nonempty and contain no tabs or newlines",
                "词条编码无效",
                keytao_core::user_words::QUICK_ADD_MAX_WORD_BYTES,
                "词条过长",
            )?;
            let code_text = decode_required(
                code,
                "Code must be nonempty and contain no whitespace",
                "编码字符无效",
                keytao_core::user_words::QUICK_ADD_MAX_CODE_BYTES,
                "编码过长",
            )?;
            let result = keytao_core::user_words::quick_add_ime_user_word(
                Path::new(dir.trim()),
                pkg.as_deref(),
                schema.as_deref(),
                &word_text,
                &code_text,
            )?;
            Ok(serde_json::json!({
                "ok": true,
                "word": result.word,
                "code": result.code,
                "alreadyExists": result.already_exists,
                "message": result.message,
                "needsDeploy": result.needs_deploy,
            }))
        })()
        .unwrap_or_else(|error| serde_json::json!({ "ok": false, "error": error }));

        to_cstring(&payload.to_string())
    })
}

/// Free a UTF-8 string returned by keytao-core-ffi.
///
/// # Safety
/// `ptr` must be null or a pointer returned by keytao-core-ffi that has not
/// already been freed and whose string has not been modified.
#[no_mangle]
pub unsafe extern "C" fn keytao_free_string(ptr: *mut c_char) {
    guard("keytao_free_string", (), || unsafe { free_cstring(ptr) })
}

// ── Internal helpers ──────────────────────────────────────────────────────────

/// The handle a session export was called with, or `None` when it was retired.
///
/// The returned guard keeps the epoch pinned for as long as the caller holds
/// it, which is what makes the check more than advisory: keytao_init() cannot
/// take librime down between this check and the keytao-core call that follows.
fn session_handle<'a>(session: *mut c_void) -> Option<ActiveSession<'a>> {
    if session.is_null() {
        return None;
    }
    let epoch = read_ignore_poison(&SESSION_EPOCH);
    let handle = unsafe { &*(session as *mut SessionHandle) };
    // A handle from before a directory switch was created for a librime that
    // has since been finalized; answering with it would compose against the
    // wrong deployment. keytao_destroy_session() still frees it.
    (handle.epoch == *epoch).then_some(ActiveSession {
        handle,
        _epoch: epoch,
    })
}

fn result_json(result: KeyProcessResult) -> String {
    state_json(result.state, result.accepted)
}

fn state_json(state: ImeState, accepted: bool) -> String {
    let theme = current_theme();
    let ui_capabilities = current_ui_capabilities();
    let candidate_panel = theme.candidate_panel_model(
        keytao_theme::CandidatePanelInput {
            preedit: state.preedit.clone(),
            candidates: state
                .candidates
                .iter()
                .map(|candidate| keytao_theme::ThemeCandidate {
                    text: candidate.text.clone(),
                    comment: candidate.comment.clone(),
                    replace: candidate.replace.clone(),
                    delete_chars: candidate.delete_chars,
                    replace_tail: candidate.replace_tail.clone(),
                })
                .collect(),
            highlighted_candidate_index: state.highlighted_candidate_index,
            page: state.page,
            is_last_page: state.is_last_page,
            select_keys: state.select_keys.clone(),
        },
        &ui_capabilities,
    );
    let english_mode = state.is_english_mode();
    let mut mode_hint = theme.mode_hint_model(english_mode);
    if let Some(hint) = lock_ignore_poison(&DEPLOYMENT_STATUS)
        .as_ref()
        .and_then(|status| status.state.cached_hint())
    {
        mode_hint.text = hint.into();
    }

    #[derive(serde::Serialize)]
    struct SerializedImeState<'a> {
        preedit: &'a str,
        #[serde(rename = "commitPreview")]
        commit_preview: &'a str,
        cursor: usize,
        #[serde(rename = "selStart")]
        sel_start: usize,
        #[serde(rename = "selEnd")]
        sel_end: usize,
        candidates: &'a [keytao_core::Candidate],
        prediction: bool,
        prediction_loading: bool,
        cloud_start: Option<usize>,
        cloud_focused: bool,
        #[serde(rename = "highlightedCandidateIndex")]
        highlighted_candidate_index: usize,
        #[serde(rename = "pageSize")]
        page_size: usize,
        page: usize,
        #[serde(rename = "isLastPage")]
        is_last_page: bool,
        committed: &'a str,
        delete_before: usize,
        replace_original: Option<&'a str>,
        #[serde(rename = "selectKeys")]
        select_keys: &'a str,
        #[serde(rename = "asciiMode")]
        ascii_mode: bool,
        #[serde(rename = "chordComposer")]
        chord_composer: bool,
        #[serde(rename = "englishMode")]
        english_mode: bool,
        #[serde(rename = "schemaId")]
        schema_id: &'a str,
        #[serde(rename = "schemaName")]
        schema_name: &'a str,
        #[serde(rename = "switchHint")]
        switch_hint: Option<&'a str>,
        accepted: bool,
        #[serde(rename = "candidatePanel")]
        candidate_panel: keytao_theme::CandidatePanelModel,
        #[serde(rename = "modeHint")]
        mode_hint: keytao_theme::ModeHintModel,
        #[serde(skip_serializing_if = "Option::is_none")]
        prediction_source: Option<keytao_core::PredictionSource>,
    }

    let payload = SerializedImeState {
        preedit: &state.preedit,
        commit_preview: &state.commit_preview,
        cursor: state.cursor,
        sel_start: state.sel_start,
        sel_end: state.sel_end,
        candidates: &state.candidates,
        prediction: state.prediction,
        prediction_loading: state.prediction_loading,
        cloud_start: state.cloud_start,
        cloud_focused: state.cloud_focused,
        highlighted_candidate_index: state.highlighted_candidate_index,
        page_size: state.page_size,
        page: state.page,
        is_last_page: state.is_last_page,
        committed: state.committed.as_deref().unwrap_or(""),
        delete_before: state.delete_before,
        replace_original: state.replace_original.as_deref(),
        select_keys: state.select_keys.as_deref().unwrap_or(""),
        ascii_mode: state.ascii_mode,
        chord_composer: state.chord_composer,
        english_mode,
        schema_id: &state.schema_id,
        schema_name: &state.schema_name,
        switch_hint: state.switch_hint.as_deref(),
        accepted,
        candidate_panel,
        mode_hint,
        prediction_source: state.prediction_source,
    };
    serde_json::to_string(&payload).unwrap_or_else(|_| "{}".into())
}

const FFI_THEME_STAT_TTL: std::time::Duration = std::time::Duration::from_millis(500);

fn invalidate_cached_theme() {
    if let Some(sources) = lock_ignore_poison(&THEME_SOURCES).as_ref() {
        sources.resolver.invalidate();
    }
}

fn current_theme() -> Arc<keytao_theme::ResolvedImeTheme> {
    let mut sources = lock_ignore_poison(&THEME_SOURCES);
    // Without keytao_set_theme_paths() the bundled theme is the whole story, but
    // it still goes through a resolver so the key path never re-parses the YAML.
    sources
        .get_or_insert_with(|| ThemeSources::new(None, None, None))
        .resolver
        .current_cached_within(FFI_THEME_STAT_TTL)
}

fn c_string_arg(ptr: *const c_char, name: &str) -> Result<String, String> {
    if ptr.is_null() {
        return Err(format!("{name} is null"));
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map(str::to_string)
        .map_err(|e| format!("{name} is not UTF-8: {e}"))
}

fn optional_path_arg(ptr: *const c_char) -> Option<PathBuf> {
    if ptr.is_null() {
        return None;
    }
    let Ok(value) = (unsafe { CStr::from_ptr(ptr) }).to_str() else {
        return None;
    };
    let value = value.trim();
    (!value.is_empty()).then(|| PathBuf::from(value))
}

fn optional_effective_color_scheme_arg(ptr: *const c_char) -> Option<EffectiveColorScheme> {
    if ptr.is_null() {
        return None;
    }
    let Ok(value) = (unsafe { CStr::from_ptr(ptr) }).to_str() else {
        return None;
    };
    match value.trim().to_ascii_lowercase().as_str() {
        "dark" | "night" => Some(EffectiveColorScheme::Dark),
        "light" | "day" => Some(EffectiveColorScheme::Light),
        _ => None,
    }
}

fn to_cstring(s: &str) -> *mut c_char {
    CString::new(s)
        .map(|cs| cs.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

unsafe fn free_cstring(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

#[cfg(test)]
#[path = "../../keytao-core/tests/support/smoke_fixture.rs"]
/// cbindgen:ignore
mod smoke_fixture;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prediction_overlay_notifies_and_keeps_navigation_in_core() {
        use std::sync::{mpsc, OnceLock};
        use std::time::Duration;

        const CHILD: &str = "KEYTAO_FFI_PREDICTION_CHILD";
        if std::env::var_os(CHILD).is_none() {
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "tests::prediction_overlay_notifies_and_keeps_navigation_in_core",
                ])
                .env(CHILD, "1")
                .status()
                .unwrap();
            assert!(status.success());
            return;
        }

        static REQUESTS: Mutex<Vec<serde_json::Value>> = Mutex::new(Vec::new());

        unsafe extern "C" fn predict(raw: *const c_char, _: *mut c_void) -> *mut c_char {
            if let Ok(request) = serde_json::from_slice(unsafe { CStr::from_ptr(raw) }.to_bytes()) {
                lock_ignore_poison(&REQUESTS).push(request);
            }
            CString::new(
                r#"[{"text":"乙","kind":"correction","replace":"甲","deleteChars":1},{"text":"测试","kind":"word"}]"#,
            )
            .unwrap()
            .into_raw()
        }

        unsafe extern "C" fn release(raw: *mut c_char) {
            drop(unsafe { CString::from_raw(raw) });
        }

        extern "C" fn notify(ctx: *mut c_void) {
            let sender = unsafe { &*ctx.cast::<mpsc::Sender<()>>() };
            let _ = sender.send(());
        }

        fn decode(raw: *mut c_char) -> serde_json::Value {
            assert!(!raw.is_null());
            let json = serde_json::from_slice(unsafe { CStr::from_ptr(raw) }.to_bytes());
            unsafe { keytao_free_string(raw) };
            json.unwrap()
        }

        let dir = smoke_fixture::scratch_dir("ffi-prediction");
        smoke_fixture::write(&dir).unwrap();
        std::fs::write(
            dir.join(keytao_core::english_mode::SETTINGS_FILE),
            r#"{"cloudPrediction":{"enabled":true,"trigger":"space","composing":true}}"#,
        )
        .unwrap();
        ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned())
            .init()
            .unwrap();
        let arg = CString::new(dir.to_string_lossy().as_ref()).unwrap();
        unsafe {
            keytao_set_custom_prediction_provider(Some(predict), Some(release), std::ptr::null_mut())
        };
        assert!(keytao_init(arg.as_ptr(), arg.as_ptr()));

        static NOTIFICATIONS: OnceLock<mpsc::Sender<()>> = OnceLock::new();
        let (send, receive) = mpsc::channel();
        let sender = NOTIFICATIONS.get_or_init(|| send);
        keytao_set_prediction_callback(Some(notify), std::ptr::from_ref(sender).cast_mut().cast());
        let session = keytao_try_create_spare_session();
        assert!(!session.is_null());
        for ch in smoke_fixture::CODE.chars() {
            decode(keytao_session_process_key_json(session, ch as u32, 0));
        }
        assert_ne!(
            decode(keytao_session_commit_composition_json(session))["committed"],
            ""
        );
        assert!(!keytao_key_policy_should_bypass(session, key_policy::XK_SPACE, 0));
        assert_eq!(
            decode(keytao_session_process_key_json(session, key_policy::XK_SPACE, 0))["accepted"],
            true
        );
        let mut prediction = loop {
            receive.recv_timeout(Duration::from_secs(5)).unwrap();
            let snapshot = decode(keytao_session_state_json(session));
            if snapshot["prediction"] == true {
                break snapshot;
            }
        };
        let request = lock_ignore_poison(&REQUESTS).last().unwrap().clone();
        assert!(request["context"]
            .as_str()
            .is_some_and(|context| !context.is_empty()));
        assert!(request.get("composing").is_none());
        assert_eq!(prediction["prediction"], true);
        assert_eq!(prediction["prediction_loading"], false);
        assert!(prediction["cloud_start"].is_null());
        assert_eq!(prediction["cloud_focused"], true);
        assert!(prediction["candidates"][0]["comment"].is_null());
        let correction = &prediction["candidatePanel"]["candidates"][0];
        assert_eq!(correction["replace"], "甲");
        assert_eq!(correction["deleteChars"], 1);
        assert_eq!(correction["replaceTail"], "甲");
        let _ = &mut prediction;
        for key in [
            key_policy::XK_TAB,
            key_policy::XK_ESCAPE,
            key_policy::XK_LEFT,
            key_policy::XK_RIGHT,
            key_policy::XK_UP,
            key_policy::XK_DOWN,
        ] {
            assert!(!keytao_key_policy_should_bypass(session, key, 0));
        }
        let replacement = decode(keytao_session_select_candidate_json(session, 0));
        assert_eq!(replacement["delete_before"], 1);
        assert_eq!(replacement["replace_original"], "甲");
        assert_eq!(replacement["committed"], "乙");
        keytao_clear_prediction_context();
        assert_eq!(decode(keytao_session_state_json(session))["prediction"], false);
        assert!(keytao_key_policy_should_bypass(session, key_policy::XK_SPACE, 0));

        // Verify in-composition cloud prediction arrives with cloud_start serialized.
        for ch in smoke_fixture::CODE.chars() {
            decode(keytao_session_process_key_json(session, ch as u32, 0));
        }
        let composing = loop {
            receive.recv_timeout(Duration::from_secs(5)).unwrap();
            let snapshot = decode(keytao_session_state_json(session));
            if !snapshot["cloud_start"].is_null() {
                break snapshot;
            }
        };
        let request = lock_ignore_poison(&REQUESTS).last().unwrap().clone();
        assert_eq!(request["composing"]["input"], smoke_fixture::CODE);
        assert!(request["composing"]["candidates"].is_array());
        assert_eq!(composing["prediction"], false);
        assert_eq!(composing["prediction_loading"], false);
        let cloud_start = composing["cloud_start"].as_u64().expect("cloud_start serialized") as usize;
        assert!(cloud_start >= 1);
        assert_eq!(composing["candidates"][cloud_start]["text"], "乙");
        assert_eq!(composing["candidates"][cloud_start]["replace"], "甲");
        assert_eq!(composing["candidates"][cloud_start + 1]["text"], "测试");
        assert!(composing["candidates"][cloud_start + 1]["comment"].is_null());
        assert_eq!(composing["cloud_focused"], false);
        let focused = decode(keytao_session_process_key_json(
            session,
            key_policy::XK_UP,
            0,
        ));
        assert_eq!(focused["cloud_focused"], true);
        assert_eq!(focused["highlightedCandidateIndex"], cloud_start);
        assert_eq!(focused["committed"], "");
        let tab_committed = decode(keytao_session_process_key_json(
            session,
            key_policy::XK_TAB,
            0,
        ));
        assert_eq!(tab_committed["committed"], "乙");
        assert_eq!(tab_committed["cloud_focused"], false);

        unsafe { keytao_set_custom_prediction_provider(None, None, std::ptr::null_mut()) };
        assert!(decode(keytao_session_state_json(session))["cloud_start"].is_null());
        keytao_set_prediction_callback(None, std::ptr::null_mut());
        keytao_destroy_session(session);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn spare_session_creation_skips_in_flight_session_calls() {
        let _active_session = read_ignore_poison(&SESSION_EPOCH);
        assert!(keytao_try_create_spare_session().is_null());
    }

    #[test]
    fn isolated_keyboard_readiness_uses_the_selected_engine() {
        let rime_ready = || {
            Some(keytao_core::SchemaInstallState {
                installed: true,
                deployed: true,
                schemas: vec!["example".into()],
            })
        };
        assert_eq!(isolated_keyboard_schema_state(Some(true), || None), 2);
        assert_eq!(isolated_keyboard_schema_state(Some(false), rime_ready), 1);
        assert_eq!(isolated_keyboard_schema_state(Some(false), || None), 0);
        assert_eq!(isolated_keyboard_schema_state(None, rime_ready), 2);
        assert_eq!(isolated_keyboard_schema_state(None, || None), -1);
    }

    #[test]
    fn keyboard_json_ffi_returns_null_for_an_unreadable_keyboard_file() {
        let dir = smoke_fixture::scratch_dir("ffi-keyboard-unreadable");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("keyboard.yaml");
        let path_arg = CString::new(path.to_string_lossy().as_ref()).unwrap();
        let missing = keytao_resolve_keyboard_json(std::ptr::null(), path_arg.as_ptr());
        assert!(!missing.is_null());
        unsafe { free_cstring(missing) };
        // Damaged content still gives a keyboard to type on; only a path that cannot be read is null.
        std::fs::write(&path, [0xff, 0xfe]).unwrap();
        let damaged = keytao_resolve_keyboard_json(std::ptr::null(), path_arg.as_ptr());
        assert!(!damaged.is_null());
        unsafe { free_cstring(damaged) };
        std::fs::remove_file(&path).unwrap();
        std::fs::create_dir(&path).unwrap();
        assert!(keytao_resolve_keyboard_json(std::ptr::null(), path_arg.as_ptr()).is_null());
    }

    #[test]
    fn theme_json_ffi_resolves_desktop_scale_and_preserves_mobile_values() {
        let dir = smoke_fixture::scratch_dir("ffi-renderer-theme");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("theme.yaml");
        std::fs::write(&path, "font:\n  size: 30\n").unwrap();
        let path_arg = CString::new(path.to_string_lossy().as_ref()).unwrap();
        let scheme = CString::new("light").unwrap();
        let theme = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&path),
            EffectiveColorScheme::Light,
        );
        let expected = keytao_theme::scaled_candidate_panel(&theme);
        let json = keytao_resolve_renderer_theme_json_with_system_scheme(
            std::ptr::null(),
            path_arg.as_ptr(),
            scheme.as_ptr(),
        );
        assert!(!json.is_null());
        let actual: serde_json::Value =
            serde_json::from_str(unsafe { CStr::from_ptr(json) }.to_str().unwrap()).unwrap();
        unsafe { free_cstring(json) };
        assert_eq!(actual["font"]["labelSize"], expected.font.label_size);
        assert_eq!(actual["panel"]["paddingX"], expected.panel.padding_x);
        assert_eq!(actual["mobile"], theme.mobile);
        assert_eq!(
            actual["candidate"]["preeditCaretColor"],
            serde_json::to_value(keytao_theme::preedit_caret_color(
                theme.candidate.foreground
            ))
            .unwrap()
        );
        let json = keytao_resolve_theme_json_with_system_scheme(
            std::ptr::null(),
            path_arg.as_ptr(),
            scheme.as_ptr(),
        );
        let legacy: serde_json::Value =
            serde_json::from_str(unsafe { CStr::from_ptr(json) }.to_str().unwrap()).unwrap();
        unsafe { free_cstring(json) };
        assert_eq!(legacy["font"]["labelSize"], theme.font.label_size);
        assert!(legacy["candidate"].get("preeditCaretColor").is_none());
        assert!(legacy["panel"].get("shadowStyle").is_none());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn refresh_current_theme_ffi_updates_outdated_source_and_preserves_manual_edits() {
        let dir = smoke_fixture::scratch_dir("ffi-refresh-theme");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("theme.yaml");
        let path_arg = CString::new(path.to_string_lossy().as_ref()).unwrap();
        let scheme = CString::new("light").unwrap();

        // Missing file is a safe no-op and does not create theme.yaml.
        assert!(!keytao_refresh_current_theme(path_arg.as_ptr()));
        assert!(!path.exists());

        // Built-in liquid-glass is already up to date after apply_theme.
        let liquid_id = CString::new("keytao.liquid-glass").unwrap();
        assert!(keytao_apply_theme(path_arg.as_ptr(), liquid_id.as_ptr()));
        assert!(!keytao_refresh_current_theme(path_arg.as_ptr()));

        // Simulate an outdated compiled theme.yaml whose source has been upgraded
        // (intact compiledHash, newer source definition).
        let themes_dir = dir.join("themes");
        std::fs::create_dir_all(&themes_dir).unwrap();
        let source_path = themes_dir.join("my.refresh-test.yaml");
        std::fs::write(
            &source_path,
            r##"version: 3
meta: {id: my.refresh-test, name: Refresh Test, appearance: both}
light:
  pc:
    panel: {background: "#FAFCFFD8", shadow: false}
"##,
        )
        .unwrap();
        let custom_id = CString::new("my.refresh-test").unwrap();
        assert!(keytao_apply_theme(path_arg.as_ptr(), custom_id.as_ptr()));

        std::fs::write(
            &source_path,
            r##"version: 3
meta: {id: my.refresh-test, name: Refresh Test, appearance: both}
light:
  pc:
    panel: {background: "#F5F9FFBA", shadow: true}
"##,
        )
        .unwrap();

        // First FFI refresh updates theme.yaml to the upgraded source.
        assert!(keytao_refresh_current_theme(path_arg.as_ptr()));
        let json = keytao_resolve_renderer_theme_json_with_system_scheme(
            std::ptr::null(),
            path_arg.as_ptr(),
            scheme.as_ptr(),
        );
        assert!(!json.is_null());
        let resolved: serde_json::Value =
            serde_json::from_str(unsafe { CStr::from_ptr(json) }.to_str().unwrap()).unwrap();
        unsafe { free_cstring(json) };
        assert_eq!(resolved["panel"]["shadow"], true);
        assert_eq!(resolved["panel"]["background"]["alpha"], 0xBA);

        // Second FFI refresh is idempotent.
        assert!(!keytao_refresh_current_theme(path_arg.as_ptr()));

        // A manual edit to theme.yaml without updating compiledHash is preserved.
        let edited = std::fs::read_to_string(&path)
            .unwrap()
            .replace("#F5F9FFBA", "#FFE0E8CC");
        std::fs::write(&path, edited).unwrap();
        assert!(!keytao_refresh_current_theme(path_arg.as_ptr()));
        assert!(std::fs::read_to_string(&path).unwrap().contains("#FFE0E8CC"));

        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn appearance_ffi_round_trip_preserves_old_writes_and_resets_overrides() {
        let dir = smoke_fixture::scratch_dir("ffi-appearance");
        let path = dir.join("theme.yaml");
        let path_arg = CString::new(path.to_string_lossy().as_ref()).unwrap();
        let scheme = CString::new("dark").unwrap();
        let accent = CString::new("#123456").unwrap();
        let background = CString::new("#654321").unwrap();
        let empty = CString::new("").unwrap();
        assert!(keytao_write_theme_appearance(
            path_arg.as_ptr(),
            scheme.as_ptr(),
            accent.as_ptr(),
            24.0,
            background.as_ptr(),
        ));
        assert!(keytao_write_theme_ui(
            path_arg.as_ptr(),
            scheme.as_ptr(),
            std::ptr::null(),
        ));
        let theme = resolve_theme_from_paths(None, Some(&path));
        assert_eq!(theme.ui.corner_radius, Some(24.0));
        assert_eq!(theme.panel.background.red, 0x65);
        assert_eq!(theme.panel.background.alpha, 0xFF);
        let before = std::fs::read(&path).unwrap();
        for invalid in [f32::NAN, f32::INFINITY, f32::NEG_INFINITY] {
            assert!(!keytao_write_theme_appearance(
                path_arg.as_ptr(),
                scheme.as_ptr(),
                accent.as_ptr(),
                invalid,
                background.as_ptr(),
            ));
            assert_eq!(std::fs::read(&path).unwrap(), before);
        }
        assert!(keytao_write_theme_appearance(
            path_arg.as_ptr(),
            scheme.as_ptr(),
            empty.as_ptr(),
            -1.0,
            empty.as_ptr(),
        ));
        let theme = resolve_theme_from_paths(None, Some(&path));
        // Back to the untouched default look of today for this platform.
        let fresh_path = dir.join("fresh-theme.yaml");
        let fresh_arg = CString::new(fresh_path.to_string_lossy().as_ref()).unwrap();
        assert!(keytao_write_theme_ui(
            fresh_arg.as_ptr(),
            scheme.as_ptr(),
            std::ptr::null(),
        ));
        let expected = resolve_theme_from_paths(None, Some(&fresh_path));
        assert_eq!(theme.ui.corner_radius, expected.ui.corner_radius);
        assert_eq!(theme.ui.background_color, expected.ui.background_color);
        assert_eq!(theme.ui.accent_color, expected.ui.accent_color);
        assert_eq!(theme.panel.background, expected.panel.background);
        assert_eq!(theme.panel.corner_radius, expected.panel.corner_radius);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn an_uninstalled_directory_does_not_retire_the_working_runtime() {
        const CHILD: &str = "KEYTAO_FFI_INVALID_INIT_CHILD";
        // This test needs a real runtime; keep it out of the process
        // running the existing ABI tests, which deliberately start uninitialized.
        if std::env::var_os(CHILD).is_none() {
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "tests::an_uninstalled_directory_does_not_retire_the_working_runtime",
                    "--nocapture",
                ])
                .env(CHILD, "1")
                .status()
                .unwrap();
            assert!(status.success(), "isolated FFI runtime regression failed");
            return;
        }
        let dir = smoke_fixture::scratch_dir("ffi-valid-runtime");
        smoke_fixture::write(&dir).unwrap();
        let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned());
        runtime.init().unwrap();
        let arg = CString::new(dir.to_string_lossy().as_ref()).unwrap();
        assert!(keytao_init(arg.as_ptr(), arg.as_ptr()));
        let session = keytao_create_session();
        assert!(!session.is_null());
        for ch in smoke_fixture::CODE.chars() {
            let state = keytao_session_process_key_json(session, ch as u32, 0);
            assert!(!state.is_null());
            unsafe { keytao_free_string(state) };
        }
        let generation = keytao_session_pool_generation();
        let spare = keytao_try_create_spare_session();
        assert!(!spare.is_null());
        assert_eq!(keytao_session_pool_generation(), generation);
        let state = keytao_session_state_json(spare);
        assert!(!state.is_null());
        let state_json: serde_json::Value =
            serde_json::from_str(unsafe { CStr::from_ptr(state) }.to_str().unwrap()).unwrap();
        assert_eq!(state_json["preedit"], "");
        unsafe { keytao_free_string(state) };
        let undeployed = dir.join("undeployed");
        smoke_fixture::write(&undeployed).unwrap();
        for invalid in [dir.join("uninstalled"), undeployed] {
            let invalid = CString::new(invalid.to_string_lossy().as_ref()).unwrap();
            assert!(!keytao_init(invalid.as_ptr(), invalid.as_ptr()));
            assert!(keytao_is_initialized());
            let state = keytao_session_state_json(session);
            assert!(
                !state.is_null(),
                "failed validation must preserve the old handle"
            );
            assert_eq!(
                serde_json::from_str::<serde_json::Value>(
                    unsafe { CStr::from_ptr(state) }.to_str().unwrap()
                )
                .unwrap()["preedit"],
                smoke_fixture::CODE
            );
            unsafe { keytao_free_string(state) };
        }

        // A genuine switch still retires the old handle and creates a usable
        // replacement. Deploy through core first, as the containing app does.
        let second = smoke_fixture::scratch_dir("ffi-second-runtime");
        smoke_fixture::write(&second).unwrap();
        ImeRuntime::with_dirs(&second, second.to_string_lossy().into_owned())
            .init()
            .unwrap();
        let arg = CString::new(second.to_string_lossy().as_ref()).unwrap();
        assert!(keytao_init(arg.as_ptr(), arg.as_ptr()));
        assert!(keytao_session_state_json(session).is_null());
        assert_ne!(keytao_session_pool_generation(), generation);
        assert!(keytao_session_state_json(spare).is_null());
        keytao_destroy_session(spare);
        let replacement = keytao_create_session();
        assert!(!replacement.is_null());
        let state = keytao_session_process_key_json(replacement, b'a' as u32, 0);
        assert!(!state.is_null());
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(
                unsafe { CStr::from_ptr(state) }.to_str().unwrap()
            )
            .unwrap()["accepted"],
            true
        );
        unsafe { keytao_free_string(state) };
        keytao_destroy_session(session);
        keytao_destroy_session(replacement);
        let _ = std::fs::remove_dir_all(dir);
        let _ = std::fs::remove_dir_all(second);
    }

    #[test]
    fn guard_turns_a_panic_into_the_default_value() {
        let value = guard("test", -1, || panic!("boom"));
        assert_eq!(value, -1);
        assert_eq!(guard("test", -1, || 7), 7);
        // A payload that is neither &str nor String must not send the reporting
        // path looking for one it cannot produce.
        assert_eq!(guard("test", 5, || std::panic::panic_any(42u32)), 5);
    }

    struct PanicsWhenFormatted;

    impl std::fmt::Display for PanicsWhenFormatted {
        fn fmt(&self, _: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            panic!("formatting exploded");
        }
    }

    #[test]
    fn reporting_an_error_cannot_panic_past_the_abi_boundary() {
        // Whatever makes the log line fail — a closed stderr, a Display that
        // panics — must stop here. Unwinding out of this call would cross an
        // `extern "C"` frame and abort the process while the user is typing.
        log_error(format_args!("test: {}", PanicsWhenFormatted));
        // Same failure on the path guard itself uses after catching a panic.
        let reported = std::panic::catch_unwind(|| {
            guard("test", 0, || panic!("boom"));
            log_error(format_args!("test: {}", PanicsWhenFormatted));
            1
        });
        assert_eq!(reported.ok(), Some(1));
    }

    #[test]
    fn text_to_keysym_never_lands_in_the_function_key_block() {
        let full_width_paren = CString::new("（").unwrap();
        assert_eq!(
            keytao_text_to_keysym(full_width_paren.as_ptr()),
            key_policy::XK_UNICODE_BASE | 0xff08
        );
        let letter = CString::new("a").unwrap();
        assert_eq!(keytao_text_to_keysym(letter.as_ptr()), 0x61);
        let pair = CString::new("ab").unwrap();
        assert_eq!(keytao_text_to_keysym(pair.as_ptr()), 0);
        assert_eq!(keytao_text_to_keysym(std::ptr::null()), 0);
    }

    #[test]
    fn utf16_offsets_count_surrogate_pairs() {
        let text = CString::new("a𝄞b").unwrap();
        assert_eq!(keytao_utf16_offset_from_chars(text.as_ptr(), 0), 0);
        assert_eq!(keytao_utf16_offset_from_chars(text.as_ptr(), 1), 1);
        assert_eq!(keytao_utf16_offset_from_chars(text.as_ptr(), 2), 3);
        assert_eq!(keytao_utf16_offset_from_chars(text.as_ptr(), 3), 4);
    }

    #[test]
    fn key_policy_helpers_are_reachable_through_the_c_abi() {
        assert!(keytao_key_policy_is_enter(key_policy::XK_RETURN));
        assert!(keytao_key_policy_is_enter(key_policy::XK_KP_ENTER));
        assert!(!keytao_key_policy_is_enter(0x61));
        // A null session has no state to judge, so nothing is bypassed.
        assert!(!keytao_key_policy_should_bypass(
            std::ptr::null_mut(),
            key_policy::XK_LEFT,
            0
        ));
    }

    #[test]
    fn ui_capabilities_default_to_a_soft_keyboard_bar_until_declared() {
        // The JSON API was written for the iOS candidate bar; a frontend with a
        // real panel has to say so before it gets vertical layouts.
        assert!(!current_ui_capabilities().supports_vertical);
        keytao_set_ui_capabilities(true, true, true, true, true, false);
        assert!(current_ui_capabilities().supports_vertical);
        *lock_ignore_poison(&UI_CAPABILITIES) = None;
    }

    #[test]
    fn stamp_accessors_report_what_keytao_core_writes() {
        let dir = std::env::temp_dir().join(format!("keytao-ffi-stamp-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let dir_arg = CString::new(dir.to_string_lossy().as_ref()).unwrap();

        let stamp = keytao_core::ReloadStamp::write(&dir).unwrap();
        let path = keytao_reload_stamp_path_at(dir_arg.as_ptr());
        assert!(!path.is_null());
        assert_eq!(
            unsafe { CStr::from_ptr(path) }.to_str().unwrap(),
            stamp.to_string_lossy()
        );
        unsafe { keytao_free_string(path) };

        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Poison a mutex the way a panic inside a guarded export would.
    fn poison<T: Send + 'static>(mutex: &'static Mutex<T>) {
        let panicked = std::thread::spawn(move || {
            let _held = lock_ignore_poison(mutex);
            panic!("boom");
        })
        .join();
        assert!(panicked.is_err());
        assert!(mutex.is_poisoned());
    }

    #[test]
    fn a_poisoned_global_does_not_disable_the_library() {
        // guard() already contained the panic and told the caller it failed.
        // Refusing every later call on top of that would leave the user without
        // an input method until the process restarts.
        lock_ignore_poison(&GLOBAL).initialized = true;
        poison(&GLOBAL);

        assert!(keytao_is_initialized());
        assert!(keytao_create_session().is_null());
        assert!(keytao_session_reset_json(std::ptr::null_mut()).is_null());
        assert!(!keytao_reload());

        lock_ignore_poison(&GLOBAL).initialized = false;
        GLOBAL.clear_poison();
    }

    #[test]
    fn a_poisoned_theme_lock_does_not_freeze_the_theme() {
        poison(&THEME_SOURCES);

        // With the poison honored, the resolver would never be installed again
        // and every later key would render against a default theme.
        keytao_set_theme_paths(std::ptr::null(), std::ptr::null());
        assert!(lock_ignore_poison(&THEME_SOURCES).is_some());
        let _ = current_theme();

        THEME_SOURCES.clear_poison();
    }

    #[test]
    fn a_rejected_init_does_not_retire_live_sessions() {
        // Sessions are retired by bumping the epoch, which is irreversible: a
        // call that never reached librime must not cost the frontend the
        // composition it is holding.
        let before = *read_ignore_poison(&SESSION_EPOCH);
        assert!(!keytao_init(std::ptr::null(), std::ptr::null()));

        let not_utf8 = [0xffu8, 0x00];
        let not_utf8 = not_utf8.as_ptr() as *const c_char;
        let ok = CString::new("/tmp/keytao-ffi-init").unwrap();
        assert!(!keytao_init(not_utf8, ok.as_ptr()));
        assert!(!keytao_init(ok.as_ptr(), not_utf8));

        assert_eq!(*read_ignore_poison(&SESSION_EPOCH), before);
    }

    #[test]
    fn init_never_deadlocks_against_the_session_exports() {
        // keytao_init() retires handles under a write guard that every session
        // export holds for reading, and both go on to take `GLOBAL` and then
        // keytao-core's locks. Anything acquiring them in the other order hangs
        // the input method for good, so the chain is driven from several
        // threads at once. The directory has no scheme in it, so init fails
        // before librime is touched but after the whole lock chain was walked.
        let dir = std::env::temp_dir().join(format!("keytao-ffi-init-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let user_dir = dir.to_string_lossy().into_owned();

        std::thread::scope(|scope| {
            for _ in 0..4 {
                let user_dir = user_dir.clone();
                scope.spawn(move || {
                    let user = CString::new(user_dir).unwrap();
                    let shared = CString::new("").unwrap();
                    for _ in 0..50 {
                        assert!(!keytao_init(user.as_ptr(), shared.as_ptr()));
                    }
                });
            }
            for _ in 0..4 {
                scope.spawn(|| {
                    for _ in 0..50 {
                        assert!(keytao_create_session().is_null());
                        assert!(keytao_session_reset_json(std::ptr::null_mut()).is_null());
                        assert!(keytao_session_state_json(std::ptr::null_mut()).is_null());
                        keytao_destroy_session(std::ptr::null_mut());
                    }
                });
            }
            // The reload path pins the epoch too, so it has to take it in the
            // same order as everything else. No test ever installs a runtime,
            // so both calls bail out before librime — after walking the chain.
            for _ in 0..2 {
                scope.spawn(|| {
                    for _ in 0..50 {
                        assert!(!keytao_reload());
                        assert!(!keytao_reload_if_stamp_changed());
                    }
                });
            }
        });

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_session_lost_to_a_directory_switch_is_asked_for_once_more() {
        // keytao-core reports this verbatim when librime came up for other
        // directories between its own initialization and the session it was
        // about to create. Failing the call on it would cost the frontend a
        // session over a race that a second attempt settles.
        let raced = || Err::<u32, String>("librime is running for other data directories".into());
        assert!(librime_switched_directories(&raced().unwrap_err()));

        let attempts = std::cell::Cell::new(0);
        let result = retry_once_on_directory_switch(|| {
            attempts.set(attempts.get() + 1);
            if attempts.get() == 1 {
                raced()
            } else {
                Ok(7)
            }
        });
        assert_eq!(result, Ok(7));
        assert_eq!(attempts.get(), 2);

        // A race that is still lost gives up: retrying further would be a loop
        // against whoever keeps switching librime.
        let attempts = std::cell::Cell::new(0);
        let result = retry_once_on_directory_switch(|| {
            attempts.set(attempts.get() + 1);
            raced()
        });
        assert!(result.is_err());
        assert_eq!(attempts.get(), 2);

        // Every other failure is real, and a retry would only repeat the
        // deployment checks keytao-core just failed.
        let attempts = std::cell::Cell::new(0);
        let result = retry_once_on_directory_switch(|| {
            attempts.set(attempts.get() + 1);
            Err::<u32, String>("no KeyTao scheme is installed".into())
        });
        assert!(result.is_err());
        assert_eq!(attempts.get(), 1);
    }

    #[test]
    fn every_capability_maps_to_its_own_bit() {
        // A frontend disables a control on a single bit, so a bit that stands
        // for the wrong entry point makes it hide paging and offer selection
        // librime cannot do.
        let mut seen = 0;
        for (bit, capabilities) in [
            (
                KEYTAO_CAP_CANDIDATE_SELECTION,
                EngineCapabilities {
                    candidate_selection: true,
                    ..EngineCapabilities::none()
                },
            ),
            (
                KEYTAO_CAP_GLOBAL_CANDIDATE_SELECTION,
                EngineCapabilities {
                    global_candidate_selection: true,
                    ..EngineCapabilities::none()
                },
            ),
            (
                KEYTAO_CAP_CANDIDATE_HIGHLIGHT,
                EngineCapabilities {
                    candidate_highlight: true,
                    ..EngineCapabilities::none()
                },
            ),
            (
                KEYTAO_CAP_CANDIDATE_DELETION,
                EngineCapabilities {
                    candidate_deletion: true,
                    ..EngineCapabilities::none()
                },
            ),
            (
                KEYTAO_CAP_NATIVE_PAGING,
                EngineCapabilities {
                    native_paging: true,
                    ..EngineCapabilities::none()
                },
            ),
        ] {
            assert_eq!(capability_bits(capabilities), bit);
            assert_eq!(seen & bit, 0, "two capabilities share a bit");
            seen |= bit;
        }
        assert_eq!(capability_bits(EngineCapabilities::none()), 0);
    }

    #[test]
    fn capabilities_reach_the_c_abi_as_bits() {
        let expected = keytao_core::engine_capabilities();
        let bits = keytao_engine_capabilities();
        assert_eq!(bits, capability_bits(expected));
        // The librime this crate is linked against has the official entry
        // points; reporting none of them would send every frontend back to
        // synthesized select keys and `-`/`=`.
        assert_ne!(bits, 0, "the host librime reports no capability at all");

        // A handle that cannot reach librime cannot select or page either.
        assert_eq!(keytao_session_capabilities(std::ptr::null_mut()), 0);
    }

    #[test]
    fn a_deployment_that_lands_during_a_reload_stays_pending() {
        // The signal is installed the way keytao_init() installs it and then
        // driven through the peek/commit pair keytao_reload() uses. Committing
        // whatever is on disk *after* the reload instead would mark the second
        // deployment as loaded and leave the frontend on the old dictionaries.
        let dir = std::env::temp_dir().join(format!("keytao-ffi-signal-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        *lock_ignore_poison(&RELOAD_SIGNAL) = Some(ReloadSignal::new(&dir));

        assert!(stamp_changed_peek().is_none(), "nothing was deployed yet");
        assert!(keytao_loaded_reload_stamp_signature().is_null());

        ReloadStamp::write(&dir).unwrap();
        let (path, _) = stamp_changed_peek().expect("a written stamp is a reload request");
        assert_eq!(path, ReloadStamp::path(&dir));

        // reload_now()'s order: snapshot, reload, commit the snapshot. A second
        // deployment finishes while that reload is still running.
        let (path, loading) = begin_reload().unwrap();
        let applied = loading.clone().unwrap();
        std::fs::write(&path, "deployed again\n").unwrap();
        mark_deployment_loaded(&path, loading);
        let signature = keytao_loaded_reload_stamp_signature();
        assert_eq!(c_string_arg(signature, "signature").unwrap(), applied);
        unsafe { keytao_free_string(signature) };

        let (_, pending) =
            stamp_changed_peek().expect("the deployment that landed mid-reload is still pending");
        let (path, loading) = begin_reload().unwrap();
        assert_eq!(loading.as_deref(), Some(pending.as_str()));
        mark_deployment_loaded(&path, loading);
        assert!(
            stamp_changed_peek().is_none(),
            "a reload that saw the latest stamp settles"
        );

        *lock_ignore_poison(&RELOAD_SIGNAL) = None;
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn english_dictionary_json_keeps_candidates_enabled_and_shows_english_hint() {
        let mut state = ImeState::empty();
        state.schema_id = "easy_en".into();
        state.schema_name = "Easy English".into();
        state.chord_composer = true;
        let value: serde_json::Value = serde_json::from_str(&state_json(state, true)).unwrap();
        assert_eq!(value["asciiMode"], false);
        assert_eq!(value["chordComposer"], true);
        assert_eq!(value["englishMode"], true);
        assert_eq!(value["schemaId"], "easy_en");
        assert_eq!(value["modeHint"]["asciiMode"], true);
        assert_eq!(value["accepted"], true);
    }

    #[test]
    fn session_exports_refuse_a_null_handle() {
        assert!(keytao_session_state_json(std::ptr::null_mut()).is_null());
        assert!(keytao_session_process_key_json(std::ptr::null_mut(), 0x61, 0).is_null());
        assert!(keytao_session_process_modifier_tap_json(std::ptr::null_mut(), 0xffe1).is_null());
        assert!(keytao_session_process_key_with_panel_json(
            std::ptr::null_mut(),
            0xff52,
            0,
            true,
            true
        )
        .is_null());
        assert!(keytao_session_process_enter_json(std::ptr::null_mut()).is_null());
        assert!(keytao_session_select_candidate_json(std::ptr::null_mut(), 0).is_null());
        assert!(keytao_session_change_page_json(std::ptr::null_mut(), false).is_null());
        assert!(keytao_session_commit_composition_json(std::ptr::null_mut()).is_null());
        assert!(keytao_session_clear_composition_json(std::ptr::null_mut()).is_null());
        assert!(keytao_session_set_input_policy_json(std::ptr::null_mut(), false, false).is_null());
        assert!(!keytao_session_get_ascii_mode(std::ptr::null_mut()));
        assert!(!keytao_session_get_english_mode(std::ptr::null_mut()));
        // Destroying nothing is not an error either.
        keytao_destroy_session(std::ptr::null_mut());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_ai_shortcuts_json_reflects_defaults_custom_disabled_and_conflicts() {
        use keytao_core::ai_shortcuts::{
            AiShortcut, AiShortcutAction, AiShortcutPlatform, write_ai_shortcut, write_voice_hotkey,
        };
        use keytao_core::switcher_model::{SwitcherHotkey, write_switcher_hotkey};

        assert!(keytao_ai_shortcuts_json_at(std::ptr::null()).is_null());

        let dir =
            std::env::temp_dir().join(format!("keytao-ffi-ai-shortcuts-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let c_dir = CString::new(dir.to_string_lossy().as_ref()).unwrap();

        let read_json = || -> serde_json::Value {
            let ptr = keytao_ai_shortcuts_json_at(c_dir.as_ptr());
            assert!(!ptr.is_null());
            let raw = c_string_arg(ptr, "ai_shortcuts").unwrap();
            unsafe { keytao_free_string(ptr) };
            serde_json::from_str(&raw).unwrap()
        };

        let defaults = read_json();
        assert_eq!(defaults["assistant"]["display"], "⌃⌥A");
        assert_eq!(defaults["assistant"]["isDefault"], true);
        assert_eq!(defaults["liveTranslate"]["display"], "⌃⌥T");
        assert_eq!(defaults["livePolish"]["display"], "⌃⌥P");
        assert_eq!(defaults["voice"]["display"], "⌃⌥R");
        assert_eq!(defaults["voice"]["isDefault"], true);
        assert_eq!(defaults["voice"]["spec"], "Control+Alt+r");
        assert_eq!(defaults["voice"]["key"], u32::from(b'r'));
        assert_eq!(
            defaults["voice"]["modifiers"],
            keytao_core::RIME_MOD_CONTROL | keytao_core::RIME_MOD_ALT
        );

        write_ai_shortcut(
            &dir,
            AiShortcutPlatform::MacOs,
            AiShortcutAction::Assistant,
            &AiShortcut::parse("F8").unwrap(),
            true,
        )
        .unwrap();
        write_ai_shortcut(
            &dir,
            AiShortcutPlatform::MacOs,
            AiShortcutAction::LivePolish,
            &AiShortcut::Disabled,
            true,
        )
        .unwrap();
        write_voice_hotkey(
            &dir,
            AiShortcutPlatform::MacOs,
            &AiShortcut::parse("F9").unwrap(),
            true,
        )
        .unwrap();
        write_switcher_hotkey(&dir, &SwitcherHotkey::parse("Control+Alt+t").unwrap()).unwrap();

        let updated = read_json();
        assert_eq!(updated["assistant"]["display"], "F8");
        assert_eq!(updated["assistant"]["isDefault"], false);
        assert_eq!(updated["assistant"]["key"], 0xffc5);
        assert_eq!(updated["assistant"]["modifiers"], 0);
        assert!(updated["liveTranslate"].is_null());
        assert!(updated["livePolish"].is_null());
        assert_eq!(updated["voice"]["display"], "F9");
        assert_eq!(updated["voice"]["isDefault"], false);
        assert_eq!(updated["voice"]["key"], 0xffc6);
        assert_eq!(updated["voice"]["modifiers"], 0);

        write_voice_hotkey(&dir, AiShortcutPlatform::MacOs, &AiShortcut::Disabled, true).unwrap();
        let disabled_voice = read_json();
        assert!(disabled_voice["voice"].is_null());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn set_switch_options_json_rejects_malformed_empty_overlong_and_unknown() {
        let dir =
            std::env::temp_dir().join(format!("keytao-ffi-switch-opts-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("default.yaml"),
            "config_version: \"1\"\nschema_list:\n  - schema: keytao_ffi_smoke\nswitcher:\n  hotkeys: [F4]\n",
        )
        .unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: keytao_ffi_smoke\n",
        )
        .unwrap();
        std::fs::write(
            dir.join("keytao_ffi_smoke.schema.yaml"),
            concat!(
                "schema:\n  schema_id: keytao_ffi_smoke\n  name: FFI Smoke\n",
                "switches:\n",
                "  - options: [s2s, s2t]\n    reset: 0\n    states: [简, 繁]\n",
                "engine:\n  translators:\n    - table_translator\n",
                "translator:\n  dictionary: keytao_ffi_smoke\n",
            ),
        )
        .unwrap();
        std::fs::write(
            dir.join("keytao_ffi_smoke.dict.yaml"),
            "---\nname: keytao_ffi_smoke\nversion: \"1\"\nsort: by_weight\n...\n好\ta\n",
        )
        .unwrap();

        let runtime = keytao_core::ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned())
            .with_ime_host();
        runtime.init().unwrap();
        let session = Box::into_raw(Box::new(SessionHandle::new(
            runtime.create_session().unwrap(),
            *read_ignore_poison(&SESSION_EPOCH),
        )))
        .cast::<c_void>();

        let call = |json: &str| {
            let c = CString::new(json).unwrap();
            let ptr = keytao_session_set_switch_options_json(session, c.as_ptr());
            let was_null = ptr.is_null();
            if !ptr.is_null() {
                unsafe { keytao_free_string(ptr) };
            }
            !was_null
        };

        // Empty list returns null and changes nothing.
        assert!(!call("[]"));
        // Malformed mixed-type array must be all-or-nothing: returns null, s2s stays true.
        assert!(!call(
            r#"[{"name":"s2s","enabled":false},{"name":"s2t","enabled":"not_a_bool"}]"#
        ));
        let s_ref = unsafe { &(*(session as *const SessionHandle)).session };
        assert!(s_ref.get_option("s2s"));
        assert!(!s_ref.get_option("s2t"));

        // More than 64 elements returns null and changes nothing.
        let over_64 = serde_json::Value::Array(
            (0..65)
                .map(|_| serde_json::json!({"name": "s2t", "enabled": true}))
                .collect(),
        )
        .to_string();
        assert!(!call(&over_64));
        assert!(!s_ref.get_option("s2t"));

        // Huge unknown option name is ignored and never reaches the request file.
        let huge_unknown = "z".repeat(4096);
        let unknown_json =
            serde_json::json!([{"name": huge_unknown, "enabled": true}]).to_string();
        assert!(!call(&unknown_json));
        assert!(!keytao_core::read_schema_switch_request(&dir)
            .unwrap()
            .options
            .contains_key(&huge_unknown));

        // Valid update succeeds.
        assert!(call(
            r#"[{"name":"s2s","enabled":false},{"name":"s2t","enabled":true}]"#
        ));
        assert!(!s_ref.get_option("s2s"));
        assert!(s_ref.get_option("s2t"));

        // Direct enabled:false on a radio-only option is ignored (returns null)
        // so the group is never left with zero options enabled.
        assert!(!call(r#"[{"name":"s2t","enabled":false}]"#));
        assert!(!s_ref.get_option("s2s"));
        assert!(s_ref.get_option("s2t"));

        keytao_destroy_session(session);
        runtime.shutdown().unwrap();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn speech_installed_model_json_reads_ios_models_dir_and_rejects_invalid_records() {
        use keytao_core::speech_models::{
            InstalledSpeechModelManifest, SENSEVOICE_SMALL_FILE, SENSEVOICE_SMALL_FORMAT,
            SENSEVOICE_SMALL_ID, ios_models_dir, manifest_path, version_dir,
        };
        use std::os::unix::fs::symlink;

        assert!(keytao_speech_installed_model_json(std::ptr::null()).is_null());
        let empty = CString::new("   ").unwrap();
        assert!(keytao_speech_installed_model_json(empty.as_ptr()).is_null());

        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let container = std::env::temp_dir().join(format!(
            "keytao-ffi-ios-speech-model-{}-{now}",
            std::process::id()
        ));
        let user_root = container.join("keytao");
        std::fs::create_dir_all(&user_root).unwrap();
        let models_root = ios_models_dir(&user_root);

        let read_json = |root: &Path| -> Option<serde_json::Value> {
            let c_root = CString::new(root.to_string_lossy().as_ref()).unwrap();
            let ptr = keytao_speech_installed_model_json(c_root.as_ptr());
            if ptr.is_null() {
                return None;
            }
            let raw = c_string_arg(ptr, "speech_model_json").unwrap();
            unsafe { keytao_free_string(ptr) };
            Some(serde_json::from_str(&raw).unwrap())
        };

        // Missing model returns null.
        assert!(read_json(&user_root).is_none());

        // Partial download (model file without installed.json) returns null.
        let version = "2026-12-29-test";
        let ver_dir = version_dir(&models_root, SENSEVOICE_SMALL_ID, version).unwrap();
        std::fs::create_dir_all(&ver_dir).unwrap();
        let model_file = ver_dir.join(SENSEVOICE_SMALL_FILE);
        let payload = b"fake-ios-sensevoice-model";
        std::fs::write(&model_file, payload).unwrap();
        assert!(read_json(&user_root).is_none());

        // Valid installed.json returns {"path","version"}.
        let manifest = InstalledSpeechModelManifest {
            version: version.into(),
            dir: version.into(),
            file_name: SENSEVOICE_SMALL_FILE.into(),
            size: payload.len() as u64,
            sha256: "b".repeat(64),
            format: SENSEVOICE_SMALL_FORMAT.into(),
        };
        let manifest_file = manifest_path(&models_root, SENSEVOICE_SMALL_ID).unwrap();
        std::fs::write(&manifest_file, serde_json::to_vec(&manifest).unwrap()).unwrap();

        let parsed = read_json(&user_root).expect("installed model should return JSON");
        assert_eq!(parsed["path"], model_file.to_string_lossy().as_ref());
        assert_eq!(parsed["version"], version);

        // Trailing slash on user_root resolves the same sibling speech-models folder.
        let trailing = format!("{}/", user_root.to_string_lossy());
        let c_trailing = CString::new(trailing).unwrap();
        let ptr_trailing = keytao_speech_installed_model_json(c_trailing.as_ptr());
        assert!(!ptr_trailing.is_null());
        unsafe { keytao_free_string(ptr_trailing) };

        // Wrong size returns null.
        std::fs::write(&model_file, b"short").unwrap();
        assert!(read_json(&user_root).is_none());

        // Wrong format returns null.
        std::fs::write(&model_file, payload).unwrap();
        let bad_format = InstalledSpeechModelManifest {
            format: "sensevoice-small-99".into(),
            ..manifest.clone()
        };
        std::fs::write(&manifest_file, serde_json::to_vec(&bad_format).unwrap()).unwrap();
        assert!(read_json(&user_root).is_none());

        // Symlinked model file returns null.
        std::fs::write(&manifest_file, serde_json::to_vec(&manifest).unwrap()).unwrap();
        let outside = container.join("outside.gguf");
        std::fs::write(&outside, payload).unwrap();
        std::fs::remove_file(&model_file).unwrap();
        symlink(&outside, &model_file).unwrap();
        assert!(read_json(&user_root).is_none());

        let _ = std::fs::remove_dir_all(&container);
    }

    #[test]
    fn speech_installed_model_json_selects_engine_from_ime_settings_without_cross_fallback() {
        use keytao_core::english_mode::SETTINGS_FILE;
        use keytao_core::speech_models::{
            InstalledSpeechModelManifest, SENSEVOICE_SMALL_FILE, SENSEVOICE_SMALL_FORMAT,
            SENSEVOICE_SMALL_ID, TINYASR_CONFIG_FILE, TINYASR_CONFIG_FORMAT, TINYASR_ID,
            ios_models_dir, manifest_path, version_dir,
        };
        use keytao_core::tinyasr::{
            TINYASR_LID_FILE, TINYASR_LID_ID, TINYASR_VAD_FILE, TINYASR_VAD_ID, TinyAsrConfig,
            TinyAsrConfigLanguage, ZH_SIMPLIFIED_CODE, ZH_TRADITIONAL_CODE, write_config_to_path,
        };
        use std::os::unix::fs::symlink;

        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let container = std::env::temp_dir().join(format!(
            "keytao-ffi-ios-speech-selected-{}-{now}",
            std::process::id()
        ));
        let user_root = container.join("keytao");
        std::fs::create_dir_all(&user_root).unwrap();
        let models_root = ios_models_dir(&user_root);

        let read_json = |root: &Path| -> Option<serde_json::Value> {
            let c_root = CString::new(root.to_string_lossy().as_ref()).unwrap();
            let ptr = keytao_speech_installed_model_json(c_root.as_ptr());
            if ptr.is_null() {
                return None;
            }
            let raw = c_string_arg(ptr, "speech_model_json").unwrap();
            unsafe { keytao_free_string(ptr) };
            Some(serde_json::from_str(&raw).unwrap())
        };

        let install_sensevoice = |version: &str| -> PathBuf {
            let ver_dir = version_dir(&models_root, SENSEVOICE_SMALL_ID, version).unwrap();
            std::fs::create_dir_all(&ver_dir).unwrap();
            let file = ver_dir.join(SENSEVOICE_SMALL_FILE);
            let payload = b"fake-ios-sensevoice-model";
            std::fs::write(&file, payload).unwrap();
            let manifest = InstalledSpeechModelManifest {
                version: version.into(),
                dir: version.into(),
                file_name: SENSEVOICE_SMALL_FILE.into(),
                size: payload.len() as u64,
                sha256: "a".repeat(64),
                format: SENSEVOICE_SMALL_FORMAT.into(),
            };
            std::fs::write(
                manifest_path(&models_root, SENSEVOICE_SMALL_ID).unwrap(),
                serde_json::to_vec(&manifest).unwrap(),
            )
            .unwrap();
            file
        };

        let zh_dir = version_dir(&models_root, "tinyasr-zh", "p1").unwrap();
        let lid_dir = version_dir(&models_root, TINYASR_LID_ID, "l1").unwrap();
        let vad_dir = version_dir(&models_root, TINYASR_VAD_ID, "d1").unwrap();
        std::fs::create_dir_all(&zh_dir).unwrap();
        std::fs::create_dir_all(&lid_dir).unwrap();
        std::fs::create_dir_all(&vad_dir).unwrap();
        std::fs::write(zh_dir.join("zh.tzf"), b"zh-pack").unwrap();
        std::fs::write(lid_dir.join(TINYASR_LID_FILE), b"lid").unwrap();
        std::fs::write(vad_dir.join(TINYASR_VAD_FILE), b"vad").unwrap();

        let install_tinyasr = |code: &str| -> (PathBuf, String, InstalledSpeechModelManifest) {
            let cfg = TinyAsrConfig {
                format: TINYASR_CONFIG_FORMAT.into(),
                languages: vec![TinyAsrConfigLanguage {
                    id: "zh".into(),
                    code: code.into(),
                    lid: "zh".into(),
                    pack: "tinyasr-zh/p1/zh.tzf".into(),
                }],
                lid: format!("{TINYASR_LID_ID}/l1/{TINYASR_LID_FILE}"),
                vad: format!("{TINYASR_VAD_ID}/d1/{TINYASR_VAD_FILE}"),
            };
            let (bytes, version, sha256) = cfg.content_version().unwrap();
            let ver_dir = version_dir(&models_root, TINYASR_ID, &version).unwrap();
            std::fs::create_dir_all(&ver_dir).unwrap();
            let file = ver_dir.join(TINYASR_CONFIG_FILE);
            write_config_to_path(&cfg, &file).unwrap();
            let manifest = InstalledSpeechModelManifest {
                version: version.clone(),
                dir: version.clone(),
                file_name: TINYASR_CONFIG_FILE.into(),
                size: bytes.len() as u64,
                sha256,
                format: TINYASR_CONFIG_FORMAT.into(),
            };
            std::fs::write(
                manifest_path(&models_root, TINYASR_ID).unwrap(),
                serde_json::to_vec(&manifest).unwrap(),
            )
            .unwrap();
            (file, version, manifest)
        };

        let set_voice_engine = |engine: Option<&str>| {
            let settings_path = user_root.join(SETTINGS_FILE);
            match engine {
                Some(value) => std::fs::write(
                    &settings_path,
                    serde_json::json!({ "voiceEngine": value }).to_string(),
                )
                .unwrap(),
                None => {
                    let _ = std::fs::remove_file(&settings_path);
                }
            }
        };

        // 1. Setting missing + only TinyASR installed => null (default is SenseVoice, no fallback).
        let (tiny_file_v1, tiny_ver_v1, tiny_manifest_v1) = install_tinyasr(ZH_SIMPLIFIED_CODE);
        assert!(read_json(&user_root).is_none());

        // 2. Setting missing + SenseVoice installed => SenseVoice (unchanged old-install behavior).
        let sv_file = install_sensevoice("sv-v1");
        let parsed = read_json(&user_root).expect("missing setting defaults to SenseVoice");
        assert_eq!(parsed["path"], sv_file.to_string_lossy().as_ref());
        assert_eq!(parsed["version"], "sv-v1");

        // 3. Explicit "sensevoice" => returns SenseVoice; removing SenseVoice returns null (no fallback to TinyASR).
        set_voice_engine(Some("sensevoice"));
        let parsed = read_json(&user_root).expect("explicit sensevoice returns SenseVoice");
        assert_eq!(parsed["path"], sv_file.to_string_lossy().as_ref());
        assert_eq!(parsed["version"], "sv-v1");

        // 4. Platform without system recognizer: "system" or unknown normalizes to SenseVoice.
        set_voice_engine(Some("system"));
        let parsed = read_json(&user_root).expect("system setting falls back to SenseVoice on iOS");
        assert_eq!(parsed["path"], sv_file.to_string_lossy().as_ref());
        assert_eq!(parsed["version"], "sv-v1");

        // 5. Explicit "tinyasr" => returns TinyASR config path and version; never writes last-language.
        set_voice_engine(Some("tinyasr"));
        let parsed = read_json(&user_root).expect("tinyasr setting returns TinyASR config");
        assert_eq!(parsed["path"], tiny_file_v1.to_string_lossy().as_ref());
        assert_eq!(parsed["version"], tiny_ver_v1);
        assert!(!models_root.join(TINYASR_ID).join("last-language").exists());

        // 6. Language/variant change produces a new version + path.
        let (tiny_file_v2, tiny_ver_v2, tiny_manifest_v2) = install_tinyasr(ZH_TRADITIONAL_CODE);
        assert_ne!(tiny_ver_v1, tiny_ver_v2);
        let parsed = read_json(&user_root).expect("updated TinyASR config returns new version");
        assert_eq!(parsed["path"], tiny_file_v2.to_string_lossy().as_ref());
        assert_eq!(parsed["version"], tiny_ver_v2);

        // 7. Damaged TinyASR records return null (and never fall back to installed SenseVoice).
        let tiny_manifest_file = manifest_path(&models_root, TINYASR_ID).unwrap();

        // 7a. Corrupt installed.json JSON.
        std::fs::write(&tiny_manifest_file, b"{corrupt").unwrap();
        assert!(read_json(&user_root).is_none());

        // 7b. Wrong format in installed.json.
        let wrong_format = InstalledSpeechModelManifest {
            format: SENSEVOICE_SMALL_FORMAT.into(),
            ..tiny_manifest_v2.clone()
        };
        std::fs::write(
            &tiny_manifest_file,
            serde_json::to_vec(&wrong_format).unwrap(),
        )
        .unwrap();
        assert!(read_json(&user_root).is_none());

        // 7c. Damaged tinyasr.json content (same byte length, invalid JSON).
        std::fs::write(
            &tiny_manifest_file,
            serde_json::to_vec(&tiny_manifest_v2).unwrap(),
        )
        .unwrap();
        let bad_cfg = vec![b'!'; tiny_manifest_v2.size as usize];
        std::fs::write(&tiny_file_v2, &bad_cfg).unwrap();
        assert!(read_json(&user_root).is_none());

        // 7d. Symlinked tinyasr.json returns null.
        std::fs::write(
            &tiny_manifest_file,
            serde_json::to_vec(&tiny_manifest_v1).unwrap(),
        )
        .unwrap();
        let outside = container.join("outside-tinyasr.json");
        std::fs::copy(&tiny_file_v1, &outside).unwrap();
        std::fs::remove_file(&tiny_file_v1).unwrap();
        symlink(&outside, &tiny_file_v1).unwrap();
        assert!(read_json(&user_root).is_none());

        // 7e. Missing TinyASR installed.json returns null even though SenseVoice is installed.
        std::fs::remove_file(&tiny_manifest_file).unwrap();
        assert!(read_json(&user_root).is_none());

        // 8. Explicit "sensevoice" with SenseVoice removed returns null even when TinyASR is valid.
        let _ = install_tinyasr(ZH_SIMPLIFIED_CODE);
        std::fs::remove_file(manifest_path(&models_root, SENSEVOICE_SMALL_ID).unwrap()).unwrap();
        set_voice_engine(Some("sensevoice"));
        assert!(read_json(&user_root).is_none());
        set_voice_engine(None);
        assert!(read_json(&user_root).is_none());

        let _ = std::fs::remove_dir_all(&container);
    }

    #[test]
    fn state_json_serializes_prediction_source_and_custom_provider_sends_habits() {
        let mut state = ImeState::empty();
        let none_val: serde_json::Value =
            serde_json::from_str(&state_json(state.clone(), false)).unwrap();
        assert!(none_val.get("prediction_source").is_none());

        for (src, expected) in [
            (keytao_core::PredictionSource::Habit, "habit"),
            (keytao_core::PredictionSource::Ai, "ai"),
            (keytao_core::PredictionSource::Mixed, "mixed"),
        ] {
            state.prediction_source = Some(src);
            let val: serde_json::Value =
                serde_json::from_str(&state_json(state.clone(), false)).unwrap();
            assert_eq!(val["prediction_source"], expected);
        }

        // Verify CustomPredictionProvider forwards habits only when non-empty.
        static LAST_PAYLOAD: Mutex<Option<String>> = Mutex::new(None);
        unsafe extern "C" fn capture_predict(
            request_json: *const c_char,
            _context: *mut c_void,
        ) -> *mut c_char {
            let s = unsafe { std::ffi::CStr::from_ptr(request_json) }
                .to_string_lossy()
                .into_owned();
            *LAST_PAYLOAD.lock().unwrap() = Some(s);
            to_cstring(r#"{"candidates":[{"text":"丙"}]}"#)
        }
        let provider = CustomPredictionProvider {
            predict: capture_predict,
            free: keytao_free_string,
            context: 0,
        };
        let req_empty = keytao_core::PredictionRequest {
            context: "甲".into(),
            composing: None,
            habits: vec![],
        };
        let _ = keytao_core::PredictionProvider::predict(&provider, &req_empty);
        let payload_empty: serde_json::Value =
            serde_json::from_str(LAST_PAYLOAD.lock().unwrap().as_ref().unwrap()).unwrap();
        assert!(payload_empty.get("habits").is_none());

        let req_with = keytao_core::PredictionRequest {
            habits: vec!["乙".into()],
            ..req_empty
        };
        let _ = keytao_core::PredictionProvider::predict(&provider, &req_with);
        let payload_with: serde_json::Value =
            serde_json::from_str(LAST_PAYLOAD.lock().unwrap().as_ref().unwrap()).unwrap();
        assert_eq!(payload_with["habits"], serde_json::json!(["乙"]));
    }

    #[test]
    fn ffi_mark_prediction_in_use_and_forget_habit_suggestion_round_trip() {
        const CHILD: &str = "KEYTAO_FFI_HABITS_CHILD";
        if std::env::var_os(CHILD).is_none() {
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "tests::ffi_mark_prediction_in_use_and_forget_habit_suggestion_round_trip",
                ])
                .env(CHILD, "1")
                .status()
                .unwrap();
            assert!(status.success());
            return;
        }
        let dir = smoke_fixture::scratch_dir("ffi-habits");
        smoke_fixture::write(&dir).unwrap();
        let runtime =
            ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned()).with_ime_host();
        runtime.init().unwrap();
        let session_obj = runtime.create_session().unwrap();
        session_obj.set_instant_habits(true);
        let session = Box::into_raw(Box::new(SessionHandle::new(
            session_obj,
            *read_ignore_poison(&SESSION_EPOCH),
        )))
        .cast::<c_void>();

        let commit = |index: u32| -> serde_json::Value {
            for ch in smoke_fixture::CODE.chars() {
                let p = keytao_session_process_key_json(session, ch as u32, 0);
                assert!(!p.is_null());
                unsafe { keytao_free_string(p) };
            }
            let p = keytao_session_select_candidate_json(session, index);
            assert!(!p.is_null());
            let raw = c_string_arg(p, "select").unwrap();
            unsafe { keytao_free_string(p) };
            serde_json::from_str(&raw).unwrap()
        };

        // Learn 甲 -> 乙 and flush via context break.
        commit(0);
        commit(1);
        runtime.clear_prediction_context();

        // Next commit of 甲 immediately shows focused habit ["乙"] with select_keys "1".
        let after = commit(0);
        assert_eq!(after["prediction"], true);
        assert_eq!(after["prediction_source"], "habit");
        assert_eq!(after["cloud_focused"], true);
        assert_eq!(after["selectKeys"], "1");
        assert_eq!(after["candidates"][0]["text"], "乙");
        assert_eq!(keytao_theme_habit_sparkle_rgba(), 0x8B93_A1FF);

        // Unified prediction list bypass rules through FFI:
        // Tab, arrows, Esc, and forget chords are NOT bypassed; unmoved Enter/Space/Backspace ARE bypassed.
        for key in [
            key_policy::XK_TAB,
            key_policy::XK_LEFT,
            key_policy::XK_RIGHT,
            key_policy::XK_UP,
            key_policy::XK_DOWN,
            key_policy::XK_ESCAPE,
        ] {
            assert!(
                !keytao_key_policy_should_bypass(session, key, 0),
                "owned key {key:#x} must not bypass"
            );
            assert!(
                !keytao_key_policy_should_bypass(session, key, keytao_core::RIME_MOD_LOCK),
                "owned key {key:#x} with CapsLock must not bypass"
            );
        }
        assert!(
            keytao_key_policy_should_bypass(session, key_policy::XK_RETURN, 0),
            "unmoved Enter must be bypassed so it sends in the app"
        );
        // Re-commit 甲 because should_bypass(Return) dismissed the habit list.
        let after = commit(0);
        assert_eq!(after["prediction_source"], "habit");
        // Digit '2' above count (len=1) dismisses the list and passes through.
        let after_two_ptr = keytao_session_process_key_json(session, b'2' as u32, 0);
        let after_two: serde_json::Value =
            serde_json::from_str(&c_string_arg(after_two_ptr, "two").unwrap()).unwrap();
        unsafe { keytao_free_string(after_two_ptr) };
        assert_eq!(after_two["prediction"], false);
        assert!(after_two["committed"].as_str().unwrap_or("").is_empty());

        // Re-commit 甲: digit '1' commits the habit suggestion "乙" directly!
        runtime.clear_prediction_context();
        let after = commit(0);
        assert_eq!(after["prediction_source"], "habit");
        let after_one_ptr = keytao_session_process_key_json(session, b'1' as u32, 0);
        let after_one: serde_json::Value =
            serde_json::from_str(&c_string_arg(after_one_ptr, "one").unwrap()).unwrap();
        unsafe { keytao_free_string(after_one_ptr) };
        assert_eq!(after_one["prediction"], false);
        assert_eq!(after_one["committed"], "乙");

        // Re-trigger habit ["乙"] for the mark_in_use + forget_habit checks below.
        runtime.clear_prediction_context();
        let after = commit(0);
        assert_eq!(after["prediction"], true);
        assert_eq!(after["prediction_source"], "habit");
        assert_eq!(after["candidates"][0]["text"], "乙");

        // Mark in use handles null safely and marks active session overlay in use.
        keytao_session_mark_prediction_in_use(std::ptr::null_mut());
        keytao_session_mark_prediction_in_use(session);

        // Forget "乙" via FFI returns updated state without "乙".
        let target = CString::new("乙").unwrap();
        let forgot_ptr = keytao_session_forget_habit_suggestion_json(session, target.as_ptr());
        assert!(!forgot_ptr.is_null());
        let forgot_raw = c_string_arg(forgot_ptr, "forgot").unwrap();
        unsafe { keytao_free_string(forgot_ptr) };
        let forgot: serde_json::Value = serde_json::from_str(&forgot_raw).unwrap();
        assert_eq!(forgot["prediction"], false);
        assert!(forgot.get("prediction_source").is_none());

        keytao_destroy_session(session);
        runtime.shutdown().unwrap();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn ffi_discard_prediction_after_delete_discards_typo_without_disk_io() {
        const CHILD: &str = "KEYTAO_TEST_FFI_HABITS_DELETE_CHILD";
        if std::env::var_os(CHILD).is_none() {
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "tests::ffi_discard_prediction_after_delete_discards_typo_without_disk_io",
                ])
                .env(CHILD, "1")
                .status()
                .unwrap();
            assert!(status.success());
            return;
        }
        let dir = smoke_fixture::scratch_dir("ffi-habits-delete");
        smoke_fixture::write(&dir).unwrap();
        let runtime =
            ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned()).with_ime_host();
        runtime.init().unwrap();
        let session_obj = runtime.create_session().unwrap();
        session_obj.set_instant_habits(true);
        let session = Box::into_raw(Box::new(SessionHandle::new(
            session_obj,
            *read_ignore_poison(&SESSION_EPOCH),
        )))
        .cast::<c_void>();

        let commit = |index: u32| {
            for ch in smoke_fixture::CODE.chars() {
                let p = keytao_session_process_key_json(session, ch as u32, 0);
                assert!(!p.is_null());
                unsafe { keytao_free_string(p) };
            }
            let p = keytao_session_select_candidate_json(session, index);
            assert!(!p.is_null());
            unsafe { keytao_free_string(p) };
        };

        // Commit 甲 then typo 乙, then discard via R5 C FFI.
        commit(0);
        commit(1);
        keytao_session_discard_prediction_after_delete(std::ptr::null_mut());
        keytao_session_discard_prediction_after_delete(session);
        runtime.flush_input_habits();
        assert_eq!(runtime.input_habits_count(), 0);

        keytao_destroy_session(session);
        runtime.shutdown().unwrap();
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Mirrors macOS `InputController.swift`'s key decision path (`should_bypass`
    /// -> `process_enter` / `process_key_with_panel`) across all three prediction
    /// sources (`Ai`, `Mixed`, `Habit`) and every key in the unified table.
    #[test]
    fn macos_ffi_key_decision_table_all_three_sources() {
        const CHILD: &str = "KEYTAO_TEST_FFI_MACOS_PRED_TABLE_CHILD";
        if std::env::var_os(CHILD).is_none() {
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "tests::macos_ffi_key_decision_table_all_three_sources",
                ])
                .env(CHILD, "1")
                .status()
                .unwrap();
            assert!(status.success());
            return;
        }
        use keytao_core::{
            PredictionCancel, PredictionItem, PredictionKind, PredictionProvider,
            PredictionRequest, PredictionSource, RIME_MOD_ALT, RIME_MOD_CONTROL, RIME_MOD_LOCK,
            RIME_MOD_SHIFT, RIME_MOD_SUPER,
        };
        use std::sync::mpsc;

        struct ChannelProvider {
            tx: mpsc::Sender<mpsc::Sender<Vec<PredictionItem>>>,
        }
        impl PredictionProvider for ChannelProvider {
            fn predict(&self, req: &PredictionRequest) -> Result<Vec<PredictionItem>, String> {
                self.predict_cancellable(req, &PredictionCancel::new())
            }

            fn predict_cancellable(
                &self,
                _: &PredictionRequest,
                cancel: &PredictionCancel,
            ) -> Result<Vec<PredictionItem>, String> {
                let (rtx, rrx) = mpsc::channel();
                self.tx.send(rtx).map_err(|e| e.to_string())?;
                let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
                while std::time::Instant::now() < deadline {
                    if cancel.is_cancelled() {
                        return Err("cancelled".into());
                    }
                    match rrx.recv_timeout(std::time::Duration::from_millis(15)) {
                        Ok(items) => return Ok(items),
                        Err(mpsc::RecvTimeoutError::Timeout) => continue,
                        Err(mpsc::RecvTimeoutError::Disconnected) => return Err("dropped".into()),
                    }
                }
                Err("timeout".into())
            }
        }
        let make_items = |words: &[&str]| -> Vec<PredictionItem> {
            words
                .iter()
                .map(|w| PredictionItem {
                    text: (*w).into(),
                    kind: PredictionKind::Phrase,
                    replace: None,
                    delete_chars: None,
                    commit_text: None,
                })
                .collect()
        };

        let dir = smoke_fixture::scratch_dir("ffi-macos-pred-table");
        smoke_fixture::write(&dir).unwrap();
        let dict_path = dir.join(format!("{}.dict.yaml", smoke_fixture::SCHEMA_ID));
        let mut dict = std::fs::read_to_string(&dict_path).unwrap();
        dict.push_str("明天\tmt\n下午\txw\n开会\tkh\n见\tjn\n早上\tzs\n");
        std::fs::write(&dict_path, dict).unwrap();
        std::fs::write(
            dir.join(keytao_core::english_mode::SETTINGS_FILE),
            r#"{"cloudPrediction":{"enabled":true,"delayMs":50,"composing":false},"inputHabits":{"enabled":true}}"#,
        )
        .unwrap();

        let runtime =
            ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned()).with_ime_host();
        runtime.init().unwrap();
        let (req_tx, req_rx) = mpsc::channel();
        runtime.set_prediction_provider(Some(Arc::new(ChannelProvider { tx: req_tx })));
        let session_obj = runtime.create_session().unwrap();
        let session_clone = session_obj.clone();
        let session = Box::into_raw(Box::new(SessionHandle::new(
            session_obj,
            *read_ignore_poison(&SESSION_EPOCH),
        )))
        .cast::<c_void>();
        let (arr_tx, arr_rx) = mpsc::channel();
        session_clone.set_state_callback(Some(Arc::new(move || {
            let _ = arr_tx.send(());
        })));

        let drain_reqs = || {
            while let Ok(r) = req_rx.try_recv() {
                let _ = r.send(Vec::new());
            }
        };
        let commit_code = |code: &str| {
            for ch in code.chars() {
                let p = keytao_session_process_key_json(session, ch as u32, 0);
                unsafe { keytao_free_string(p) };
            }
            let p = keytao_session_select_candidate_json(session, 0);
            unsafe { keytao_free_string(p) };
        };
        for second in ["xw", "kh", "jn"] {
            commit_code("mt");
            drain_reqs();
            commit_code(second);
            drain_reqs();
            runtime.clear_prediction_context();
        }

        let send_next_ai = |reply_items: Vec<PredictionItem>| {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
            loop {
                let remaining = deadline.saturating_duration_since(std::time::Instant::now());
                let r = req_rx.recv_timeout(remaining).unwrap();
                if r.send(reply_items.clone()).is_ok() {
                    break;
                }
            }
        };

        let spawn = |source: PredictionSource| {
            runtime.clear_prediction_context();
            drain_reqs();
            while arr_rx.try_recv().is_ok() {}
            match source {
                PredictionSource::Habit => {
                    session_clone.set_instant_habits(true);
                    commit_code("mt");
                    if let Ok(r) = req_rx.try_recv() {
                        let _ = r.send(Vec::new());
                    }
                    assert_eq!(
                        session_clone.peek_state().prediction_source,
                        Some(PredictionSource::Habit)
                    );
                }
                PredictionSource::Ai => {
                    session_clone.set_instant_habits(false);
                    commit_code("zs");
                    send_next_ai(make_items(&["方案", "进度", "结果"]));
                    while session_clone.peek_state().prediction_source != Some(PredictionSource::Ai)
                        || session_clone.peek_state().prediction_loading
                    {
                        arr_rx
                            .recv_timeout(std::time::Duration::from_secs(5))
                            .unwrap();
                    }
                }
                PredictionSource::Mixed => {
                    session_clone.set_instant_habits(true);
                    commit_code("mt");
                    send_next_ai(make_items(&["下午"]));
                    while session_clone.peek_state().prediction_source
                        != Some(PredictionSource::Mixed)
                        || session_clone.peek_state().prediction_loading
                    {
                        arr_rx
                            .recv_timeout(std::time::Duration::from_secs(5))
                            .unwrap();
                    }
                }
            }
            assert_eq!(session_clone.peek_state().candidates.len(), 3);
        };

        // Exact macOS InputController.swift decision: returns (eaten, prediction_still_open).
        let mac_handle = |keyval: u32, mods: u32| -> (bool, bool) {
            if mods & RIME_MOD_SUPER != 0 {
                runtime.clear_prediction_context();
                return (false, session_clone.peek_state().prediction);
            }
            if keytao_key_policy_should_bypass(session, keyval, mods) {
                keytao_session_key_left_to_application(session, keyval, mods);
                return (false, session_clone.peek_state().prediction);
            }
            let ptr = if keytao_key_policy_is_enter(keyval)
                && mods & (RIME_MOD_CONTROL | RIME_MOD_ALT) == 0
            {
                keytao_session_process_enter_json(session)
            } else {
                keytao_session_process_key_with_panel_json(session, keyval, mods, true, false)
            };
            let val: serde_json::Value =
                serde_json::from_str(&c_string_arg(ptr, "mac").unwrap()).unwrap();
            unsafe { keytao_free_string(ptr) };
            (
                val["accepted"].as_bool().unwrap_or(false),
                session_clone.peek_state().prediction,
            )
        };

        for source in [
            PredictionSource::Ai,
            PredictionSource::Mixed,
            PredictionSource::Habit,
        ] {
            // Owned and eaten keys (plain & CapsLock): Tab, 1..=3, arrows, Esc.
            for (key, mods, stays_open) in [
                (key_policy::XK_TAB, 0, false),
                (key_policy::XK_TAB, RIME_MOD_LOCK, false),
                (b'1' as u32, 0, false),
                (b'2' as u32, 0, false),
                (b'3' as u32, RIME_MOD_LOCK, false),
                (key_policy::XK_LEFT, 0, true),
                (key_policy::XK_UP, 0, true),
                (key_policy::XK_RIGHT, 0, true),
                (key_policy::XK_DOWN, 0, true),
                (key_policy::XK_ESCAPE, 0, false),
            ] {
                spawn(source);
                let (eaten, open) = mac_handle(key, mods);
                assert!(eaten, "mac {source:?} key={key:#x} mods={mods:#x} must be eaten");
                assert_eq!(open, stays_open, "mac {source:?} key={key:#x} open state");
            }

            // Unmoved Space / Enter / KP_Enter, digit above count, Backspace, Delete, Home, End, chords -> passed to app & list closed.
            for (key, mods) in [
                (key_policy::XK_SPACE, 0),
                (key_policy::XK_RETURN, 0),
                (key_policy::XK_KP_ENTER, 0),
                (b'4' as u32, 0),
                (key_policy::XK_BACK_SPACE, 0),
                (key_policy::XK_DELETE, 0),
                (key_policy::XK_HOME, 0),
                (key_policy::XK_END, 0),
                (b'c' as u32, RIME_MOD_CONTROL),
                (key_policy::XK_TAB, RIME_MOD_SHIFT),
                (key_policy::XK_LEFT, RIME_MOD_ALT),
                (b'v' as u32, RIME_MOD_SUPER),
            ] {
                spawn(source);
                let (eaten, open) = mac_handle(key, mods);
                assert!(!eaten, "mac {source:?} key={key:#x} mods={mods:#x} must pass to app");
                assert!(!open, "mac {source:?} key={key:#x} mods={mods:#x} must close list");
            }

            // Space & Enter AFTER arrow move -> eaten and list closed.
            for confirm in [key_policy::XK_SPACE, key_policy::XK_RETURN, key_policy::XK_KP_ENTER] {
                spawn(source);
                assert_eq!(mac_handle(key_policy::XK_RIGHT, 0), (true, true));
                assert_eq!(mac_handle(confirm, 0), (true, false));
            }
        }

        // Forget chord check: Ai -> passed to app; Habit & Mixed -> eaten!
        // Run after the non-destructive loop above because forgetting removes a habit.
        for source in [
            PredictionSource::Ai,
            PredictionSource::Mixed,
            PredictionSource::Habit,
        ] {
            runtime.clear_prediction_context();
            drain_reqs();
            while arr_rx.try_recv().is_ok() {}
            if source == PredictionSource::Habit {
                session_clone.set_instant_habits(true);
                commit_code("mt");
                if let Ok(r) = req_rx.try_recv() {
                    let _ = r.send(Vec::new());
                }
            } else {
                spawn(source);
            }
            let (eaten, _) = mac_handle(key_policy::XK_DELETE, RIME_MOD_CONTROL);
            assert_eq!(
                eaten,
                matches!(source, PredictionSource::Habit | PredictionSource::Mixed),
                "mac {source:?} Ctrl+Delete forget chord"
            );
        }

        drain_reqs();
        runtime.set_prediction_provider(None);
        keytao_destroy_session(session);
        runtime.shutdown().unwrap();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn ffi_set_input_habits_dir_and_sync_work_before_and_after_init() {
        let dir = smoke_fixture::scratch_dir("ffi-habits-dir");
        let custom = dir.join("no-backup");
        std::fs::create_dir_all(&custom).unwrap();
        let custom_c = CString::new(custom.to_string_lossy().as_ref()).unwrap();

        keytao_set_input_habits_dir(custom_c.as_ptr());
        assert_eq!(
            lock_ignore_poison(&GLOBAL).input_habits_dir.as_deref(),
            Some(custom.as_path())
        );
        keytao_sync_input_habits();
        let _ = keytao_memory_reminder_step();
        keytao_set_input_habits_dir(std::ptr::null());
        assert!(lock_ignore_poison(&GLOBAL).input_habits_dir.is_none());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn ffi_memory_reminder_step_and_shown_use_runtime_root() {
        let _init_guard = lock_ignore_poison(&INIT_LOCK);
        let dir = smoke_fixture::scratch_dir("ffi-memory-reminder");
        std::fs::create_dir_all(&dir).unwrap();
        keytao_core::memory_notice::update_memory_notice(&dir, false, Some(600), Some(0)).unwrap();

        let prev_runtime = {
            let mut g = lock_ignore_poison(&GLOBAL);
            let prev = g.runtime.take();
            g.runtime = Some(ImeRuntime::with_dirs(&dir, dir.to_string_lossy().as_ref()));
            prev
        };

        let step = keytao_memory_reminder_step();
        let marked = keytao_memory_reminder_shown(500);
        let after = keytao_memory_reminder_step();
        let zero_mark = keytao_memory_reminder_shown(0);

        lock_ignore_poison(&GLOBAL).runtime = prev_runtime;

        assert_eq!(step, 500);
        assert!(marked);
        assert_eq!(after, 0);
        assert!(!zero_mark);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn quick_add_user_word_ffi_handles_null_utf8_length_lock_and_receipt() {
        let decode = |ptr: *mut c_char| -> serde_json::Value {
            assert!(!ptr.is_null());
            let s = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_owned();
            unsafe { keytao_free_string(ptr) };
            serde_json::from_str(&s).unwrap()
        };
        let dir = smoke_fixture::scratch_dir("ffi-quick-add");
        std::fs::create_dir_all(&dir).unwrap();
        let dir_c = CString::new(dir.to_string_lossy().as_ref()).unwrap();
        let pkg_c = CString::new("keytao").unwrap();
        let schema_c = CString::new("keytao").unwrap();
        let word_c = CString::new("高铁站").unwrap();
        let code_c = CString::new("gtz").unwrap();

        // 1. Null pointers rejected cleanly without crashing.
        for (u, w, c) in [
            (std::ptr::null(), word_c.as_ptr(), code_c.as_ptr()),
            (dir_c.as_ptr(), std::ptr::null(), code_c.as_ptr()),
            (dir_c.as_ptr(), word_c.as_ptr(), std::ptr::null()),
        ] {
            let res = decode(keytao_quick_add_user_word_json(u, pkg_c.as_ptr(), schema_c.as_ptr(), w, c));
            assert_eq!(res["ok"], false, "null input must fail: {res}");
            assert!(res["error"].as_str().is_some_and(|s| !s.is_empty()));
        }

        // 2. Non-UTF-8 bytes rejected cleanly.
        let bad_utf8: [u8; 3] = [0xff, 0xfe, 0x00];
        let bad_ptr = bad_utf8.as_ptr().cast::<c_char>();
        let bad_word = decode(keytao_quick_add_user_word_json(
            dir_c.as_ptr(),
            pkg_c.as_ptr(),
            schema_c.as_ptr(),
            bad_ptr,
            code_c.as_ptr(),
        ));
        assert_eq!(bad_word["ok"], false);
        let bad_code = decode(keytao_quick_add_user_word_json(
            dir_c.as_ptr(),
            pkg_c.as_ptr(),
            schema_c.as_ptr(),
            word_c.as_ptr(),
            bad_ptr,
        ));
        assert_eq!(bad_code["ok"], false);

        // 3. Too long inputs rejected cleanly.
        let long_word = CString::new("字".repeat(120)).unwrap(); // 360 UTF-8 bytes > 256
        let long_word_res = decode(keytao_quick_add_user_word_json(
            dir_c.as_ptr(),
            pkg_c.as_ptr(),
            schema_c.as_ptr(),
            long_word.as_ptr(),
            code_c.as_ptr(),
        ));
        assert_eq!(long_word_res["ok"], false);
        let long_code = CString::new("a".repeat(200)).unwrap(); // 200 > 128
        let long_code_res = decode(keytao_quick_add_user_word_json(
            dir_c.as_ptr(),
            pkg_c.as_ptr(),
            schema_c.as_ptr(),
            word_c.as_ptr(),
            long_code.as_ptr(),
        ));
        assert_eq!(long_code_res["ok"], false);

        // 4. Invalid whitespace code rejected with Android's exact rule.
        let space_code = CString::new("gt z").unwrap();
        let space_res = decode(keytao_quick_add_user_word_json(
            dir_c.as_ptr(),
            pkg_c.as_ptr(),
            schema_c.as_ptr(),
            word_c.as_ptr(),
            space_code.as_ptr(),
        ));
        assert_eq!(space_res["ok"], false);

        // 5. Locked file returns busy message without modifying dictionary.
        let lock_file_path = dir.join(keytao_core::user_words::USER_WORDS_LOCK_FILE);
        let held_lock = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&lock_file_path)
            .unwrap();
        keytao_core::lock_file(&held_lock, true).unwrap();
        let locked_res = decode(keytao_quick_add_user_word_json(
            dir_c.as_ptr(),
            pkg_c.as_ptr(),
            schema_c.as_ptr(),
            word_c.as_ptr(),
            code_c.as_ptr(),
        ));
        assert_eq!(locked_res["ok"], false);
        assert_eq!(
            locked_res["error"],
            keytao_core::user_words::USER_WORDS_LOCK_BUSY_MESSAGE
        );
        assert!(!dir.join(keytao_core::user_words::USER_DICTIONARY).exists());
        drop(held_lock);

        // 6. Happy path writes dictionary, invalidates package receipt (keeping .keytao-deployed),
        //    and detects duplicate on second call.
        let runtime = dir.join("runtime/builtin/keytao");
        let build = runtime.join("build");
        std::fs::create_dir_all(&build).unwrap();
        std::fs::write(
            dir.join(keytao_core::RuntimeDirs::MIGRATION_MARKER),
            "{\"version\":1,\"runtime_package\":\"builtin/keytao\"}",
        )
        .unwrap();
        std::fs::write(
            build.join(".keytao-deployed"),
            "{\"fingerprint\":\"keytao-core/0.1.0;bundled/\",\"schemas\":[\"keytao\"]}",
        )
        .unwrap();
        std::fs::write(build.join("default.yaml"), "schema_list:\n  - schema: keytao\n").unwrap();
        std::fs::write(build.join("keytao.schema.yaml"), "schema:\n  schema_id: keytao\n").unwrap();
        std::fs::write(build.join(".keytao-desktop-inputs.json"), "{}").unwrap();
        std::fs::write(runtime.join(".keytao-package-input-cache.json"), "{}").unwrap();

        let added = decode(keytao_quick_add_user_word_json(
            dir_c.as_ptr(),
            pkg_c.as_ptr(),
            schema_c.as_ptr(),
            word_c.as_ptr(),
            code_c.as_ptr(),
        ));
        assert_eq!(added["ok"], true, "expected add to succeed: {added}");
        assert_eq!(added["alreadyExists"], false);
        assert_eq!(added["needsDeploy"], true);
        assert_eq!(added["word"], "高铁站");
        assert_eq!(added["code"], "gtz");
        let dict_content = std::fs::read_to_string(dir.join("keytao.user.dict.yaml")).unwrap();
        assert!(dict_content.contains("高铁站\tgtz\n"));
        assert!(build.join(".keytao-deployed").is_file(), "committed build marker must stay intact");
        assert!(!build.join(".keytao-desktop-inputs.json").exists(), "receipt must be invalidated for auto-deploy");
        assert!(!runtime.join(".keytao-package-input-cache.json").exists(), "input cache must be cleared");
        assert!(
            keytao_core::isolated_ime_schema_state(&dir, &dir)
                .is_some_and(|s| s.deployed),
            "IME keeps using committed build until app deploys"
        );
        assert!(
            !keytao_core::schema_install_state(&dir).deployed,
            "App sees deployed=false so _deployChangedScheme auto-deploys on next open"
        );

        let dup = decode(keytao_quick_add_user_word_json(
            dir_c.as_ptr(),
            pkg_c.as_ptr(),
            schema_c.as_ptr(),
            word_c.as_ptr(),
            code_c.as_ptr(),
        ));
        assert_eq!(dup["ok"], true);
        assert_eq!(dup["alreadyExists"], true);
        assert_eq!(dup["needsDeploy"], false);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    #[test]
    fn has_usable_input_session_and_release_spare_ffi() {
        const CHILD: &str = "KEYTAO_FFI_USABLE_SPARE_CHILD";
        if std::env::var_os(CHILD).is_none() {
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "tests::has_usable_input_session_and_release_spare_ffi"])
                .env(CHILD, "1")
                .status()
                .unwrap();
            assert!(status.success());
            return;
        }
        let dir = std::env::temp_dir().join(format!(
            "keytao-ffi-usable-spare-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("default.yaml"),
            "config_version: \"1\"\nschema_list:\n  - schema: keytao_ffi_probe\nmenu:\n  page_size: 4\n",
        )
        .unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: keytao_ffi_probe\n",
        )
        .unwrap();
        std::fs::write(
            dir.join("keytao_ffi_probe.schema.yaml"),
            concat!(
                "schema:\n",
                "  schema_id: keytao_ffi_probe\n",
                "  name: FFI Probe\n",
                "  version: \"1\"\n",
                "switches:\n",
                "  - name: ascii_mode\n",
                "    reset: 0\n",
                "    states: [中文, 西文]\n",
                "engine:\n",
                "  processors: [ascii_composer, speller, selector, express_editor]\n",
                "  segmentors: [ascii_segmentor, abc_segmentor, fallback_segmentor]\n",
                "  translators: [table_translator]\n",
                "speller:\n",
                "  alphabet: 'abcdefghijklmnopqrstuvwxyz'\n",
                "translator:\n",
                "  dictionary: keytao_ffi_probe\n",
                "  enable_user_dict: false\n",
            ),
        )
        .unwrap();
        std::fs::write(
            dir.join("keytao_ffi_probe.dict.yaml"),
            "---\nname: keytao_ffi_probe\nversion: \"1\"\nsort: by_weight\n...\n甲\ta\t500\n",
        )
        .unwrap();

        let rt = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned());
        rt.init().unwrap();
        rt.shutdown().unwrap();

        let cdir = CString::new(dir.to_string_lossy().as_ref()).unwrap();
        assert!(keytao_init(cdir.as_ptr(), cdir.as_ptr()));
        let sess = keytao_create_session();
        assert!(!sess.is_null());
        assert!(keytao_has_usable_input_session());

        // Reload drops live engines while keeping the FFI session pointer non-null:
        // keytao_has_usable_input_session() must immediately report false.
        assert!(keytao_reload());
        assert!(!keytao_has_usable_input_session());

        // Calling keytao_release_spare_session() is safe and drains any spare.
        keytao_release_spare_session();

        // State JSON parity: check all 27 keys exist and have exact types.
        let json_ptr = keytao_session_process_key_json(sess, b'a' as u32, 0);
        assert!(!json_ptr.is_null());
        let text = unsafe { CStr::from_ptr(json_ptr) }.to_str().unwrap().to_owned();
        unsafe { keytao_free_string(json_ptr) };
        let parsed: serde_json::Value = serde_json::from_str(&text).unwrap();
        let obj = parsed.as_object().unwrap();
        for key in [
            "preedit", "commitPreview", "cursor", "selStart", "selEnd", "candidates",
            "prediction", "prediction_loading", "cloud_start", "cloud_focused",
            "highlightedCandidateIndex", "pageSize", "page", "isLastPage", "committed",
            "delete_before", "replace_original", "selectKeys", "asciiMode", "chordComposer",
            "englishMode", "schemaId", "schemaName", "switchHint", "accepted",
            "candidatePanel", "modeHint",
        ] {
            assert!(obj.contains_key(key), "missing key {key} in state_json");
        }
        assert_eq!(obj.len(), 27);

        keytao_destroy_session(sess);
        clear_global();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
