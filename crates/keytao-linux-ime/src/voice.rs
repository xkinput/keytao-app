//! Shared Linux voice-input controller used by every backend (X11/XIM,
//! wlroots Wayland, KDE Wayland, IBus shim with X11 overlay or Kimpanel, and
//! GNOME IBus engine).
//!
//! All dictation lifecycle rules, helper discovery, field ownership, Esc
//! interception, composition deferral, retry timeout, fade animation timing,
//! GNOME/Kimpanel auxiliary text formatting, and Linux button filtering live
//! here so no backend carries its own copy of the rules.

use std::{
    collections::VecDeque,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

#[cfg(target_os = "linux")]
use keytao_core::ai_shortcuts::{AiShortcutPlatform, VoiceEngine, read_voice_engine_for_platform};
use keytao_theme::{
    voice_bar::{
        self, fade_state, layout_voice_bar, LevelMeter, Size, VoiceBarButtonAction,
        VoiceBarInput, VoiceBarItem, VoiceBarLayout, VoiceBarPhase, BAR_MAX_WIDTH, BAR_PADDING_X,
        VOICE_MODEL_DOWNLOAD_URI,
    },
    FontWeight,
};
use keytao_voice::{Dictation, HelperSpec, Phase};

/// Offline voice engine selected on Linux (`SenseVoice` or `TinyASR`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SelectedVoiceEngine {
    SenseVoice,
    TinyAsr,
}

impl SelectedVoiceEngine {
    /// Missing-model bar text naming the selected offline engine.
    pub const fn missing_model_text(self) -> &'static str {
        match self {
            Self::TinyAsr => "还没有 TinyASR 模型",
            Self::SenseVoice => "还没有 SenseVoice 模型",
        }
    }

    #[cfg(target_os = "linux")]
    pub const fn from_core(engine: VoiceEngine) -> Self {
        match engine {
            VoiceEngine::TinyAsr => Self::TinyAsr,
            VoiceEngine::SenseVoice | VoiceEngine::System => Self::SenseVoice,
        }
    }
}

/// Resolve the selected Linux voice engine and its installed model path from
/// `models_root` and `control_root` without cross-engine fallback.
#[cfg(target_os = "linux")]
pub fn resolve_selected_model_in(
    models_root: &Path,
    control_root: &Path,
) -> (SelectedVoiceEngine, Option<PathBuf>) {
    let engine = read_voice_engine_for_platform(control_root, AiShortcutPlatform::Linux);
    let model = keytao_core::speech_models::read_selected(
        models_root,
        control_root,
        AiShortcutPlatform::Linux,
    )
    .map(|installed| installed.model_path);
    (SelectedVoiceEngine::from_core(engine), model)
}

/// Executable name of the offline speech recognition helper sitting beside
/// `keytao-ime`.
pub const HELPER_BIN_NAME: &str = "keytao-voice";

/// X11 / XKB / IBus keysym for Escape.
pub const XK_ESCAPE: u32 = 0xff1b;

/// Non-animated poll cadence while voice is active (listening in background,
/// starting, error countdown, or waiting for composition / commit retry).
pub const POLL_VIEW_INTERVAL: Duration = Duration::from_millis(80);

/// Animation tick cadence while fading in/out or animating level bars/spinner.
pub const POLL_ANIM_INTERVAL: Duration = Duration::from_millis(16);

/// How long finished text waits for an open composition to close (before force-
/// committing the composition) or for a refusing application to accept it.
pub const PENDING_TEXT_TIMEOUT: Duration = Duration::from_secs(10);

const RIME_MOD_SHIFT: u32 = 1 << 0;
const RIME_MOD_CONTROL: u32 = 1 << 2;
const RIME_MOD_ALT: u32 = 1 << 3;
const RIME_MOD_ALTGR: u32 = 1 << 7;
const RIME_MOD_SUPER: u32 = 1 << 26;
/// Amendment rule 5: Esc cancels only when pressed with NO modifier.
/// Lock states (CapsLock / NumLock) are not modifiers.
const ESC_FORBIDDEN_MODS: u32 =
    RIME_MOD_SHIFT | RIME_MOD_CONTROL | RIME_MOD_ALT | RIME_MOD_ALTGR | RIME_MOD_SUPER;

/// Which Linux backend owns a [`FieldId`].
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub enum BackendKind {
    WaylandWlroots,
    WaylandKde,
    X11,
    IbusShim,
    GnomeIbus,
}

/// Identifies the input field / context that owns an active dictation.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub enum FieldId {
    WaylandWlroots(u64),
    WaylandKde(u64),
    X11 {
        client_win: u32,
        focus_win: u32,
        im_id: u16,
        ic_id: u16,
        seq: u64,
    },
    IbusContext(u64),
    GnomeEngine(u64),
}

impl FieldId {
    pub const fn backend(self) -> BackendKind {
        match self {
            Self::WaylandWlroots(_) => BackendKind::WaylandWlroots,
            Self::WaylandKde(_) => BackendKind::WaylandKde,
            Self::X11 { .. } => BackendKind::X11,
            Self::IbusContext(_) => BackendKind::IbusShim,
            Self::GnomeEngine(_) => BackendKind::GnomeIbus,
        }
    }
}

/// Result of inspecting a key press against the active voice state before
/// handing the key to librime / the application.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeyIntercept {
    /// Esc during `Listening` or `Converting`: dictation cancelled and key
    /// (plus its release) must be swallowed.
    CancelAndSwallow,
    /// A visible error bar was dismissed by this key; the key itself proceeds
    /// untouched.
    DismissedError,
    /// Voice did not intercept the key.
    PassThrough,
}

/// Result of handling a `voice_toggle` key event.
#[derive(Clone, Debug, PartialEq)]
pub enum ToggleOutcome {
    /// Password/PIN/hidden-text field or daemon disabled: shortcut does nothing.
    Ignored,
    /// Helper binary is not installed: voice does not exist; forward shortcut to
    /// the application and show nothing.
    HelperMissing,
    /// Toggle was accepted by the voice controller; caller swallows key/release
    /// and applies the returned tick.
    Handled(VoiceTick),
}

/// Snapshot of what the floating voice bar should render right now.
#[derive(Clone, Debug, PartialEq)]
pub struct VoiceBarFrame {
    pub dictation: u64,
    pub phase: VoiceBarPhase,
    pub text: String,
    pub level: f32,
    pub anim_time: Duration,
    pub opacity: f32,
    pub offset_y: f32,
    pub reduce_motion: bool,
}

/// Action to execute for finished recognition text (amendment rule 1:
/// committing an open composition after 10 s and writing the voice text are
/// always two separate steps, never one).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum VoiceCommitAction {
    /// Step 1a: finished text waited >= 10 s while a composition stayed open.
    /// Commit the open composition ALONE through the exact AI-shortcut path;
    /// do not touch the voice text or clear voice state.
    CommitComposition { id: u64 },
    /// Step 1b: no composition is open; write `text` once through the normal
    /// commit path and report acceptance via `report_commit_result`.
    WriteText { id: u64, text: String },
}

/// Output of one non-blocking voice tick for the owner field.
#[derive(Clone, Debug, PartialEq)]
pub struct VoiceTick {
    /// Current dictation number (`0` when idle).
    pub dictation: u64,
    /// Visual bar frame to display, or `None` when the bar must be hidden.
    pub bar: Option<VoiceBarFrame>,
    /// Auxiliary text for GNOME / Kimpanel-only mode (`None` when hidden or
    /// when a composition is open).
    pub auxiliary_text: Option<String>,
    /// Next commit step for finished text, if any.
    pub commit: Option<VoiceCommitAction>,
    /// Delay until the next tick, or `None` when completely idle (no timer).
    pub next_poll: Option<Duration>,
}

impl VoiceTick {
    pub fn idle() -> Self {
        Self {
            dictation: 0,
            bar: None,
            auxiliary_text: None,
            commit: None,
            next_poll: None,
        }
    }

    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn poll_timeout_ms(&self) -> i32 {
        self.next_poll
            .map(|d| d.as_millis().min(i32::MAX as u128) as i32)
            .unwrap_or(-1)
    }
}

/// Convert `keytao_voice::Phase` into `keytao_theme::voice_bar::VoiceBarPhase`.
pub const fn phase_to_bar_phase(phase: Phase) -> VoiceBarPhase {
    match phase {
        Phase::Hidden => VoiceBarPhase::Hidden,
        Phase::Starting | Phase::Converting => VoiceBarPhase::Converting,
        Phase::Listening => VoiceBarPhase::Listening,
        Phase::NoPermission => VoiceBarPhase::NoPermission,
        Phase::NoMicrophone => VoiceBarPhase::NoMicrophone,
        Phase::NoModel => VoiceBarPhase::NoModel,
        Phase::Failed => VoiceBarPhase::Failed,
    }
}

/// Auxiliary text for GNOME (`draws_candidates() == false`) and Kimpanel-only
/// fallback. Never called while a composition is open.
pub fn auxiliary_text(phase: Phase, text: &str) -> Option<String> {
    if phase == Phase::Starting {
        return Some("语音启动中…".to_owned());
    }
    auxiliary_text_for_bar_phase(phase_to_bar_phase(phase), text)
}

pub fn auxiliary_text_for_bar_phase(phase: VoiceBarPhase, text: &str) -> Option<String> {
    match phase {
        VoiceBarPhase::Hidden => None,
        VoiceBarPhase::Listening | VoiceBarPhase::Converting => {
            if text.trim().is_empty() {
                Some("🎤 …".to_owned())
            } else {
                Some(format!("🎤 {text}"))
            }
        }
        VoiceBarPhase::NoPermission => Some("🎤 没有麦克风权限".to_owned()),
        VoiceBarPhase::NoModel => {
            let trimmed = text.trim();
            if trimmed.is_empty() {
                Some("🎤 还没有语音模型".to_owned())
            } else {
                Some(format!("🎤 {trimmed}"))
            }
        }
        VoiceBarPhase::NoMicrophone => Some("🎤 没有找到麦克风".to_owned()),
        VoiceBarPhase::Failed => Some("🎤 没有识别成功".to_owned()),
        VoiceBarPhase::StartFailed => Some("🎤 语音输入没有启动".to_owned()),
    }
}

/// Lay out the voice bar for Linux using the shared `keytao_theme::voice_bar`
/// layout, omitting the `[去开启]` button on `NoPermission` because Linux has
/// no common microphone permission settings page.
pub fn layout_linux_voice_bar<F>(
    input: &VoiceBarInput<'_>,
    measure_text: F,
) -> Option<VoiceBarLayout>
where
    F: FnMut(&str, f32, FontWeight) -> Size,
{
    let mut layout = layout_voice_bar(input, measure_text)?;
    if input.phase == VoiceBarPhase::NoPermission {
        let before_len = layout.items.len();
        layout.items.retain(|item| {
            !matches!(
                item,
                VoiceBarItem::Button {
                    action: VoiceBarButtonAction::OpenMicrophoneSettings,
                    ..
                }
            )
        });
        if layout.items.len() != before_len {
            let s = if input.scale.is_finite() && input.scale > 0.0 {
                input.scale
            } else {
                1.0
            };
            let pad_x = BAR_PADDING_X * s;
            let max_w = BAR_MAX_WIDTH * s;
            let mut content_right = pad_x;
            for item in &mut layout.items {
                match item {
                    VoiceBarItem::Icon { rect, .. } => {
                        content_right = content_right.max(rect.right());
                    }
                    VoiceBarItem::LevelBars { rects, .. } => {
                        if let Some(last) = rects.last() {
                            content_right = content_right.max(last.right());
                        }
                    }
                    VoiceBarItem::Text {
                        x,
                        width,
                        clip,
                        fade_left,
                        ..
                    } => {
                        let available = (max_w - clip.x - pad_x).max(0.0);
                        let new_slot = (*width).min(available);
                        clip.width = new_slot;
                        if *width > new_slot + 0.25 {
                            *x = clip.x + clip.width - *width;
                            *fade_left = (voice_bar::TEXT_FADE_LEFT_WIDTH * s).min(clip.width);
                        } else {
                            *x = clip.x;
                            *fade_left = 0.0;
                        }
                        content_right = content_right.max(clip.right());
                    }
                    VoiceBarItem::Button { rect, .. } => {
                        content_right = content_right.max(rect.right());
                    }
                }
            }
            layout.size.width = (content_right + pad_x).min(max_w);
        }
    }
    Some(layout)
}

/// Command executed when clicking a voice bar button on Linux.
pub fn button_action_command(action: VoiceBarButtonAction) -> Option<(&'static str, &'static str)> {
    match action {
        VoiceBarButtonAction::OpenModelDownload => Some(("keytao-app", VOICE_MODEL_DOWNLOAD_URI)),
        VoiceBarButtonAction::OpenMicrophoneSettings => None,
    }
}

/// Launch the Linux action for a voice bar button (opens `keytao://ime/voice`
/// via `keytao-app`, matching `ai_actions.rs`).
#[cfg(target_os = "linux")]
pub fn launch_button_action(action: VoiceBarButtonAction) {
    let Some((program, uri)) = button_action_command(action) else {
        return;
    };
    match std::process::Command::new(program).arg(uri).spawn() {
        Ok(mut child) => {
            std::thread::spawn(move || {
                let _ = child.wait();
            });
        }
        Err(error) => tracing::warn!(%error, uri, "could not launch voice action"),
    }
}

/// Return button rectangles in layout coordinates (for X11/Wayland input region
/// restriction: no input region outside buttons).
#[cfg(test)]
pub fn layout_button_rects(layout: &VoiceBarLayout) -> Vec<keytao_theme::voice_bar::Rect> {
    layout
        .items
        .iter()
        .filter_map(|item| match item {
            VoiceBarItem::Button { rect, .. } => Some(*rect),
            _ => None,
        })
        .collect()
}

/// Resolve the `keytao-voice` helper binary sitting next to `current_exe` after
/// resolving symlinks. Returns an absolute path to an executable regular file.
pub fn resolve_helper_path(current_exe: &Path) -> Option<PathBuf> {
    let resolved_exe = std::fs::canonicalize(current_exe).ok()?;
    let candidate = resolved_exe.parent()?.join(HELPER_BIN_NAME);
    if !is_executable_file(&candidate) {
        return None;
    }
    let resolved_helper = std::fs::canonicalize(&candidate).unwrap_or(candidate);
    resolved_helper.is_absolute().then_some(resolved_helper)
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = std::fs::metadata(path) else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

/// Discover the default `HelperSpec` (`mic: true`) for the running daemon.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn resolve_default_helper_spec() -> Option<HelperSpec> {
    let exe = std::env::current_exe().ok()?;
    let program = resolve_helper_path(&exe)?;
    Some(HelperSpec {
        program,
        args: Vec::new(),
        mic: true,
    })
}

/// Read the Linux desktop reduced-motion preference without blocking or adding
/// dependencies.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn system_reduce_motion() -> bool {
    if let Ok(val) = std::env::var("KEYTAO_REDUCE_MOTION") {
        match val.trim().to_ascii_lowercase().as_str() {
            "1" | "true" | "yes" | "on" => return true,
            "0" | "false" | "no" | "off" => return false,
            _ => {}
        }
    }
    if let Ok(val) = std::env::var("GTK_ENABLE_ANIMATIONS") {
        if matches!(val.trim().to_ascii_lowercase().as_str(), "0" | "false") {
            return true;
        }
    }
    let config_dir = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| {
            std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config"))
        });
    let Some(config_dir) = config_dir else {
        return false;
    };
    if let Ok(contents) = std::fs::read_to_string(config_dir.join("gtk-3.0/settings.ini")) {
        if parse_gtk_animations_disabled(&contents) {
            return true;
        }
    }
    if let Ok(contents) = std::fs::read_to_string(config_dir.join("kdeglobals")) {
        if parse_kde_animations_disabled(&contents) {
            return true;
        }
    }
    false
}

fn parse_gtk_animations_disabled(contents: &str) -> bool {
    for line in contents.lines() {
        let line = line.trim();
        if line.starts_with('#') || line.starts_with(';') {
            continue;
        }
        if let Some((key, value)) = line.split_once('=') {
            if key.trim().eq_ignore_ascii_case("gtk-enable-animations") {
                let v = value.trim().to_ascii_lowercase();
                return matches!(v.as_str(), "0" | "false");
            }
        }
    }
    false
}

fn parse_kde_animations_disabled(contents: &str) -> bool {
    for line in contents.lines() {
        let line = line.trim();
        if line.starts_with('#') || line.starts_with(';') {
            continue;
        }
        if let Some((key, value)) = line.split_once('=') {
            if key.trim() == "AnimationDurationFactor" {
                if let Ok(factor) = value.trim().parse::<f32>() {
                    return factor <= 0.0;
                }
            }
        }
    }
    false
}

#[derive(Clone, Debug)]
struct VisibleContent {
    dictation: u64,
    phase: VoiceBarPhase,
    text: String,
    level: f32,
}

#[derive(Clone, Copy, Debug)]
enum FadeState {
    Hidden,
    FadingIn { started: Instant },
    Shown,
    FadingOut { started: Instant },
}

#[derive(Clone, Debug)]
struct PendingText {
    id: u64,
    text: String,
    arrived_at: Instant,
    /// Started on the first step-1b write attempt (not when text arrived).
    first_write_try: Option<Instant>,
    attempts: u32,
}

/// Why a field ended. Only `FocusOut` remembers the cancel time for the 5 s
/// post-cancel menu guard.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FieldEnd {
    FocusOut,
    Other,
}

/// Window after a focus-out cancels a running dictation during which a tray
/// menu click ends silently instead of starting a new dictation (L1).
const VOICE_MENU_POST_CANCEL_SUPPRESS_MS: u64 = 5_000;

struct VoiceInner {
    dictation: Option<Dictation>,
    owner: Option<FieldId>,
    selected_engine: Option<SelectedVoiceEngine>,
    composition_open: bool,
    pending_texts: VecDeque<PendingText>,
    next_pending_id: u64,
    shown_since: Option<Instant>,
    fade: FadeState,
    last_visible: Option<VisibleContent>,
    level_meter: LevelMeter,
    reduce_motion: bool,
    next_monitor_gen: u64,
    monitor_active_gen: Option<u64>,
    last_focus_out_cancel_ms: Option<u64>,
}

impl Default for VoiceInner {
    fn default() -> Self {
        Self {
            dictation: None,
            owner: None,
            selected_engine: None,
            composition_open: false,
            pending_texts: VecDeque::new(),
            next_pending_id: 1,
            shown_since: None,
            fade: FadeState::Hidden,
            last_visible: None,
            level_meter: LevelMeter::default(),
            reduce_motion: false,
            next_monitor_gen: 1,
            monitor_active_gen: None,
            last_focus_out_cancel_ms: None,
        }
    }
}

/// Daemon-wide listener for sleep, screen lock, and user-session switches.
/// Started when a dictation runs and stopped as soon as it ends.
pub trait SessionMonitor: Send + Sync {
    fn start(&self, generation: u64);
    fn stop(&self);
}

#[cfg(target_os = "linux")]
impl SessionMonitor for crate::session_watch::DbusSessionMonitor {
    fn start(&self, generation: u64) {
        crate::session_watch::DbusSessionMonitor::start(self, generation);
    }

    fn stop(&self) {
        crate::session_watch::DbusSessionMonitor::stop(self);
    }
}

/// Daemon-wide voice controller owning a single lazy `keytao_voice::Dictation`
/// shared across every Linux backend.
pub struct DaemonVoice {
    inner: Mutex<VoiceInner>,
    helper_resolver: Box<dyn Fn() -> Option<HelperSpec> + Send + Sync>,
    model_resolver: Box<dyn Fn() -> (Option<SelectedVoiceEngine>, Option<PathBuf>) + Send + Sync>,
    reduce_motion_resolver: Box<dyn Fn() -> bool + Send + Sync>,
    session_monitor: Option<Arc<dyn SessionMonitor>>,
    monitor_sync: Mutex<Option<u64>>,
}

#[cfg(target_os = "linux")]
static GLOBAL_VOICE: std::sync::OnceLock<DaemonVoice> = std::sync::OnceLock::new();

#[cfg(all(target_os = "linux", test))]
static TEST_RESOLVERS: Mutex<Option<(Option<HelperSpec>, Option<PathBuf>)>> = Mutex::new(None);

#[cfg(all(target_os = "linux", test))]
static TEST_VOICE_LOCK: Mutex<()> = Mutex::new(());

#[cfg(all(target_os = "linux", test))]
pub(crate) struct GlobalVoiceTestGuard {
    _lock: std::sync::MutexGuard<'static, ()>,
}

#[cfg(all(target_os = "linux", test))]
impl GlobalVoiceTestGuard {
    pub(crate) fn set_resolvers(&self, helper: Option<HelperSpec>, model: Option<PathBuf>) {
        global().shutdown();
        *TEST_RESOLVERS
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some((helper, model));
    }
}

#[cfg(all(target_os = "linux", test))]
impl Drop for GlobalVoiceTestGuard {
    fn drop(&mut self) {
        global().shutdown();
        *TEST_RESOLVERS
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = None;
    }
}

/// A fake helper in `dir` that answers a start with "ready", and with `done` as the
/// finished text when given.
#[cfg(all(test, target_os = "linux"))]
pub(crate) fn test_fake_helper(dir: &Path, done: Option<&str>) -> HelperSpec {
    std::fs::create_dir_all(dir).unwrap();
    let script = dir.join("fake-helper.py");
    std::fs::write(
        &script,
        r#"import json, struct, sys
def send(kind, message):
    out = json.dumps(message, ensure_ascii=False).encode()
    sys.stdout.buffer.write(struct.pack('<BI', kind, len(out)) + out)
    sys.stdout.buffer.flush()
while True:
    header = sys.stdin.buffer.read(5)
    if len(header) < 5:
        break
    kind, size = struct.unpack('<BI', header)
    payload = sys.stdin.buffer.read(size)
    if kind == 1:
        id = json.loads(payload)['id']
        send(0x11, {'id': id})
        if len(sys.argv) > 1:
            send(0x14, {'id': id, 'text': sys.argv[1]})
"#,
    )
    .unwrap();
    let mut args = vec!["python3".into(), "-u".into(), script.display().to_string()];
    args.extend(done.map(str::to_owned));
    HelperSpec {
        program: PathBuf::from("/usr/bin/env"),
        args,
        mic: true,
    }
}

/// Install an isolated fake helper & model path for Linux backend integration
/// tests exercising `voice::global()`. Serialized across tests and cleaned up
/// automatically on drop.
#[cfg(all(target_os = "linux", test))]
pub(crate) fn install_test_global_voice(
    helper: Option<HelperSpec>,
    model: Option<PathBuf>,
) -> GlobalVoiceTestGuard {
    let lock = TEST_VOICE_LOCK
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    global().shutdown();
    *TEST_RESOLVERS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner) = Some((helper, model));
    GlobalVoiceTestGuard { _lock: lock }
}

#[cfg(target_os = "linux")]
pub fn global() -> &'static DaemonVoice {
    GLOBAL_VOICE.get_or_init(DaemonVoice::new_default)
}

/// Cancel any running dictation and terminate the helper process.
/// Called during daemon shutdown and `hot_update` restart.
#[cfg(target_os = "linux")]
pub fn shutdown_global() {
    if let Some(voice) = GLOBAL_VOICE.get() {
        voice.shutdown();
    }
}

impl DaemonVoice {
    #[cfg(target_os = "linux")]
    pub fn new_default() -> Self {
        let monitor =
            Arc::new(crate::session_watch::DbusSessionMonitor::new(|generation, reason| {
                tracing::info!(
                    generation,
                    reason,
                    "voice dictation cancelled by system event"
                );
                global().cancel_for_system_event(generation);
            }));
        Self::with_selected_resolvers_and_monitor(
            || {
                #[cfg(test)]
                if let Some((ref helper, _)) = *TEST_RESOLVERS
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                {
                    return helper.clone();
                }
                resolve_default_helper_spec()
            },
            || {
                #[cfg(test)]
                if let Some((_, ref model)) = *TEST_RESOLVERS
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                {
                    return (None, model.clone());
                }
                let Some(control_root) = keytao_core::default_user_data_dir() else {
                    return (Some(SelectedVoiceEngine::SenseVoice), None);
                };
                let Some(models_root) = keytao_core::speech_models::default_models_dir() else {
                    let engine =
                        read_voice_engine_for_platform(&control_root, AiShortcutPlatform::Linux);
                    return (Some(SelectedVoiceEngine::from_core(engine)), None);
                };
                let (engine, model) = resolve_selected_model_in(&models_root, &control_root);
                (Some(engine), model)
            },
            system_reduce_motion,
            Some(monitor),
        )
    }

    #[cfg(test)]
    pub fn with_resolvers<H, M, R>(helper_resolver: H, model_resolver: M, reduce_motion: R) -> Self
    where
        H: Fn() -> Option<HelperSpec> + Send + Sync + 'static,
        M: Fn() -> Option<PathBuf> + Send + Sync + 'static,
        R: Fn() -> bool + Send + Sync + 'static,
    {
        Self::with_resolvers_and_monitor(helper_resolver, model_resolver, reduce_motion, None)
    }

    #[cfg(test)]
    pub fn with_selected_resolvers<H, M, R>(
        helper_resolver: H,
        model_resolver: M,
        reduce_motion: R,
    ) -> Self
    where
        H: Fn() -> Option<HelperSpec> + Send + Sync + 'static,
        M: Fn() -> (Option<SelectedVoiceEngine>, Option<PathBuf>) + Send + Sync + 'static,
        R: Fn() -> bool + Send + Sync + 'static,
    {
        Self::with_selected_resolvers_and_monitor(
            helper_resolver,
            model_resolver,
            reduce_motion,
            None,
        )
    }

    #[cfg(test)]
    pub fn with_resolvers_and_monitor<H, M, R>(
        helper_resolver: H,
        model_resolver: M,
        reduce_motion: R,
        session_monitor: Option<Arc<dyn SessionMonitor>>,
    ) -> Self
    where
        H: Fn() -> Option<HelperSpec> + Send + Sync + 'static,
        M: Fn() -> Option<PathBuf> + Send + Sync + 'static,
        R: Fn() -> bool + Send + Sync + 'static,
    {
        Self::with_selected_resolvers_and_monitor(
            helper_resolver,
            move || (None, model_resolver()),
            reduce_motion,
            session_monitor,
        )
    }

    pub fn with_selected_resolvers_and_monitor<H, M, R>(
        helper_resolver: H,
        model_resolver: M,
        reduce_motion: R,
        session_monitor: Option<Arc<dyn SessionMonitor>>,
    ) -> Self
    where
        H: Fn() -> Option<HelperSpec> + Send + Sync + 'static,
        M: Fn() -> (Option<SelectedVoiceEngine>, Option<PathBuf>) + Send + Sync + 'static,
        R: Fn() -> bool + Send + Sync + 'static,
    {
        Self {
            inner: Mutex::new(VoiceInner::default()),
            helper_resolver: Box::new(helper_resolver),
            model_resolver: Box::new(model_resolver),
            reduce_motion_resolver: Box::new(reduce_motion),
            session_monitor,
            monitor_sync: Mutex::new(None),
        }
    }

    fn update_desired_monitor_locked(inner: &mut VoiceInner) -> bool {
        let before = inner.monitor_active_gen;
        if Self::needs_session_monitor(inner) {
            if inner.monitor_active_gen.is_none() {
                let gen_id = inner.next_monitor_gen;
                inner.next_monitor_gen = inner.next_monitor_gen.wrapping_add(1).max(1);
                inner.monitor_active_gen = Some(gen_id);
            }
        } else {
            inner.monitor_active_gen = None;
        }
        inner.monitor_active_gen != before
    }

    fn sync_session_monitor(&self) {
        let Some(monitor) = &self.session_monitor else {
            return;
        };
        let mut synced = self
            .monitor_sync
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let desired = self.lock().monitor_active_gen;
        if *synced == desired {
            return;
        }
        match desired {
            Some(gen_id) => {
                monitor.start(gen_id);
                *synced = Some(gen_id);
            }
            None => {
                monitor.stop();
                *synced = None;
            }
        }
    }

    fn is_running_dictation(inner: &mut VoiceInner) -> bool {
        inner.dictation.as_mut().is_some_and(|d| {
            d.is_active()
                && matches!(
                    d.view().phase,
                    Phase::Starting | Phase::Listening | Phase::Converting
                )
        })
    }

    fn needs_session_monitor(inner: &mut VoiceInner) -> bool {
        !inner.pending_texts.is_empty()
            || inner
                .dictation
                .as_mut()
                .is_some_and(|d| d.is_active() && !d.view().phase.is_error())
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, VoiceInner> {
        self.inner
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// True if a helper binary is available (or a `Dictation` is currently active).
    /// Does NOT spawn any process or thread, and never holds the state lock
    /// while invoking `helper_resolver` (amendment rule 8).
    pub fn is_available(&self) -> bool {
        if self
            .lock()
            .dictation
            .as_ref()
            .is_some_and(Dictation::is_active)
        {
            return true;
        }
        (self.helper_resolver)().is_some()
    }

    #[cfg(test)]
    pub fn is_listening(&self) -> bool {
        self.lock()
            .dictation
            .as_mut()
            .is_some_and(|d| d.view().phase == Phase::Listening)
    }

    /// True when the controller has never initialized `Dictation` (zero process,
    /// zero thread).
    #[cfg(test)]
    pub fn has_dictation_instance(&self) -> bool {
        self.lock().dictation.is_some()
    }

    /// True when finished text has arrived from the helper and is queued for `field`.
    #[cfg(all(target_os = "linux", test))]
    pub(crate) fn has_pending_text_for(&self, field: FieldId) -> bool {
        let mut inner = self.lock();
        if inner.owner != Some(field) {
            return false;
        }
        Self::harvest_finished_text(&mut inner, Instant::now());
        !inner.pending_texts.is_empty()
    }

    /// True while `field` owns an active dictation, visible/fading bar, or
    /// pending text commit (used to decide whether backend timers stay armed).
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn is_active_for(&self, field: FieldId) -> bool {
        let mut inner = self.lock();
        if inner.owner != Some(field) {
            return false;
        }
        if !inner.pending_texts.is_empty() || !matches!(inner.fade, FadeState::Hidden) {
            return true;
        }
        inner
            .dictation
            .as_mut()
            .is_some_and(|d| d.is_active() || d.view().phase != Phase::Hidden)
    }

    /// Handle a key press BEFORE librime / app sees it.
    /// - Unmodified Esc during `Listening` or `Converting` cancels dictation
    ///   and must be swallowed (press and release).
    /// - Any non-modifier key (other than the voice shortcut itself) dismisses a
    ///   visible error bar and passes through untouched.
    pub fn on_key_press(
        &self,
        field: FieldId,
        keysym: u32,
        mods: u32,
        is_modifier: bool,
        is_voice_shortcut: bool,
    ) -> KeyIntercept {
        self.on_key_press_at(
            field,
            keysym,
            mods,
            is_modifier,
            is_voice_shortcut,
            Instant::now(),
        )
    }

    pub fn on_key_press_at(
        &self,
        field: FieldId,
        keysym: u32,
        mods: u32,
        is_modifier: bool,
        is_voice_shortcut: bool,
        now: Instant,
    ) -> KeyIntercept {
        let (intercept, sync_monitor) = {
            let mut inner = self.lock();
            inner.last_focus_out_cancel_ms = None;
            if inner.owner.is_some_and(|o| o != field) {
                Self::cancel_locked(&mut inner, true);
                (KeyIntercept::PassThrough, Self::update_desired_monitor_locked(&mut inner))
            } else if inner.owner != Some(field) {
                (KeyIntercept::PassThrough, false)
            } else {
                let phase = inner
                    .dictation
                    .as_mut()
                    .map_or(Phase::Hidden, |d| d.view().phase);
                if keysym == XK_ESCAPE
                    && (mods & ESC_FORBIDDEN_MODS == 0)
                    && matches!(phase, Phase::Starting | Phase::Listening | Phase::Converting)
                {
                    if let Some(d) = inner.dictation.as_mut() {
                        d.cancel();
                    }
                    inner.pending_texts.clear();
                    Self::begin_fade_out_or_hide(&mut inner, now, false);
                    (
                        KeyIntercept::CancelAndSwallow,
                        Self::update_desired_monitor_locked(&mut inner),
                    )
                } else if phase.is_error() && !is_modifier && !is_voice_shortcut {
                    if let Some(d) = inner.dictation.as_mut() {
                        d.dismiss_error();
                    }
                    Self::hide_immediately(&mut inner);
                    if inner.pending_texts.is_empty() {
                        inner.owner = None;
                    }
                    (
                        KeyIntercept::DismissedError,
                        Self::update_desired_monitor_locked(&mut inner),
                    )
                } else {
                    (KeyIntercept::PassThrough, false)
                }
            }
        };
        if sync_monitor {
            self.sync_session_monitor();
        }
        intercept
    }

    /// Handle a `voice_toggle` shortcut trigger for `field`.
    pub fn on_voice_toggle(
        &self,
        field: FieldId,
        policy_composing: bool,
        engine_enabled: bool,
    ) -> ToggleOutcome {
        self.on_voice_toggle_at(field, policy_composing, engine_enabled, Instant::now())
    }

    pub fn on_voice_toggle_at(
        &self,
        field: FieldId,
        policy_composing: bool,
        engine_enabled: bool,
        now: Instant,
    ) -> ToggleOutcome {
        if !policy_composing || !engine_enabled {
            return ToggleOutcome::Ignored;
        }
        // Amendment rule 8: never hold the state mutex while invoking external
        // filesystem/config resolvers.
        let needs_dictation = self.lock().dictation.is_none();
        let resolved_spec = if needs_dictation {
            let Some(spec) = (self.helper_resolver)() else {
                return ToggleOutcome::HelperMissing;
            };
            Some(spec)
        } else {
            None
        };
        let reduce_motion = (self.reduce_motion_resolver)();
        let (selected_engine, model) = (self.model_resolver)();

        let (outcome, sync_monitor) = {
            let mut inner = self.lock();
            inner.last_focus_out_cancel_ms = None;
            if inner.dictation.is_none() {
                if let Some(spec) = resolved_spec {
                    inner.dictation = Some(Dictation::new(spec));
                } else {
                    return ToggleOutcome::HelperMissing;
                }
            }
            if inner.owner.is_some_and(|o| o != field) {
                Self::cancel_locked(&mut inner, true);
            } else if inner.owner == Some(field) {
                // Amendment rule 6: text that is finished but not fetched yet
                // survives a new shortcut — fetch it BEFORE `d.toggle()` clears
                // `Dictation`'s internal completed buffer.
                Self::harvest_finished_text(&mut inner, now);
            }
            inner.reduce_motion = reduce_motion;
            inner.owner = Some(field);
            inner.selected_engine = selected_engine;
            inner.composition_open = false;
            if let Some(d) = inner.dictation.as_mut() {
                d.toggle(model.as_deref());
            }
            let tick = Self::tick_locked(&mut inner, field, false, now);
            let changed = Self::update_desired_monitor_locked(&mut inner);
            (ToggleOutcome::Handled(tick), changed)
        };
        if sync_monitor {
            self.sync_session_monitor();
        }
        outcome
    }

    /// Handle a tray-menu voice toggle trigger carrying the `CLOCK_BOOTTIME` click timestamp.
    pub fn on_menu_voice_toggle(
        &self,
        field: FieldId,
        policy_composing: bool,
        engine_enabled: bool,
        clicked_at_ms: u64,
    ) -> ToggleOutcome {
        if !policy_composing || !engine_enabled {
            return ToggleOutcome::Ignored;
        }
        {
            let mut inner = self.lock();
            let cancel_ms = inner.last_focus_out_cancel_ms.take();
            if !Self::is_running_dictation(&mut inner)
                && cancel_ms.is_some_and(|c| {
                    clicked_at_ms >= c && clicked_at_ms - c < VOICE_MENU_POST_CANCEL_SUPPRESS_MS
                })
            {
                return ToggleOutcome::Ignored;
            }
        }
        self.on_voice_toggle_at(field, policy_composing, engine_enabled, Instant::now())
    }

    /// Focus moved into `field`. Cancels any dictation owned by another field.
    pub fn on_focus_in(&self, field: FieldId) -> bool {
        let (cancelled, sync_monitor) = {
            let mut inner = self.lock();
            if inner.owner.is_some_and(|o| o != field) {
                Self::cancel_locked(&mut inner, true);
                (true, Self::update_desired_monitor_locked(&mut inner))
            } else {
                (false, false)
            }
        };
        if sync_monitor {
            self.sync_session_monitor();
        }
        cancelled
    }

    /// Single canonical "this field has ended" entry point used by every
    /// backend for focus_out, unset_focus, deactivate, destroy, disable, reset,
    /// sensitive content type, or client disconnect. Cancels immediately and
    /// drops any pending text for `field`.
    pub fn end_field(&self, field: FieldId, reason: FieldEnd) -> bool {
        let now_ms = (reason == FieldEnd::FocusOut)
            .then(crate::voice_wiring::boottime_millis)
            .flatten();
        self.end_field_at(field, reason, now_ms)
    }

    fn end_field_at(&self, field: FieldId, reason: FieldEnd, now_ms: Option<u64>) -> bool {
        let (cancelled, sync_monitor) = {
            let mut inner = self.lock();
            if inner.owner == Some(field) {
                let was_running =
                    reason == FieldEnd::FocusOut && Self::is_running_dictation(&mut inner);
                Self::cancel_locked(&mut inner, true);
                if was_running {
                    inner.last_focus_out_cancel_ms = now_ms;
                }
                (true, Self::update_desired_monitor_locked(&mut inner))
            } else {
                (false, false)
            }
        };
        if sync_monitor {
            self.sync_session_monitor();
        }
        cancelled
    }

    /// End any active dictation owned by `backend` (called when a backend loses
    /// its daemon/display connection or exits its loop in multi-backend mode).
    /// Leaves dictations owned by sibling backends untouched.
    pub fn end_backend(&self, backend: BackendKind) -> bool {
        let (cancelled, sync_monitor) = {
            let mut inner = self.lock();
            if inner.owner.is_some_and(|o| o.backend() == backend) {
                Self::cancel_locked(&mut inner, true);
                (true, Self::update_desired_monitor_locked(&mut inner))
            } else {
                (false, false)
            }
        };
        if sync_monitor {
            self.sync_session_monitor();
        }
        cancelled
    }

    /// The input method daemon was switched off.
    pub fn on_daemon_disabled(&self) -> bool {
        let (cancelled, sync_monitor) = {
            let mut inner = self.lock();
            if inner.owner.is_some()
                || !inner.pending_texts.is_empty()
                || inner.dictation.as_ref().is_some_and(Dictation::is_active)
            {
                Self::cancel_locked(&mut inner, true);
                (true, Self::update_desired_monitor_locked(&mut inner))
            } else {
                (false, false)
            }
        };
        if sync_monitor {
            self.sync_session_monitor();
        }
        cancelled
    }

    /// Cancel any active dictation due to system sleep, screen lock, or user
    /// session switch (Amendment Rule 10). Carries the watcher generation so a
    /// stale callback from an earlier watch session cannot cancel a newer one
    /// (Finding 8).
    pub fn cancel_for_system_event(&self, generation: u64) -> bool {
        let (cancelled, sync_monitor) = {
            let mut inner = self.lock();
            if inner.monitor_active_gen != Some(generation) {
                return false;
            }
            let did_cancel = if inner.owner.is_some()
                || !inner.pending_texts.is_empty()
                || inner.dictation.as_ref().is_some_and(Dictation::is_active)
            {
                Self::cancel_locked(&mut inner, true);
                true
            } else {
                false
            };
            inner.monitor_active_gen = None;
            (did_cancel, true)
        };
        if sync_monitor {
            self.sync_session_monitor();
        }
        cancelled
    }

    /// Dismiss any visible error phase for `field` (e.g. after clicking
    /// `[去下载]`). Carries the dictation number (amendment rule 7): a callback
    /// with an older dictation number does nothing.
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn dismiss_error(&self, field: FieldId, dictation: u64) -> bool {
        let (dismissed, sync_monitor) = {
            let mut inner = self.lock();
            if inner.owner != Some(field) {
                return false;
            }
            let current_dictation = inner
                .dictation
                .as_mut()
                .map_or(0, |d| d.view().dictation);
            if dictation != 0 && current_dictation != dictation {
                return false;
            }
            if let Some(d) = inner.dictation.as_mut() {
                d.dismiss_error();
            }
            Self::hide_immediately(&mut inner);
            if inner.pending_texts.is_empty() {
                inner.owner = None;
            }
            (true, Self::update_desired_monitor_locked(&mut inner))
        };
        if sync_monitor {
            self.sync_session_monitor();
        }
        dismissed
    }

    /// Advance the non-blocking voice state machine for `field`.
    pub fn tick(&self, field: FieldId, composition_open: bool) -> VoiceTick {
        self.tick_at(field, composition_open, Instant::now())
    }

    pub fn tick_at(&self, field: FieldId, composition_open: bool, now: Instant) -> VoiceTick {
        let (tick, sync_monitor) = {
            let mut inner = self.lock();
            let tick = Self::tick_locked(&mut inner, field, composition_open, now);
            let changed = Self::update_desired_monitor_locked(&mut inner);
            (tick, changed)
        };
        if sync_monitor {
            self.sync_session_monitor();
        }
        tick
    }

    /// Report whether the application accepted committing `pending_id`.
    /// When refused, the text is retained and retried until 10 s have passed
    /// since the FIRST write try of step 1b (amendment rule 1b).
    pub fn report_commit_result(&self, field: FieldId, pending_id: u64, accepted: bool) {
        self.report_commit_result_at(field, pending_id, accepted, Instant::now());
    }

    pub fn report_commit_result_at(
        &self,
        field: FieldId,
        pending_id: u64,
        accepted: bool,
        now: Instant,
    ) {
        let sync_monitor = {
            let mut inner = self.lock();
            if inner.owner != Some(field) {
                return;
            }
            let drop_front = if let Some(pending) = inner.pending_texts.front_mut() {
                if pending.id != pending_id {
                    return;
                }
                if accepted {
                    true
                } else {
                    let first_try = *pending.first_write_try.get_or_insert(now);
                    pending.attempts = pending.attempts.saturating_add(1);
                    now.saturating_duration_since(first_try) >= PENDING_TEXT_TIMEOUT
                }
            } else {
                return;
            };
            if drop_front {
                inner.pending_texts.pop_front();
                let still_running = inner
                    .dictation
                    .as_mut()
                    .is_some_and(|d| d.is_active() || d.view().phase != Phase::Hidden);
                if inner.pending_texts.is_empty()
                    && !still_running
                    && matches!(inner.fade, FadeState::Hidden)
                {
                    inner.owner = None;
                }
            }
            Self::update_desired_monitor_locked(&mut inner)
        };
        if sync_monitor {
            self.sync_session_monitor();
        }
    }

    /// End any running dictation and tear down the helper process immediately.
    /// Releases the state mutex BEFORE dropping `Dictation` (whose `Drop` joins
    /// the supervisor thread) per amendment rule 8.
    pub fn shutdown(&self) {
        let dictation = {
            let mut inner = self.lock();
            let d = inner.dictation.take();
            inner.owner = None;
            inner.composition_open = false;
            inner.pending_texts.clear();
            inner.monitor_active_gen = None;
            inner.last_focus_out_cancel_ms = None;
            Self::hide_immediately(&mut inner);
            d
        };
        self.sync_session_monitor();
        if let Some(mut d) = dictation {
            d.cancel();
            drop(d);
        }
    }

    fn enqueue_pending(inner: &mut VoiceInner, text: String, now: Instant) {
        if text.is_empty() {
            return;
        }
        let id = inner.next_pending_id;
        inner.next_pending_id = inner.next_pending_id.saturating_add(1);
        inner.pending_texts.push_back(PendingText {
            id,
            text,
            arrived_at: now,
            first_write_try: None,
            attempts: 0,
        });
    }

    /// Pull any finished text out of `Dictation` into `pending_texts`.
    /// `keytao_voice` itself delivers already-recognized words when a dictation
    /// ends with an error (Amendment Rule 9).
    fn harvest_finished_text(inner: &mut VoiceInner, now: Instant) {
        let mut texts = Vec::new();
        if let Some(d) = inner.dictation.as_mut() {
            let _ = d.view();
            while let Some(text) = d.take_text() {
                if !text.is_empty() {
                    texts.push(text);
                }
            }
        }
        for text in texts {
            Self::enqueue_pending(inner, text, now);
        }
    }

    fn cancel_locked(inner: &mut VoiceInner, immediate_hide: bool) {
        if let Some(d) = inner.dictation.as_mut() {
            d.cancel();
            let _ = d.take_text();
        }
        inner.pending_texts.clear();
        inner.owner = None;
        inner.composition_open = false;
        if immediate_hide {
            Self::hide_immediately(inner);
        }
    }

    fn hide_immediately(inner: &mut VoiceInner) {
        inner.fade = FadeState::Hidden;
        inner.last_visible = None;
        inner.shown_since = None;
        inner.level_meter = LevelMeter::default();
    }

    fn begin_fade_out_or_hide(inner: &mut VoiceInner, now: Instant, immediate: bool) {
        if immediate || inner.reduce_motion || inner.last_visible.is_none() {
            Self::hide_immediately(inner);
            return;
        }
        match inner.fade {
            FadeState::Hidden => {
                inner.last_visible = None;
                inner.shown_since = None;
            }
            FadeState::FadingOut { .. } => {}
            FadeState::FadingIn { .. } | FadeState::Shown => {
                inner.fade = FadeState::FadingOut { started: now };
            }
        }
    }

    fn tick_locked(
        inner: &mut VoiceInner,
        field: FieldId,
        composition_open: bool,
        now: Instant,
    ) -> VoiceTick {
        if inner.owner != Some(field) {
            return VoiceTick::idle();
        }
        inner.composition_open = composition_open;

        if inner.dictation.is_none() {
            Self::hide_immediately(inner);
            inner.owner = None;
            inner.pending_texts.clear();
            return VoiceTick::idle();
        }

        Self::harvest_finished_text(inner, now);

        let (view, is_active) = {
            let d = inner.dictation.as_mut().unwrap();
            (d.view(), d.is_active())
        };

        // Decide the next commit step (amendment rule 1: two separate steps).
        let mut commit = None;
        let mut drop_expired = false;
        if let Some(pending) = inner.pending_texts.front_mut() {
            if composition_open {
                if now.saturating_duration_since(pending.arrived_at) >= PENDING_TEXT_TIMEOUT {
                    commit = Some(VoiceCommitAction::CommitComposition { id: pending.id });
                }
            } else {
                let first_try = *pending.first_write_try.get_or_insert(now);
                let retry_expired = pending.attempts > 0
                    && now.saturating_duration_since(first_try) >= PENDING_TEXT_TIMEOUT;
                if retry_expired {
                    drop_expired = true;
                } else {
                    commit = Some(VoiceCommitAction::WriteText {
                        id: pending.id,
                        text: pending.text.clone(),
                    });
                }
            }
        }
        if drop_expired {
            inner.pending_texts.pop_front();
        }

        let target_visible = view.phase != Phase::Hidden && !composition_open;
        let resolved_text = if view.phase == Phase::NoModel && view.text.is_empty() {
            inner
                .selected_engine
                .map(SelectedVoiceEngine::missing_model_text)
                .unwrap_or_default()
                .to_owned()
        } else {
            view.text.clone()
        };
        let reduce_motion = inner.reduce_motion;
        if target_visible {
            let level = if view.phase == Phase::Listening {
                inner.level_meter.step(view.level, now)
            } else {
                inner.level_meter = LevelMeter::default();
                0.0
            };
            let content = VisibleContent {
                dictation: view.dictation,
                phase: phase_to_bar_phase(view.phase),
                text: resolved_text.clone(),
                level,
            };
            inner.last_visible = Some(content);
            if inner.shown_since.is_none() {
                inner.shown_since = Some(now);
            }
            match inner.fade {
                FadeState::Hidden | FadeState::FadingOut { .. } => {
                    inner.fade = if reduce_motion {
                        FadeState::Shown
                    } else {
                        FadeState::FadingIn { started: now }
                    };
                }
                FadeState::FadingIn { .. } | FadeState::Shown => {}
            }
        } else {
            // Opening a composition hides the bar immediately so the candidate
            // panel has the place without overlap; natural end / Esc fades out.
            Self::begin_fade_out_or_hide(inner, now, composition_open);
        }

        let mut fade_animating = false;
        let bar = match inner.fade {
            FadeState::Hidden => None,
            FadeState::Shown => inner.last_visible.as_ref().map(|content| VoiceBarFrame {
                dictation: content.dictation,
                phase: content.phase,
                text: content.text.clone(),
                level: content.level,
                anim_time: inner
                    .shown_since
                    .map_or(Duration::ZERO, |s| now.saturating_duration_since(s)),
                opacity: 1.0,
                offset_y: 0.0,
                reduce_motion,
            }),
            FadeState::FadingIn { started } => {
                let (opacity, offset_y, next) =
                    fade_state(now.saturating_duration_since(started), true, reduce_motion);
                if next.is_none() {
                    inner.fade = FadeState::Shown;
                } else {
                    fade_animating = true;
                }
                inner.last_visible.as_ref().map(|content| VoiceBarFrame {
                    dictation: content.dictation,
                    phase: content.phase,
                    text: content.text.clone(),
                    level: content.level,
                    anim_time: inner
                        .shown_since
                        .map_or(Duration::ZERO, |s| now.saturating_duration_since(s)),
                    opacity,
                    offset_y,
                    reduce_motion,
                })
            }
            FadeState::FadingOut { started } => {
                let (opacity, offset_y, next) =
                    fade_state(now.saturating_duration_since(started), false, reduce_motion);
                if next.is_none() || opacity <= 0.001 {
                    Self::hide_immediately(inner);
                    None
                } else {
                    fade_animating = true;
                    inner.last_visible.as_ref().map(|content| VoiceBarFrame {
                        dictation: content.dictation,
                        phase: content.phase,
                        text: content.text.clone(),
                        level: content.level,
                        anim_time: inner
                            .shown_since
                            .map_or(Duration::ZERO, |s| now.saturating_duration_since(s)),
                        opacity,
                        offset_y,
                        reduce_motion,
                    })
                }
            }
        };

        let auxiliary_text = if target_visible {
            auxiliary_text(view.phase, &resolved_text)
        } else {
            None
        };

        let bar_animating = target_visible
            && matches!(
                view.phase,
                Phase::Starting | Phase::Listening | Phase::Converting
            )
            && !reduce_motion;
        let (next_poll, dictation) = if fade_animating || bar_animating {
            (Some(POLL_ANIM_INTERVAL), view.dictation)
        } else if is_active || view.phase != Phase::Hidden || !inner.pending_texts.is_empty() {
            (Some(POLL_VIEW_INTERVAL), view.dictation)
        } else {
            inner.owner = None;
            (None, 0)
        };

        VoiceTick {
            dictation,
            bar,
            auxiliary_text,
            commit,
            next_poll,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    };

    const FIELD_A: FieldId = FieldId::X11 {
        client_win: 100,
        focus_win: 101,
        im_id: 1,
        ic_id: 1,
        seq: 1,
    };
    const FIELD_B: FieldId = FieldId::X11 {
        client_win: 200,
        focus_win: 201,
        im_id: 1,
        ic_id: 2,
        seq: 2,
    };

    fn fake_helper_script(body: &str) -> (PathBuf, PathBuf) {
        static COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
        let seq = COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "keytao-linux-voice-test-{}-{seq}",
            std::process::id(),
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let script = dir.join("fake-helper.py");
        std::fs::write(&script, body).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mut perms = std::fs::metadata(&script).unwrap().permissions();
            perms.set_mode(0o755);
            std::fs::set_permissions(&script, perms).unwrap();
        }
        (dir, script)
    }

    fn helper_spec(script: &Path) -> HelperSpec {
        HelperSpec {
            program: PathBuf::from("/usr/bin/env"),
            args: vec!["python3".into(), "-u".into(), script.display().to_string()],
            mic: true,
        }
    }

    fn python_helper_common() -> &'static str {
        r#"import json, struct, sys, time
FRAME_START, FRAME_AUDIO, FRAME_FINISH, FRAME_CANCEL = 0x01, 0x02, 0x03, 0x04
FRAME_READY, FRAME_UPDATE, FRAME_CONVERTING, FRAME_DONE, FRAME_ERROR = 0x11, 0x12, 0x13, 0x14, 0x15
def read_frame():
    hdr = sys.stdin.buffer.read(5)
    if len(hdr) < 5:
        return None
    kind, length = struct.unpack('<BI', hdr)
    payload = sys.stdin.buffer.read(length)
    if len(payload) < length:
        return None
    return kind, json.loads(payload.decode('utf-8')) if kind != FRAME_AUDIO else payload
def send_frame(kind, obj):
    data = json.dumps(obj, ensure_ascii=False).encode('utf-8')
    sys.stdout.buffer.write(struct.pack('<BI', kind, len(data)) + data)
    sys.stdout.buffer.flush()
"#
    }

    fn wait_tick<F>(voice: &DaemonVoice, field: FieldId, comp: bool, mut pred: F) -> VoiceTick
    where
        F: FnMut(&VoiceTick) -> bool,
    {
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            let tick = voice.tick(field, comp);
            if pred(&tick) {
                return tick;
            }
            assert!(Instant::now() < deadline, "timed out waiting for voice tick: {tick:?}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    #[test]
    fn resolve_helper_follows_symlinks_and_requires_executable_sibling() {
        let base = std::env::temp_dir().join(format!(
            "keytao-resolve-helper-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let lib_dir = base.join("usr/lib/KeyTao");
        let bin_dir = base.join("usr/bin");
        std::fs::create_dir_all(&lib_dir).unwrap();
        std::fs::create_dir_all(&bin_dir).unwrap();

        let daemon = lib_dir.join("keytao-ime");
        std::fs::write(&daemon, "#!/bin/sh\n").unwrap();
        let symlink = bin_dir.join("keytao-ime");
        #[cfg(unix)]
        std::os::unix::fs::symlink("../lib/KeyTao/keytao-ime", &symlink).unwrap();

        // Missing helper returns None.
        assert_eq!(resolve_helper_path(&symlink), None);

        // Non-executable helper returns None.
        let helper = lib_dir.join("keytao-voice");
        std::fs::write(&helper, "#!/bin/sh\n").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o644)).unwrap();
        }
        assert_eq!(resolve_helper_path(&symlink), None);

        // Executable helper resolves to canonical absolute path.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        let found = resolve_helper_path(&symlink).expect("helper should resolve");
        assert!(found.is_absolute());
        assert_eq!(found, std::fs::canonicalize(&helper).unwrap());

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn gnome_and_kimpanel_auxiliary_text_matches_contract() {
        assert_eq!(auxiliary_text(Phase::Hidden, ""), None);
        assert_eq!(auxiliary_text(Phase::Listening, "").as_deref(), Some("🎤 …"));
        assert_eq!(
            auxiliary_text(Phase::Listening, "   ").as_deref(),
            Some("🎤 …")
        );
        assert_eq!(
            auxiliary_text(Phase::Listening, "明天三点").as_deref(),
            Some("🎤 明天三点")
        );
        assert_eq!(
            auxiliary_text(Phase::Converting, "明天三点").as_deref(),
            Some("🎤 明天三点")
        );
        assert_eq!(
            auxiliary_text(Phase::NoPermission, "").as_deref(),
            Some("🎤 没有麦克风权限")
        );
        assert_eq!(
            auxiliary_text(Phase::NoModel, "").as_deref(),
            Some("🎤 还没有语音模型")
        );
        assert_eq!(
            auxiliary_text(Phase::NoMicrophone, "").as_deref(),
            Some("🎤 没有找到麦克风")
        );
        assert_eq!(
            auxiliary_text(Phase::Failed, "").as_deref(),
            Some("🎤 没有识别成功")
        );
    }

    #[test]
    fn linux_layout_omits_no_permission_button_and_keeps_download_button() {
        let theme = keytao_theme::ResolvedImeTheme::default();
        let measure = |text: &str, px: f32, _: FontWeight| Size {
            width: text.chars().count() as f32 * px * 0.9,
            height: px * 1.2,
        };
        let no_perm = layout_linux_voice_bar(
            &VoiceBarInput {
                theme: &theme,
                scale: 2.0,
                phase: VoiceBarPhase::NoPermission,
                text: "",
                level: 0.0,
                time: Duration::ZERO,
                reduce_motion: false,
            },
            measure,
        )
        .unwrap();
        assert!(
            layout_button_rects(&no_perm).is_empty(),
            "Linux must omit the [去开启] button"
        );
        assert!(no_perm.items.iter().any(|i| matches!(
            i,
            VoiceBarItem::Text { text, .. } if text == "没有麦克风权限"
        )));

        let no_model = layout_linux_voice_bar(
            &VoiceBarInput {
                theme: &theme,
                scale: 2.0,
                phase: VoiceBarPhase::NoModel,
                text: "",
                level: 0.0,
                time: Duration::ZERO,
                reduce_motion: false,
            },
            measure,
        )
        .unwrap();
        assert_eq!(layout_button_rects(&no_model).len(), 1);
        assert_eq!(
            button_action_command(VoiceBarButtonAction::OpenModelDownload),
            Some(("keytao-app", "keytao://ime/voice"))
        );
        assert_eq!(
            button_action_command(VoiceBarButtonAction::OpenMicrophoneSettings),
            None
        );
    }

    #[test]
    fn helper_missing_means_voice_does_not_exist_and_starts_nothing() {
        let voice = DaemonVoice::with_resolvers(|| None, || None, || false);
        assert!(!voice.is_available());
        assert!(!voice.has_dictation_instance());
        assert_eq!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::HelperMissing
        );
        assert!(!voice.has_dictation_instance());
        assert_eq!(voice.tick(FIELD_A, false), VoiceTick::idle());
    }

    #[test]
    fn password_field_and_disabled_daemon_ignore_shortcut() {
        let (dir, script) = fake_helper_script(&format!(
            "{}while True:\n    f = read_frame()\n    if not f: break\n",
            python_helper_common()
        ));
        let script_clone = script.clone();
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&script_clone)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || true,
        );
        assert_eq!(
            voice.on_voice_toggle(FIELD_A, false, true),
            ToggleOutcome::Ignored
        );
        assert_eq!(
            voice.on_voice_toggle(FIELD_A, true, false),
            ToggleOutcome::Ignored
        );
        assert!(!voice.has_dictation_instance());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn no_model_shows_error_and_dismisses_on_next_key_without_swallowing_esc() {
        let (dir, script) = fake_helper_script(&format!(
            "{}while True:\n    f = read_frame()\n    if not f: break\n",
            python_helper_common()
        ));
        let script_clone = script.clone();
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&script_clone)),
            || None,
            || true,
        );
        let ToggleOutcome::Handled(tick) = voice.on_voice_toggle(FIELD_A, true, true) else {
            panic!("expected Handled");
        };
        assert_eq!(tick.bar.as_ref().map(|b| b.phase), Some(VoiceBarPhase::NoModel));
        assert_eq!(tick.auxiliary_text.as_deref(), Some("🎤 还没有语音模型"));
        assert_eq!(tick.next_poll, Some(POLL_VIEW_INTERVAL));

        // Esc during error dismisses error and is NOT swallowed (untouched).
        assert_eq!(
            voice.on_key_press(FIELD_A, XK_ESCAPE, 0, false, false),
            KeyIntercept::DismissedError
        );
        let after = voice.tick(FIELD_A, false);
        assert_eq!(after, VoiceTick::idle());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn start_text_end_writes_once_and_toggle_again_works() {
        let body = format!(
            r#"{}while True:
    f = read_frame()
    if not f: break
    kind, msg = f
    if kind == FRAME_START:
        did = msg['id']
        send_frame(FRAME_READY, {{'id': did}})
        send_frame(FRAME_UPDATE, {{'id': did, 'fixed': '你好', 'open': '世界', 'level': 0.6, 'heard': True}})
    elif kind == FRAME_FINISH:
        did = msg['id']
        send_frame(FRAME_CONVERTING, {{'id': did, 'text': '你好世界'}})
        send_frame(FRAME_DONE, {{'id': did, 'text': f'第{{did}}次识别。'}})
    elif kind == FRAME_CANCEL:
        pass
"#,
            python_helper_common()
        );
        let (dir, script) = fake_helper_script(&body);
        let script_clone = script.clone();
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&script_clone)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || true,
        );
        // Nothing exists before first use.
        assert!(!voice.has_dictation_instance());

        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        let listening = wait_tick(&voice, FIELD_A, false, |t| {
            t.bar
                .as_ref()
                .is_some_and(|b| b.phase == VoiceBarPhase::Listening && b.text == "你好世界")
        });
        assert_eq!(listening.auxiliary_text.as_deref(), Some("🎤 你好世界"));
        assert_eq!(listening.commit, None);

        // Second toggle finishes dictation.
        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        let done = wait_tick(&voice, FIELD_A, false, |t| t.commit.is_some());
        let Some(VoiceCommitAction::WriteText { id, text }) = done.commit.clone() else {
            panic!("expected WriteText, got {:?}", done.commit);
        };
        assert_eq!(text, "第1次识别。");
        voice.report_commit_result(FIELD_A, id, true);

        // Must never write twice and timer must stop once hidden.
        let idle = voice.tick(FIELD_A, false);
        assert_eq!(idle.commit, None);
        assert_eq!(idle.next_poll, None);

        // Toggle again starts dictation #2 cleanly.
        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        wait_tick(&voice, FIELD_A, false, |t| {
            t.bar
                .as_ref()
                .is_some_and(|b| b.phase == VoiceBarPhase::Listening)
        });
        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        let done2 = wait_tick(&voice, FIELD_A, false, |t| t.commit.is_some());
        let Some(VoiceCommitAction::WriteText { id: id2, text: text2 }) = done2.commit else {
            panic!("expected WriteText");
        };
        assert_eq!(text2, "第2次识别。");
        voice.report_commit_result(FIELD_A, id2, true);
        assert_eq!(voice.tick(FIELD_A, false).next_poll, None);

        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn esc_cancels_and_swallows_during_listening_and_converting_only() {
        let body = format!(
            r#"{}while True:
    f = read_frame()
    if not f: break
    kind, msg = f
    if kind == FRAME_START:
        did = msg['id']
        send_frame(FRAME_READY, {{'id': did}})
        send_frame(FRAME_UPDATE, {{'id': did, 'fixed': '测试', 'open': '', 'level': 0.4, 'heard': True}})
    elif kind == FRAME_FINISH:
        did = msg['id']
        send_frame(FRAME_CONVERTING, {{'id': did, 'text': '测试'}})
    elif kind == FRAME_CANCEL:
        pass
"#,
            python_helper_common()
        );
        let (dir, script) = fake_helper_script(&body);
        let script_clone = script.clone();
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&script_clone)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || true,
        );

        // Idle: Esc is untouched.
        assert_eq!(
            voice.on_key_press(FIELD_A, XK_ESCAPE, 0, false, false),
            KeyIntercept::PassThrough
        );

        // Listening: Esc cancels and is swallowed.
        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        wait_tick(&voice, FIELD_A, false, |t| {
            t.bar
                .as_ref()
                .is_some_and(|b| b.phase == VoiceBarPhase::Listening)
        });
        assert_eq!(
            voice.on_key_press(FIELD_A, XK_ESCAPE, 0, false, false),
            KeyIntercept::CancelAndSwallow
        );
        assert_eq!(voice.tick(FIELD_A, false), VoiceTick::idle());

        // Converting: Esc cancels and is swallowed.
        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        wait_tick(&voice, FIELD_A, false, |t| {
            t.bar
                .as_ref()
                .is_some_and(|b| b.phase == VoiceBarPhase::Listening)
        });
        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        wait_tick(&voice, FIELD_A, false, |t| {
            t.bar
                .as_ref()
                .is_some_and(|b| b.phase == VoiceBarPhase::Converting)
        });
        assert_eq!(
            voice.on_key_press(FIELD_A, XK_ESCAPE, 0, false, false),
            KeyIntercept::CancelAndSwallow
        );
        assert_eq!(voice.tick(FIELD_A, false), VoiceTick::idle());

        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn focus_change_and_sensitive_field_cancel_and_write_nothing() {
        let body = format!(
            r#"{}while True:
    f = read_frame()
    if not f: break
    kind, msg = f
    if kind == FRAME_START:
        did = msg['id']
        send_frame(FRAME_READY, {{'id': did}})
        send_frame(FRAME_UPDATE, {{'id': did, 'fixed': '机密', 'open': '', 'level': 0.5, 'heard': True}})
    elif kind == FRAME_CANCEL:
        pass
"#,
            python_helper_common()
        );
        let (dir, script) = fake_helper_script(&body);
        let script_clone = script.clone();
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&script_clone)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || true,
        );

        // Focus into another field cancels.
        voice.on_voice_toggle(FIELD_A, true, true);
        wait_tick(&voice, FIELD_A, false, |t| t.bar.is_some());
        assert!(voice.on_focus_in(FIELD_B));
        assert_eq!(voice.tick(FIELD_A, false), VoiceTick::idle());
        assert_eq!(voice.tick(FIELD_B, false), VoiceTick::idle());

        // Sensitive field cancels.
        voice.on_voice_toggle(FIELD_A, true, true);
        wait_tick(&voice, FIELD_A, false, |t| t.bar.is_some());
        assert!(voice.end_field(FIELD_A, FieldEnd::Other));
        assert_eq!(voice.tick(FIELD_A, false), VoiceTick::idle());

        // Daemon disabled cancels.
        voice.on_voice_toggle(FIELD_A, true, true);
        wait_tick(&voice, FIELD_A, false, |t| t.bar.is_some());
        assert!(voice.on_daemon_disabled());
        assert_eq!(voice.tick(FIELD_A, false), VoiceTick::idle());

        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn composition_while_listening_hides_bar_waits_and_forces_after_10s() {
        let body = format!(
            r#"{}while True:
    f = read_frame()
    if not f: break
    kind, msg = f
    if kind == FRAME_START:
        did = msg['id']
        send_frame(FRAME_READY, {{'id': did}})
        send_frame(FRAME_UPDATE, {{'id': did, 'fixed': '等待', 'open': '', 'level': 0.5, 'heard': True}})
        time.sleep(0.08)
        send_frame(FRAME_DONE, {{'id': did, 'text': '等待写入'}})
"#,
            python_helper_common()
        );
        let (dir, script) = fake_helper_script(&body);
        let script_clone = script.clone();
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&script_clone)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || true,
        );

        // Case 1: composition opens while listening, closes before 10 s -> writes cleanly.
        voice.on_voice_toggle(FIELD_A, true, true);
        wait_tick(&voice, FIELD_A, false, |t| t.bar.is_some());
        // Composition opens: bar & aux hidden immediately.
        let hidden = voice.tick(FIELD_A, true);
        assert_eq!(hidden.bar, None);
        assert_eq!(hidden.auxiliary_text, None);
        // Wait for helper Done while composition stays open: commit must wait!
        std::thread::sleep(Duration::from_millis(200));
        let waiting = voice.tick(FIELD_A, true);
        assert_eq!(waiting.bar, None);
        assert_eq!(waiting.commit, None);
        assert!(waiting.next_poll.is_some());
        // Composition ends -> text released immediately.
        let ready = voice.tick(FIELD_A, false);
        let Some(VoiceCommitAction::WriteText { id, text }) = ready.commit else {
            panic!("text should release when composition ends: {:?}", ready.commit);
        };
        assert_eq!(text, "等待写入");
        voice.report_commit_result(FIELD_A, id, true);

        // Case 2: composition stays open past 10 s -> TWO separate steps (amendment rule 1):
        // step 1a: CommitComposition alone (voice text untouched);
        // step 1b: once composition closes, WriteText delivers the voice text.
        voice.on_voice_toggle(FIELD_A, true, true);
        wait_tick(&voice, FIELD_A, false, |t| t.bar.is_some());
        std::thread::sleep(Duration::from_millis(200));
        let t0 = Instant::now();
        let waiting2 = voice.tick_at(FIELD_A, true, t0);
        assert_eq!(waiting2.commit, None);
        let step1a = voice.tick_at(FIELD_A, true, t0 + PENDING_TEXT_TIMEOUT);
        assert!(
            matches!(step1a.commit, Some(VoiceCommitAction::CommitComposition { .. })),
            "step 1a must commit composition alone: {:?}",
            step1a.commit
        );
        // Step 1b: composition is now closed -> WriteText delivers voice text.
        let step1b = voice.tick_at(
            FIELD_A,
            false,
            t0 + PENDING_TEXT_TIMEOUT + Duration::from_millis(10),
        );
        let Some(VoiceCommitAction::WriteText { id: id2, text: text2 }) = step1b.commit else {
            panic!("step 1b must write voice text after composition closes: {:?}", step1b.commit);
        };
        assert_eq!(text2, "等待写入");
        voice.report_commit_result_at(
            FIELD_A,
            id2,
            true,
            t0 + PENDING_TEXT_TIMEOUT + Duration::from_millis(10),
        );

        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn refused_commit_retries_until_10s_then_drops() {
        let body = format!(
            r#"{}while True:
    f = read_frame()
    if not f: break
    kind, msg = f
    if kind == FRAME_START:
        did = msg['id']
        send_frame(FRAME_READY, {{'id': did}})
        send_frame(FRAME_DONE, {{'id': did, 'text': '重试文本'}})
"#,
            python_helper_common()
        );
        let (dir, script) = fake_helper_script(&body);
        let script_clone = script.clone();
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&script_clone)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || true,
        );

        voice.on_voice_toggle(FIELD_A, true, true);
        let first = wait_tick(&voice, FIELD_A, false, |t| t.commit.is_some());
        let Some(VoiceCommitAction::WriteText { id: c1_id, .. }) = first.commit else {
            panic!("expected WriteText");
        };
        let t0 = Instant::now();
        voice.report_commit_result_at(FIELD_A, c1_id, false, t0);

        // Still retried at +5 s.
        let retry = voice.tick_at(FIELD_A, false, t0 + Duration::from_secs(5));
        assert!(matches!(
            retry.commit,
            Some(VoiceCommitAction::WriteText { ref text, .. }) if text == "重试文本"
        ));
        voice.report_commit_result_at(FIELD_A, c1_id, false, t0 + Duration::from_secs(5));

        // Refused past 10 s -> dropped.
        voice.report_commit_result_at(FIELD_A, c1_id, false, t0 + Duration::from_secs(11));
        let after = voice.tick_at(FIELD_A, false, t0 + Duration::from_secs(11));
        assert_eq!(after.commit, None);
        assert_eq!(after.next_poll, None);

        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn helper_dies_and_sends_nonsense_result_in_failed_phase() {
        let body_crash = format!(
            r#"{}f = read_frame()
if f:
    send_frame(FRAME_READY, {{'id': f[1]['id']}})
    sys.exit(1)
"#,
            python_helper_common()
        );
        let (dir1, script1) = fake_helper_script(&body_crash);
        let s1 = script1.clone();
        let voice1 = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&s1)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || true,
        );
        voice1.on_voice_toggle(FIELD_A, true, true);
        let failed = wait_tick(&voice1, FIELD_A, false, |t| {
            t.bar
                .as_ref()
                .is_some_and(|b| b.phase == VoiceBarPhase::Failed)
        });
        assert_eq!(failed.auxiliary_text.as_deref(), Some("🎤 没有识别成功"));
        voice1.shutdown();
        let _ = std::fs::remove_dir_all(&dir1);

        let body_garbage = format!(
            r#"{}f = read_frame()
if f:
    sys.stdout.buffer.write(b'\x99\xff\xff\x00\x00not-json')
    sys.stdout.buffer.flush()
    time.sleep(1)
"#,
            python_helper_common()
        );
        let (dir2, script2) = fake_helper_script(&body_garbage);
        let s2 = script2.clone();
        let voice2 = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&s2)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || true,
        );
        voice2.on_voice_toggle(FIELD_A, true, true);
        wait_tick(&voice2, FIELD_A, false, |t| {
            t.bar
                .as_ref()
                .is_some_and(|b| b.phase == VoiceBarPhase::Failed)
        });
        voice2.shutdown();
        let _ = std::fs::remove_dir_all(&dir2);
    }

    #[test]
    fn fade_in_out_and_reduce_motion_cadence() {
        let body = format!(
            r#"{}while True:
    f = read_frame()
    if not f: break
    kind, msg = f
    if kind == FRAME_START:
        did = msg['id']
        send_frame(FRAME_READY, {{'id': did}})
    elif kind == FRAME_CANCEL:
        pass
"#,
            python_helper_common()
        );
        let (dir, script) = fake_helper_script(&body);
        let reduce = Arc::new(AtomicBool::new(false));
        let s1 = script.clone();
        let r1 = reduce.clone();
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&s1)),
            || Some(PathBuf::from("/fake/model.gguf")),
            move || r1.load(Ordering::Relaxed),
        );

        voice.on_voice_toggle(FIELD_A, true, true);
        let listening = wait_tick(&voice, FIELD_A, false, |t| t.bar.is_some());
        assert_eq!(listening.next_poll, Some(POLL_ANIM_INTERVAL));

        // Esc starts 140 ms fade-out when reduce_motion is false.
        let t_cancel = Instant::now();
        assert_eq!(
            voice.on_key_press_at(FIELD_A, XK_ESCAPE, 0, false, false, t_cancel),
            KeyIntercept::CancelAndSwallow
        );
        let mid = voice.tick_at(FIELD_A, false, t_cancel + Duration::from_millis(70));
        let bar = mid.bar.expect("should still be fading out at 70 ms");
        assert!(bar.opacity > 0.2 && bar.opacity < 0.8);
        assert_eq!(mid.next_poll, Some(POLL_ANIM_INTERVAL));
        let done = voice.tick_at(FIELD_A, false, t_cancel + Duration::from_millis(160));
        assert_eq!(done, VoiceTick::idle());

        // With reduce_motion = true: instant show/hide and 80 ms poll cadence.
        reduce.store(true, Ordering::Relaxed);
        voice.on_voice_toggle(FIELD_A, true, true);
        let listening_rm = wait_tick(&voice, FIELD_A, false, |t| t.bar.is_some());
        assert_eq!(listening_rm.bar.as_ref().unwrap().opacity, 1.0);
        assert_eq!(listening_rm.next_poll, Some(POLL_VIEW_INTERVAL));

        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn parse_reduced_motion_configs() {
        assert!(parse_gtk_animations_disabled(
            "[Settings]\ngtk-enable-animations=false\n"
        ));
        assert!(parse_gtk_animations_disabled("gtk-enable-animations = 0"));
        assert!(!parse_gtk_animations_disabled("gtk-enable-animations=true"));
        assert!(parse_kde_animations_disabled(
            "[KDE]\nAnimationDurationFactor=0\n"
        ));
        assert!(!parse_kde_animations_disabled("AnimationDurationFactor=1"));
    }

    #[test]
    fn amend_rule5_shift_esc_does_not_cancel_dictation() {
        let body = format!(
            r#"{}while True:
    f = read_frame()
    if not f: break
    kind, msg = f
    if kind == FRAME_START:
        did = msg['id']
        send_frame(FRAME_READY, {{'id': did}})
    elif kind == FRAME_CANCEL:
        pass
"#,
            python_helper_common()
        );
        let (dir, script) = fake_helper_script(&body);
        let s = script.clone();
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&s)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || true,
        );
        voice.on_voice_toggle(FIELD_A, true, true);
        wait_tick(&voice, FIELD_A, false, |t| {
            t.bar
                .as_ref()
                .is_some_and(|b| b.phase == VoiceBarPhase::Listening)
        });
        assert_eq!(
            voice.on_key_press(FIELD_A, XK_ESCAPE, 1 << 0, false, false),
            KeyIntercept::PassThrough
        );
        assert!(voice.is_active_for(FIELD_A));
        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn amend_rule6_unfetched_finished_text_survives_new_shortcut() {
        let body = format!(
            r#"{}while True:
    f = read_frame()
    if not f: break
    kind, msg = f
    if kind == FRAME_START:
        did = msg['id']
        send_frame(FRAME_READY, {{'id': did}})
        if did == 1:
            send_frame(FRAME_DONE, {{'id': did, 'text': '先写完这句'}})
"#,
            python_helper_common()
        );
        let (dir, script) = fake_helper_script(&body);
        let s = script.clone();
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&s)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || true,
        );
        voice.on_voice_toggle(FIELD_A, true, true);
        std::thread::sleep(Duration::from_millis(250));
        let ToggleOutcome::Handled(tick) = voice.on_voice_toggle(FIELD_A, true, true) else {
            panic!("expected Handled");
        };
        assert!(
            matches!(
                tick.commit,
                Some(VoiceCommitAction::WriteText { ref text, .. }) if text == "先写完这句"
            ),
            "unfetched finished text must survive a new shortcut and be written first: {:?}",
            tick.commit
        );
        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn amend_rule1_retry_timeout_starts_at_first_write_try_not_arrival() {
        let body = format!(
            r#"{}while True:
    f = read_frame()
    if not f: break
    kind, msg = f
    if kind == FRAME_START:
        did = msg['id']
        send_frame(FRAME_READY, {{'id': did}})
        send_frame(FRAME_DONE, {{'id': did, 'text': '延迟重试'}})
"#,
            python_helper_common()
        );
        let (dir, script) = fake_helper_script(&body);
        let s = script.clone();
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&s)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || true,
        );
        voice.on_voice_toggle(FIELD_A, true, true);
        std::thread::sleep(Duration::from_millis(200));
        let t0 = Instant::now();
        assert_eq!(voice.tick_at(FIELD_A, true, t0).commit, None);
        let step1a = voice.tick_at(FIELD_A, true, t0 + PENDING_TEXT_TIMEOUT);
        assert!(matches!(
            step1a.commit,
            Some(VoiceCommitAction::CommitComposition { .. })
        ));
        let t_write = t0 + PENDING_TEXT_TIMEOUT + Duration::from_millis(50);
        let first_write = voice.tick_at(FIELD_A, false, t_write);
        let Some(VoiceCommitAction::WriteText { id, .. }) = first_write.commit else {
            panic!("write should be attempted once composition closes");
        };
        // Refusing at t_write must NOT drop it immediately even though t_write - t0 > 10s.
        voice.report_commit_result_at(FIELD_A, id, false, t_write);
        let still_there = voice.tick_at(FIELD_A, false, t_write + Duration::from_secs(5));
        assert!(
            matches!(still_there.commit, Some(VoiceCommitAction::WriteText { .. })),
            "10 s retry budget must start at first write try, not text arrival"
        );
        // Past 10 s since t_write, refusal drops only the voice text.
        voice.report_commit_result_at(
            FIELD_A,
            id,
            false,
            t_write + PENDING_TEXT_TIMEOUT + Duration::from_millis(10),
        );
        assert_eq!(
            voice
                .tick_at(
                    FIELD_A,
                    false,
                    t_write + PENDING_TEXT_TIMEOUT + Duration::from_millis(10)
                )
                .commit,
            None
        );
        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn amend_rule7_stale_dictation_callback_does_nothing() {
        let (dir, script) = fake_helper_script(&format!(
            "{}while True:\n    f = read_frame()\n    if not f: break\n",
            python_helper_common()
        ));
        let s = script.clone();
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&s)),
            || None,
            || true,
        );
        let ToggleOutcome::Handled(tick1) = voice.on_voice_toggle(FIELD_A, true, true) else {
            panic!("expected Handled");
        };
        let d1 = tick1.bar.as_ref().unwrap().dictation;
        assert!(d1 >= 1);
        // Start a second dictation (also NoModel) with dictation id d2 > d1.
        let ToggleOutcome::Handled(tick2) = voice.on_voice_toggle(FIELD_A, true, true) else {
            panic!("expected Handled");
        };
        let d2 = tick2.bar.as_ref().unwrap().dictation;
        assert!(d2 > d1);
        // Stale dismiss callback from d1 must do nothing.
        assert!(!voice.dismiss_error(FIELD_A, d1));
        assert!(voice.is_active_for(FIELD_A));
        // Current d2 dismisses cleanly.
        assert!(voice.dismiss_error(FIELD_A, d2));
        assert_eq!(voice.tick(FIELD_A, false), VoiceTick::idle());
        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn amend_rule8_resolvers_do_not_hold_voice_lock() {
        let slot: Arc<std::sync::OnceLock<Arc<DaemonVoice>>> = Arc::new(std::sync::OnceLock::new());
        let slot_h = Arc::clone(&slot);
        let slot_m = Arc::clone(&slot);
        let slot_r = Arc::clone(&slot);
        let voice = Arc::new(DaemonVoice::with_resolvers(
            move || {
                if let Some(v) = slot_h.get() {
                    let _ = v.is_active_for(FIELD_A);
                }
                Some(HelperSpec {
                    program: PathBuf::from("/bin/false"),
                    args: Vec::new(),
                    mic: true,
                })
            },
            move || {
                if let Some(v) = slot_m.get() {
                    let _ = v.is_active_for(FIELD_A);
                }
                None
            },
            move || {
                if let Some(v) = slot_r.get() {
                    let _ = v.is_active_for(FIELD_A);
                }
                true
            },
        ));
        let _ = slot.set(Arc::clone(&voice));
        let (tx, rx) = std::sync::mpsc::channel();
        let v_thread = Arc::clone(&voice);
        std::thread::spawn(move || {
            let avail = v_thread.is_available();
            let toggle = matches!(
                v_thread.on_voice_toggle(FIELD_A, true, true),
                ToggleOutcome::Handled(_)
            );
            v_thread.shutdown();
            let _ = tx.send((avail, toggle));
        });
        assert_eq!(
            rx.recv_timeout(Duration::from_secs(2)),
            Ok((true, true)),
            "is_available / on_voice_toggle / shutdown must not hold lock across resolvers"
        );
    }

    #[test]
    fn amend_rule9_error_after_recognized_text_delivers_text_instead_of_error() {
        let body = format!(
            r#"{}while True:
    f = read_frame()
    if not f: break
    kind, msg = f
    if kind == FRAME_START:
        did = msg['id']
        send_frame(FRAME_READY, {{'id': did}})
        send_frame(FRAME_UPDATE, {{'id': did, 'fixed': '已识别的文字', 'open': '', 'level': 0.5, 'heard': True}})
        time.sleep(0.08)
        send_frame(FRAME_ERROR, {{'id': did, 'code': 'failed'}})
"#,
            python_helper_common()
        );
        let (dir, script) = fake_helper_script(&body);
        let s = script.clone();
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&s)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || true,
        );
        voice.on_voice_toggle(FIELD_A, true, true);
        wait_tick(&voice, FIELD_A, false, |t| {
            t.bar
                .as_ref()
                .is_some_and(|b| b.text == "已识别的文字")
        });
        let tick = wait_tick(&voice, FIELD_A, false, |t| {
            t.commit.is_some()
                || t.bar
                    .as_ref()
                    .is_some_and(|b| b.phase == VoiceBarPhase::Failed)
        });
        assert!(
            matches!(
                tick.commit,
                Some(VoiceCommitAction::WriteText { ref text, .. }) if text == "已识别的文字"
            ),
            "error after recognized text must deliver text, not Failed bar: {tick:?}"
        );
        assert!(
            tick.bar
                .as_ref()
                .is_none_or(|b| b.phase != VoiceBarPhase::Failed),
            "must not show error phase when recognized text was delivered"
        );
        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn end_backend_cancels_only_fields_of_that_backend() {
        let body = format!(
            r#"{}while True:
    f = read_frame()
    if not f: break
    kind, msg = f
    if kind == FRAME_START:
        did = msg['id']
        send_frame(FRAME_READY, {{'id': did}})
    elif kind == FRAME_CANCEL:
        pass
"#,
            python_helper_common()
        );
        let (dir, script) = fake_helper_script(&body);
        let s = script.clone();
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&s)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || true,
        );
        let wl = FieldId::WaylandWlroots(7);
        voice.on_voice_toggle(wl, true, true);
        wait_tick(&voice, wl, false, |t| t.bar.is_some());
        // X11 disconnect must NOT cancel a Wayland dictation.
        assert!(!voice.end_backend(BackendKind::X11));
        assert!(voice.is_active_for(wl));
        // Wayland disconnect DOES cancel it.
        assert!(voice.end_backend(BackendKind::WaylandWlroots));
        assert!(!voice.is_active_for(wl));
        assert_eq!(voice.tick(wl, false), VoiceTick::idle());
        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn session_monitor_starts_with_dictation_stops_on_finish_and_cancels_on_system_event() {
        #[derive(Default)]
        struct FakeMonitor {
            running: AtomicBool,
            last_gen: std::sync::atomic::AtomicU64,
            starts: std::sync::atomic::AtomicUsize,
            stops: std::sync::atomic::AtomicUsize,
        }
        impl SessionMonitor for FakeMonitor {
            fn start(&self, generation: u64) {
                self.last_gen.store(generation, Ordering::Release);
                if !self.running.swap(true, Ordering::AcqRel) {
                    self.starts.fetch_add(1, Ordering::AcqRel);
                }
            }
            fn stop(&self) {
                if self.running.swap(false, Ordering::AcqRel) {
                    self.stops.fetch_add(1, Ordering::AcqRel);
                }
            }
        }

        let body = format!(
            r#"{}while True:
    f = read_frame()
    if not f: break
    kind, msg = f
    if kind == FRAME_START:
        did = msg['id']
        send_frame(FRAME_READY, {{'id': did}})
    elif kind == FRAME_FINISH:
        did = msg['id']
        send_frame(FRAME_DONE, {{'id': did, 'text': '完成'}})
    elif kind == FRAME_CANCEL:
        pass
"#,
            python_helper_common()
        );
        let (dir, script) = fake_helper_script(&body);
        let s = script.clone();
        let monitor = Arc::new(FakeMonitor::default());
        let voice = DaemonVoice::with_resolvers_and_monitor(
            move || Some(helper_spec(&s)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || true,
            Some(monitor.clone()),
        );

        // Nothing started before first use.
        assert!(!monitor.running.load(Ordering::Acquire));
        assert_eq!(monitor.starts.load(Ordering::Acquire), 0);

        // Starting dictation starts the monitor with generation 1.
        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        assert!(monitor.running.load(Ordering::Acquire));
        assert_eq!(monitor.starts.load(Ordering::Acquire), 1);
        let gen1 = monitor.last_gen.load(Ordering::Acquire);
        assert_ne!(gen1, 0);

        // System sleep/lock/session event with matching generation cancels and stops the monitor.
        assert!(voice.cancel_for_system_event(gen1));
        assert!(!monitor.running.load(Ordering::Acquire));
        assert_eq!(monitor.stops.load(Ordering::Acquire), 1);
        assert!(!voice.is_active_for(FIELD_A));
        assert_eq!(voice.tick(FIELD_A, false), VoiceTick::idle());

        // Start a second dictation -> receives a fresh generation (gen2 != gen1).
        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        assert!(monitor.running.load(Ordering::Acquire));
        let gen2 = monitor.last_gen.load(Ordering::Acquire);
        assert_ne!(gen2, gen1);

        // Finding 8: a stale watcher callback carrying gen1 MUST be ignored and
        // leave the second dictation running!
        assert!(!voice.cancel_for_system_event(gen1));
        assert!(voice.is_active_for(FIELD_A));
        assert!(monitor.running.load(Ordering::Acquire));

        wait_tick(&voice, FIELD_A, false, |t| {
            t.bar
                .as_ref()
                .is_some_and(|b| b.phase == VoiceBarPhase::Listening)
        });
        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        let done = wait_tick(&voice, FIELD_A, false, |t| t.commit.is_some());
        let Some(VoiceCommitAction::WriteText { id, text }) = done.commit else {
            panic!("expected WriteText");
        };
        assert_eq!(text, "完成");
        voice.report_commit_result(FIELD_A, id, true);
        assert!(!monitor.running.load(Ordering::Acquire));
        assert_eq!(monitor.stops.load(Ordering::Acquire), 2);

        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(target_os = "linux")]
    fn write_manifest_json(
        models_root: &Path,
        id: &str,
        version: &str,
        dir: &str,
        file_name: &str,
        size: u64,
        sha256: &str,
        format: &str,
    ) {
        let json = format!(
            r#"{{"version":"{version}","dir":"{dir}","fileName":"{file_name}","size":{size},"sha256":"{sha256}","format":"{format}"}}"#
        );
        std::fs::write(
            keytao_core::speech_models::manifest_path(models_root, id).unwrap(),
            json,
        )
        .unwrap();
    }

    #[cfg(target_os = "linux")]
    fn write_test_sensevoice(models_root: &Path) -> PathBuf {
        use keytao_core::speech_models::{
            SENSEVOICE_SMALL_FILE, SENSEVOICE_SMALL_FORMAT, SENSEVOICE_SMALL_ID, version_dir,
        };
        let ver = version_dir(models_root, SENSEVOICE_SMALL_ID, "sv1").unwrap();
        std::fs::create_dir_all(&ver).unwrap();
        let file = ver.join(SENSEVOICE_SMALL_FILE);
        std::fs::write(&file, b"sv-model").unwrap();
        write_manifest_json(
            models_root,
            SENSEVOICE_SMALL_ID,
            "sv1",
            "sv1",
            SENSEVOICE_SMALL_FILE,
            8,
            &"a".repeat(64),
            SENSEVOICE_SMALL_FORMAT,
        );
        file
    }

    #[cfg(target_os = "linux")]
    fn write_test_tinyasr(models_root: &Path, include_en: bool) -> PathBuf {
        use keytao_core::speech_models::{
            TINYASR_CONFIG_FILE, TINYASR_CONFIG_FORMAT, TINYASR_ID, version_dir,
        };
        use keytao_core::tinyasr::{
            TINYASR_LID_FILE, TINYASR_LID_FORMAT, TINYASR_LID_ID, TINYASR_PACK_FORMAT,
            TINYASR_VAD_FILE, TINYASR_VAD_FORMAT, TINYASR_VAD_ID, TinyAsrConfig,
            TinyAsrConfigLanguage, ZH_SIMPLIFIED_CODE, write_config_to_path,
        };
        let mut items: Vec<(&str, &str, &str, &[u8], &str)> = vec![
            ("tinyasr-zh", "p1", "zh.tzf", b"zh-pack", TINYASR_PACK_FORMAT),
            (TINYASR_LID_ID, "l1", TINYASR_LID_FILE, b"lid", TINYASR_LID_FORMAT),
            (TINYASR_VAD_ID, "d1", TINYASR_VAD_FILE, b"vad", TINYASR_VAD_FORMAT),
        ];
        if include_en {
            items.push((
                "tinyasr-en-es-it-pt",
                "p2",
                "en-es-it-pt.tzf",
                b"en-pack",
                TINYASR_PACK_FORMAT,
            ));
        }
        let sha_b = "b".repeat(64);
        for (id, d, f, payload, fmt) in items {
            let ver = version_dir(models_root, id, d).unwrap();
            std::fs::create_dir_all(&ver).unwrap();
            std::fs::write(ver.join(f), payload).unwrap();
            write_manifest_json(models_root, id, d, d, f, payload.len() as u64, &sha_b, fmt);
        }
        let mut languages = vec![TinyAsrConfigLanguage {
            id: "zh".into(),
            code: ZH_SIMPLIFIED_CODE.into(),
            lid: "zh".into(),
            pack: "tinyasr-zh/p1/zh.tzf".into(),
        }];
        if include_en {
            languages.push(TinyAsrConfigLanguage {
                id: "en".into(),
                code: "en".into(),
                lid: "en".into(),
                pack: "tinyasr-en-es-it-pt/p2/en-es-it-pt.tzf".into(),
            });
        }
        let cfg = TinyAsrConfig {
            format: TINYASR_CONFIG_FORMAT.into(),
            languages,
            lid: format!("{TINYASR_LID_ID}/l1/{TINYASR_LID_FILE}"),
            vad: format!("{TINYASR_VAD_ID}/d1/{TINYASR_VAD_FILE}"),
        };
        let (bytes, version, sha256) = cfg.content_version().unwrap();
        let ver = version_dir(models_root, TINYASR_ID, &version).unwrap();
        std::fs::create_dir_all(&ver).unwrap();
        let cfg_path = ver.join(TINYASR_CONFIG_FILE);
        write_config_to_path(&cfg, &cfg_path).unwrap();
        write_manifest_json(
            models_root,
            TINYASR_ID,
            &version,
            &version,
            TINYASR_CONFIG_FILE,
            bytes.len() as u64,
            &sha256,
            TINYASR_CONFIG_FORMAT,
        );
        cfg_path
    }

    #[cfg(target_os = "linux")]
    fn write_voice_setting(control_root: &Path, raw: Option<&str>) {
        let p = control_root.join("keytao-ime.json");
        match raw {
            None => {
                let _ = std::fs::remove_file(&p);
            }
            Some(v) => std::fs::write(&p, format!(r#"{{"voiceEngine":"{v}"}}"#)).unwrap(),
        }
    }

    fn temp_test_dir(label: &str) -> PathBuf {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "keytao-linux-voice-{label}-{}-{now}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn linux_core_selection_matrix_covers_missing_sensevoice_tinyasr_nonsense() {
        let dir = temp_test_dir("linux-tinyasr-matrix");
        let control = dir.join("control");
        let m_none = dir.join("m-none");
        let m_sv = dir.join("m-sv");
        let m_ta = dir.join("m-ta");
        let m_both = dir.join("m-both");
        for d in [&control, &m_none, &m_sv, &m_ta, &m_both] {
            std::fs::create_dir_all(d).unwrap();
        }
        let sv_only = write_test_sensevoice(&m_sv);
        let ta_only = write_test_tinyasr(&m_ta, false);
        let sv_both = write_test_sensevoice(&m_both);
        let ta_both = write_test_tinyasr(&m_both, false);

        for (setting, exp_eng, exp_none, exp_sv, exp_ta, exp_both) in [
            (
                None,
                SelectedVoiceEngine::SenseVoice,
                None,
                Some(sv_only.clone()),
                None,
                Some(sv_both.clone()),
            ),
            (
                Some("sensevoice"),
                SelectedVoiceEngine::SenseVoice,
                None,
                Some(sv_only.clone()),
                None,
                Some(sv_both.clone()),
            ),
            (
                Some("nonsense"),
                SelectedVoiceEngine::SenseVoice,
                None,
                Some(sv_only.clone()),
                None,
                Some(sv_both.clone()),
            ),
            (
                Some("system"),
                SelectedVoiceEngine::SenseVoice,
                None,
                Some(sv_only.clone()),
                None,
                Some(sv_both.clone()),
            ),
            (
                Some("tinyasr"),
                SelectedVoiceEngine::TinyAsr,
                None,
                None,
                Some(ta_only.clone()),
                Some(ta_both.clone()),
            ),
        ] {
            write_voice_setting(&control, setting);
            assert_eq!(resolve_selected_model_in(&m_none, &control), (exp_eng, exp_none));
            assert_eq!(resolve_selected_model_in(&m_sv, &control), (exp_eng, exp_sv));
            assert_eq!(resolve_selected_model_in(&m_ta, &control), (exp_eng, exp_ta));
            assert_eq!(resolve_selected_model_in(&m_both, &control), (exp_eng, exp_both));
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn linux_layout_missing_model_switch_between_dictations_and_takeover_replacement() {
        let dir = temp_test_dir("linux-tinyasr-live");

        // 1. Linux bar layout & GNOME auxiliary text include the chosen engine name on NoModel.
        let theme = keytao_theme::ResolvedImeTheme::default();
        let layout_ta = layout_linux_voice_bar(
            &VoiceBarInput {
                theme: &theme,
                scale: 1.0,
                phase: VoiceBarPhase::NoModel,
                text: SelectedVoiceEngine::TinyAsr.missing_model_text(),
                level: 0.0,
                time: Duration::ZERO,
                reduce_motion: true,
            },
            |s, px, _| Size {
                width: s.chars().count() as f32 * (px * 0.6),
                height: px,
            },
        )
        .unwrap();
        let text_item = layout_ta.items.iter().find_map(|item| match item {
            VoiceBarItem::Text { text, clip, .. } => Some((text.clone(), *clip)),
            _ => None,
        });
        let btn_item = layout_ta.items.iter().find_map(|item| match item {
            VoiceBarItem::Button { rect, action, .. } => Some((*rect, *action)),
            _ => None,
        });
        assert_eq!(
            text_item.as_ref().map(|(t, _)| t.as_str()),
            Some("还没有 TinyASR 模型")
        );
        let (_, text_clip) = text_item.unwrap();
        let (btn_rect, btn_action) = btn_item.unwrap();
        assert_eq!(btn_action, VoiceBarButtonAction::OpenModelDownload);
        assert!(btn_rect.x >= text_clip.right());
        assert!(layout_ta.size.width <= BAR_MAX_WIDTH);
        assert_eq!(
            auxiliary_text(Phase::NoModel, "还没有 TinyASR 模型").as_deref(),
            Some("🎤 还没有 TinyASR 模型")
        );
        assert_eq!(
            auxiliary_text(Phase::NoModel, "还没有 SenseVoice 模型").as_deref(),
            Some("🎤 还没有 SenseVoice 模型")
        );
        assert_eq!(
            auxiliary_text(Phase::NoModel, "").as_deref(),
            Some("🎤 还没有语音模型")
        );

        // 2. Live DaemonVoice: missing model engine names, switch engine & TinyASR language
        //    config path between dictations without restart, and takeover text replacement.
        let log_path = dir.join("starts.log");
        let log_str = log_path.to_string_lossy().replace('\\', "\\\\");
        let body = format!(
            r#"{}log = open(r'{log_str}', 'a', buffering=1)
while True:
    f = read_frame()
    if not f: break
    kind, msg = f
    if kind == FRAME_START:
        did = msg['id']
        log.write(msg['model'] + '\n')
        send_frame(FRAME_READY, {{'id': did}})
        send_frame(FRAME_UPDATE, {{'id': did, 'fixed': '旧中文', 'open': '草稿', 'level': 0.5, 'heard': True}})
        time.sleep(0.03)
        send_frame(FRAME_UPDATE, {{'id': did, 'fixed': 'hi', 'open': '', 'level': 0.4, 'heard': True}})
    elif kind == FRAME_FINISH:
        did = msg['id']
        send_frame(FRAME_CONVERTING, {{'id': did, 'text': 'hi'}})
        send_frame(FRAME_DONE, {{'id': did, 'text': 'hello takeover'}})
    elif kind == FRAME_CANCEL:
        pass
"#,
            python_helper_common()
        );
        let (helper_dir, script) = fake_helper_script(&body);
        let script_cl = script.clone();
        let selected: Arc<Mutex<(Option<SelectedVoiceEngine>, Option<PathBuf>)>> =
            Arc::new(Mutex::new((Some(SelectedVoiceEngine::SenseVoice), None)));
        let selected_cl = Arc::clone(&selected);
        let voice = DaemonVoice::with_selected_resolvers(
            move || Some(helper_spec(&script_cl)),
            move || selected_cl.lock().unwrap().clone(),
            || true,
        );

        // Missing SenseVoice -> names SenseVoice in both bar and GNOME auxiliary text.
        let ToggleOutcome::Handled(t_sv_missing) = voice.on_voice_toggle(FIELD_A, true, true)
        else {
            panic!("expected Handled");
        };
        assert_eq!(
            t_sv_missing.bar.as_ref().map(|b| b.phase),
            Some(VoiceBarPhase::NoModel)
        );
        assert_eq!(
            t_sv_missing.bar.as_ref().map(|b| b.text.as_str()),
            Some("还没有 SenseVoice 模型")
        );
        assert_eq!(
            t_sv_missing.auxiliary_text.as_deref(),
            Some("🎤 还没有 SenseVoice 模型")
        );
        voice.end_field(FIELD_A, FieldEnd::Other);

        // Missing TinyASR -> names TinyASR in both bar and GNOME auxiliary text.
        *selected.lock().unwrap() = (Some(SelectedVoiceEngine::TinyAsr), None);
        let ToggleOutcome::Handled(t_ta_missing) = voice.on_voice_toggle(FIELD_A, true, true)
        else {
            panic!("expected Handled");
        };
        assert_eq!(
            t_ta_missing.bar.as_ref().map(|b| b.phase),
            Some(VoiceBarPhase::NoModel)
        );
        assert_eq!(
            t_ta_missing.bar.as_ref().map(|b| b.text.as_str()),
            Some("还没有 TinyASR 模型")
        );
        assert_eq!(
            t_ta_missing.auxiliary_text.as_deref(),
            Some("🎤 还没有 TinyASR 模型")
        );
        voice.end_field(FIELD_A, FieldEnd::Other);

        let sv_path = dir.join("sensevoice-small/sv1/sensevoice-small-q8.gguf");
        let ta_v1 = dir.join("tinyasr/1111111111111111/tinyasr.json");
        let ta_v2 = dir.join("tinyasr/2222222222222222/tinyasr.json");

        // Dictation 1: SenseVoice + takeover text replacement.
        *selected.lock().unwrap() = (Some(SelectedVoiceEngine::SenseVoice), Some(sv_path.clone()));
        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        let listening = wait_tick(&voice, FIELD_A, false, |t| {
            t.bar
                .as_ref()
                .is_some_and(|b| b.phase == VoiceBarPhase::Listening && b.text == "hi")
        });
        assert_eq!(listening.auxiliary_text.as_deref(), Some("🎤 hi"));
        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        let done = wait_tick(&voice, FIELD_A, false, |t| t.commit.is_some());
        let Some(VoiceCommitAction::WriteText { id, text }) = done.commit else {
            panic!("expected WriteText");
        };
        assert_eq!(text, "hello takeover");
        voice.report_commit_result(FIELD_A, id, true);

        // Dictation 2: switch to TinyASR (v1) without restarting DaemonVoice.
        *selected.lock().unwrap() = (Some(SelectedVoiceEngine::TinyAsr), Some(ta_v1.clone()));
        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        wait_tick(&voice, FIELD_A, false, |t| {
            t.bar
                .as_ref()
                .is_some_and(|b| b.phase == VoiceBarPhase::Listening)
        });
        voice.end_field(FIELD_A, FieldEnd::Other);

        // Dictation 3: TinyASR languages changed (v2) without restarting DaemonVoice.
        *selected.lock().unwrap() = (Some(SelectedVoiceEngine::TinyAsr), Some(ta_v2.clone()));
        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        wait_tick(&voice, FIELD_A, false, |t| {
            t.bar
                .as_ref()
                .is_some_and(|b| b.phase == VoiceBarPhase::Listening)
        });
        voice.end_field(FIELD_A, FieldEnd::Other);

        voice.shutdown();

        let starts: Vec<String> = std::fs::read_to_string(&log_path)
            .unwrap()
            .lines()
            .map(str::to_owned)
            .collect();
        assert_eq!(
            starts,
            vec![
                sv_path.to_string_lossy().into_owned(),
                ta_v1.to_string_lossy().into_owned(),
                ta_v2.to_string_lossy().into_owned(),
            ]
        );
        let _ = std::fs::remove_dir_all(&helper_dir);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn menu_click_within_5s_of_focus_out_cancel_starts_nothing_and_clears_properly() {
        let body = format!(
            r#"{}
while True:
    frame = read_frame()
    if frame is None:
        break
    kind, msg = frame
    if kind == FRAME_START:
        send_frame(FRAME_READY, {{"id": msg["id"]}})
    elif kind == FRAME_FINISH:
        send_frame(FRAME_DONE, {{"id": msg["id"], "text": "ok"}})
"#,
            python_helper_common()
        );
        let (dir, script) = fake_helper_script(&body);
        let model_slot = Arc::new(Mutex::new(Some(PathBuf::from("/fake/model.gguf"))));
        let model_for_resolver = Arc::clone(&model_slot);
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&script)),
            move || model_for_resolver.lock().unwrap().clone(),
            || true,
        );

        let start_running = |v: &DaemonVoice| {
            assert!(matches!(
                v.on_voice_toggle(FIELD_A, true, true),
                ToggleOutcome::Handled(_)
            ));
            wait_tick(v, FIELD_A, false, |t| {
                t.bar
                    .as_ref()
                    .is_some_and(|b| b.phase == VoiceBarPhase::Listening)
            });
        };

        // 1) Focus-out cancels running dictation -> menu click < 5 s later starts nothing.
        start_running(&voice);
        assert!(voice.end_field_at(FIELD_A, FieldEnd::FocusOut, Some(10_000)));
        assert!(matches!(
            voice.on_menu_voice_toggle(FIELD_A, true, true, 14_999),
            ToggleOutcome::Ignored
        ));
        assert!(!voice.is_active_for(FIELD_A));

        // The suppressed click itself cleared the memory -> next click starts normally.
        assert!(matches!(
            voice.on_menu_voice_toggle(FIELD_A, true, true, 14_999),
            ToggleOutcome::Handled(_)
        ));
        assert!(voice.is_active_for(FIELD_A));
        voice.end_field(FIELD_A, FieldEnd::Other);

        // 2) Key press between focus-out and menu click clears memory -> click starts.
        start_running(&voice);
        assert!(voice.end_field_at(FIELD_A, FieldEnd::FocusOut, Some(20_000)));
        let _ = voice.on_key_press(FIELD_A, b'a' as u32, 0, false, false);
        assert!(matches!(
            voice.on_menu_voice_toggle(FIELD_A, true, true, 21_000),
            ToggleOutcome::Handled(_)
        ));
        voice.end_field(FIELD_A, FieldEnd::Other);

        // 3) Keyboard shortcut is NOT affected by focus-out memory, and clears it.
        start_running(&voice);
        assert!(voice.end_field_at(FIELD_A, FieldEnd::FocusOut, Some(30_000)));
        assert!(matches!(
            voice.on_voice_toggle(FIELD_A, true, true),
            ToggleOutcome::Handled(_)
        ));
        assert!(voice.is_active_for(FIELD_A));
        voice.end_field(FIELD_A, FieldEnd::Other);

        // 4) Menu click >= 5 s after focus-out starts normally.
        start_running(&voice);
        assert!(voice.end_field_at(FIELD_A, FieldEnd::FocusOut, Some(40_000)));
        assert!(matches!(
            voice.on_menu_voice_toggle(FIELD_A, true, true, 45_000),
            ToggleOutcome::Handled(_)
        ));
        voice.end_field(FIELD_A, FieldEnd::Other);

        // 5) Non-focus-out end_field (reset/destroy/disable/password) does NOT suppress.
        start_running(&voice);
        assert!(voice.end_field(FIELD_A, FieldEnd::Other));
        assert!(matches!(
            voice.on_menu_voice_toggle(FIELD_A, true, true, 50_100),
            ToggleOutcome::Handled(_)
        ));
        voice.end_field(FIELD_A, FieldEnd::Other);

        // 6) Focus-out while showing an error message (NoModel) does NOT suppress.
        *model_slot.lock().unwrap() = None;
        let err_tick = match voice.on_voice_toggle(FIELD_A, true, true) {
            ToggleOutcome::Handled(t) => t,
            other => panic!("expected NoModel bar, got {other:?}"),
        };
        assert_eq!(
            err_tick.bar.as_ref().map(|b| b.phase),
            Some(VoiceBarPhase::NoModel)
        );
        assert!(voice.end_field_at(FIELD_A, FieldEnd::FocusOut, Some(60_000)));
        *model_slot.lock().unwrap() = Some(PathBuf::from("/fake/model.gguf"));
        assert!(matches!(
            voice.on_menu_voice_toggle(FIELD_A, true, true, 61_000),
            ToggleOutcome::Handled(_)
        ));
        voice.end_field(FIELD_A, FieldEnd::Other);

        // 7) Failed clock on focus-out does not suppress.
        start_running(&voice);
        assert!(voice.end_field_at(FIELD_A, FieldEnd::FocusOut, None));
        assert!(matches!(
            voice.on_menu_voice_toggle(FIELD_A, true, true, 70_000),
            ToggleOutcome::Handled(_)
        ));

        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn starting_phase_shows_starting_aux_text_animates_and_suppresses_tray_menu_restart() {
        assert_eq!(
            auxiliary_text(Phase::Starting, ""),
            Some("语音启动中…".to_owned())
        );
        assert_eq!(
            auxiliary_text(Phase::Listening, ""),
            Some("🎤 …".to_owned())
        );

        let body = format!(
            r#"{}
while True:
    msg = read_frame()
    if msg is None:
        break
    if msg.get("cmd") == "start":
        # Stay in Starting (do not emit READY yet) until cancelled.
        time.sleep(2.0)
"#,
            python_helper_common()
        );
        let (dir, script) = fake_helper_script(&body);
        let voice = DaemonVoice::with_resolvers(
            move || Some(helper_spec(&script)),
            || Some(PathBuf::from("/fake/model.gguf")),
            || false,
        );

        let tick = match voice.on_voice_toggle(FIELD_A, true, true) {
            ToggleOutcome::Handled(t) => t,
            other => panic!("expected Starting tick, got {other:?}"),
        };
        assert_eq!(tick.auxiliary_text.as_deref(), Some("语音启动中…"));
        assert_eq!(
            tick.bar.as_ref().map(|b| b.phase),
            Some(VoiceBarPhase::Converting)
        );
        assert_eq!(
            tick.next_poll,
            Some(POLL_ANIM_INTERVAL),
            "Phase::Starting must animate at POLL_ANIM_INTERVAL"
        );

        // Focus-out during Phase::Starting must count as running dictation and
        // suppress an immediate tray-menu restart.
        assert!(voice.end_field_at(FIELD_A, FieldEnd::FocusOut, Some(10_000)));
        assert!(matches!(
            voice.on_menu_voice_toggle(FIELD_A, true, true, 11_000),
            ToggleOutcome::Ignored
        ));

        voice.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
