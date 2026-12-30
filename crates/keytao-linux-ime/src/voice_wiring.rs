//! Shared, cross-platform backend wiring seam for Linux voice dictation.
//!
//! Every Linux backend (wlroots Wayland, KDE Wayland, X11/XIM, IBus shim, and
//! GNOME IBus engine) routes its voice lifecycle, toggle handling, commit
//! execution, field-end cleanup, and monitor caching through this module so the
//! shipped backend wiring is tested directly on macOS and Linux with fake voice
//! controllers and fake commit sinks (amendment rule 11).

use std::{
    fs,
    io::{self, Read, Write},
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, Instant},
};

use crate::{
    ai_key_tracker::{LinuxPhysicalKey, SwallowedAiKeys},
    voice::{DaemonVoice, FieldId, ToggleOutcome, VoiceBarFrame, VoiceCommitAction, VoiceTick},
};

/// How long a tray-menu voice click waits for a field to have or regain focus
/// before ending silently.
pub const VOICE_MENU_REQUEST_TTL: Duration = Duration::from_secs(3);

/// How long a newly focused field must keep focus without changing before a
/// waiting tray-menu click may be claimed (so a delayed `SetContentType` for a
/// password field arrives first).
pub const VOICE_MENU_FOCUS_SETTLE: Duration = Duration::from_millis(50);

/// Subdirectory under `XDG_RUNTIME_DIR` holding the single-claim voice-menu
/// request token shared across backends and processes.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub const VOICE_MENU_REQUEST_DIR: &str = "keytao-voice";

/// File atomically renamed into `VOICE_MENU_REQUEST_DIR` on tray click and
/// atomically renamed out by the single backend that claims it.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub const VOICE_MENU_REQUEST_FILE: &str = "request";

static VOICE_REQUEST_FILE_SEQ: AtomicU64 = AtomicU64::new(1);

/// Boot-time millisecond clock (`CLOCK_BOOTTIME` on Linux, which advances
/// across suspend/hibernate). Returns `None` if `clock_gettime` fails.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn boottime_millis() -> Option<u64> {
    #[cfg(target_os = "linux")]
    const CLOCK_ID: libc::clockid_t = libc::CLOCK_BOOTTIME;
    #[cfg(not(target_os = "linux"))]
    const CLOCK_ID: libc::clockid_t = libc::CLOCK_MONOTONIC;

    let mut ts = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    let rc = unsafe { libc::clock_gettime(CLOCK_ID, &mut ts) };
    if rc == 0 && ts.tv_sec >= 0 && ts.tv_nsec >= 0 {
        Some(
            (ts.tv_sec as u64)
                .saturating_mul(1_000)
                .saturating_add((ts.tv_nsec as u64) / 1_000_000),
        )
    } else {
        None
    }
}

/// Ensure `<base_dir>/keytao-voice` is a real `0700` directory owned by the
/// current user (never following a symlink, checking special mode bits too).
pub fn ensure_private_voice_dir(base_dir: &Path) -> io::Result<PathBuf> {
    use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};

    let dir = base_dir.join(VOICE_MENU_REQUEST_DIR);
    match fs::DirBuilder::new().mode(0o700).create(&dir) {
        Ok(()) => {}
        Err(err) if err.kind() == io::ErrorKind::AlreadyExists => {}
        Err(err) => return Err(err),
    }
    let meta = fs::symlink_metadata(&dir)?;
    if !meta.file_type().is_dir() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "voice request path is not a real directory",
        ));
    }
    let uid = unsafe { libc::geteuid() };
    if meta.uid() != uid {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "voice request directory is not owned by the current user",
        ));
    }
    if meta.mode() & 0o7777 != 0o700 {
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))?;
    }
    Ok(dir)
}

/// Publish a tray-menu voice toggle request holding `clicked_at_ms` (from
/// `CLOCK_BOOTTIME`), valid for [`VOICE_MENU_REQUEST_TTL`].
///
/// The temporary file is created in `base_dir` with mode `0600` (`O_NOFOLLOW`,
/// retrying on `AlreadyExists`) and atomically renamed INTO
/// `<base_dir>/keytao-voice/request` so an `IN_MOVED_TO` inotify watch wakes
/// once. An empty directory leftover owned by the current user at `request` is
/// removed once before retrying; any other non-file leftover fails.
pub fn publish_voice_menu_request_in(
    base_dir: &Path,
    clicked_at_ms: Option<u64>,
) -> io::Result<u64> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};

    let clicked_at_ms = clicked_at_ms.ok_or_else(|| {
        io::Error::new(io::ErrorKind::Other, "boottime clock unavailable")
    })?;
    let dir = ensure_private_voice_dir(base_dir)?;
    let (mut file, tmp_path) = {
        let mut last_err = None;
        let mut created = None;
        for _ in 0..16 {
            let seq = VOICE_REQUEST_FILE_SEQ.fetch_add(1, Ordering::Relaxed);
            let tmp_path = base_dir.join(format!(
                ".keytao-voice-req.{}.{seq}.tmp",
                std::process::id()
            ));
            match fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&tmp_path)
            {
                Ok(file) => {
                    created = Some((file, tmp_path));
                    break;
                }
                Err(err) if err.kind() == io::ErrorKind::AlreadyExists => {
                    last_err = Some(err);
                }
                Err(err) => return Err(err),
            }
        }
        match created {
            Some(pair) => pair,
            None => {
                return Err(last_err.unwrap_or_else(|| {
                    io::Error::new(io::ErrorKind::AlreadyExists, "temp request path collided")
                }));
            }
        }
    };
    if let Err(err) = writeln!(file, "{clicked_at_ms}") {
        drop(file);
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }
    drop(file);
    let target = dir.join(VOICE_MENU_REQUEST_FILE);
    if let Err(err) = fs::rename(&tmp_path, &target) {
        let uid = unsafe { libc::geteuid() };
        let recovered = fs::symlink_metadata(&target)
            .ok()
            .is_some_and(|meta| meta.file_type().is_dir() && meta.uid() == uid)
            && fs::remove_dir(&target).is_ok()
            && fs::rename(&tmp_path, &target).is_ok();
        if !recovered {
            let _ = fs::remove_file(&tmp_path);
            return Err(err);
        }
    }
    Ok(clicked_at_ms)
}

/// Atomically claim the pending voice-menu request in `base_dir` if one exists
/// and its click time satisfies `clicked <= now && now - clicked <= 3000`.
///
/// Renaming the request file OUT of `keytao-voice/` guarantees at most one
/// backend across all threads and processes claims a click, while emitting
/// `IN_MOVED_FROM` rather than `IN_MOVED_TO` so sibling watchers stay asleep.
pub fn claim_voice_menu_request_in(base_dir: &Path, now_ms: Option<u64>) -> Option<u64> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};

    let now_ms = now_ms?;
    let dir = base_dir.join(VOICE_MENU_REQUEST_DIR);
    let dir_meta = fs::symlink_metadata(&dir).ok()?;
    let uid = unsafe { libc::geteuid() };
    if !dir_meta.file_type().is_dir() || dir_meta.uid() != uid {
        return None;
    }

    let req_path = dir.join(VOICE_MENU_REQUEST_FILE);
    let req_meta = fs::symlink_metadata(&req_path).ok()?;
    if !req_meta.file_type().is_file() {
        return None;
    }
    let seq = VOICE_REQUEST_FILE_SEQ.fetch_add(1, Ordering::Relaxed);
    let claim_path = base_dir.join(format!(
        ".keytao-voice-claim.{}.{seq}",
        std::process::id()
    ));
    if fs::rename(&req_path, &claim_path).is_err() {
        return None;
    }

    let clicked_at_ms = (|| -> Option<u64> {
        let file = fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&claim_path)
            .ok()?;
        let meta = file.metadata().ok()?;
        if !meta.file_type().is_file() || meta.uid() != uid {
            return None;
        }
        let mut content = String::new();
        file.take(64).read_to_string(&mut content).ok()?;
        content.trim().parse::<u64>().ok()
    })();
    let _ = fs::remove_file(&claim_path);
    let ttl_ms = VOICE_MENU_REQUEST_TTL.as_millis() as u64;
    clicked_at_ms.filter(|&clicked| clicked <= now_ms && now_ms - clicked <= ttl_ms)
}

/// Decision for whether a backend may claim a waiting tray-menu click now.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MenuClaimDecision {
    Idle,
    Wait(Duration),
    ClaimNow,
}

/// Per-backend local state tracking whether a tray click may be waiting and
/// whether focus has settled for [`VOICE_MENU_FOCUS_SETTLE`] without a change.
#[derive(Debug, Default)]
pub struct MenuVoiceGate {
    focused_since: Option<Instant>,
    click_waiting_until: Option<Instant>,
}

impl MenuVoiceGate {
    /// Record that a field gained focus. Returns `true` only when a tray click
    /// is already waiting (so idle focus changes do zero work).
    pub fn on_focus_in(&mut self, now: Instant) -> bool {
        self.focused_since = Some(now);
        self.has_waiting_click(now)
    }

    /// Record that the backend lost focus.
    pub fn on_focus_out(&mut self) {
        self.focused_since = None;
    }

    /// Record that this backend's inotify descriptor saw a click.
    pub fn on_click_notified(&mut self, now: Instant) {
        self.click_waiting_until = Some(now + VOICE_MENU_REQUEST_TTL);
    }

    /// Whether this backend still has an unexpired local waiting click.
    pub fn has_waiting_click(&mut self, now: Instant) -> bool {
        match self.click_waiting_until {
            Some(until) if now < until => true,
            Some(_) => {
                self.click_waiting_until = None;
                false
            }
            None => false,
        }
    }

    /// Whether to claim now, wait for focus to settle, or stay idle.
    pub fn decision(&mut self, now: Instant, policy_composing: bool) -> MenuClaimDecision {
        if !self.has_waiting_click(now) {
            return MenuClaimDecision::Idle;
        }
        self.peek_decision(now, policy_composing)
    }

    fn peek_decision(&self, now: Instant, policy_composing: bool) -> MenuClaimDecision {
        if !policy_composing || !self.click_waiting_until.is_some_and(|until| now < until) {
            return MenuClaimDecision::Idle;
        }
        let Some(since) = self.focused_since else {
            return MenuClaimDecision::Idle;
        };
        let elapsed = now.saturating_duration_since(since);
        if elapsed < VOICE_MENU_FOCUS_SETTLE {
            MenuClaimDecision::Wait(VOICE_MENU_FOCUS_SETTLE - elapsed)
        } else {
            MenuClaimDecision::ClaimNow
        }
    }

    /// Poll timeout in ms while a click waits and focus is settling, else `-1`.
    pub fn poll_timeout_ms(&self, now: Instant, focused_and_composing: bool) -> i32 {
        match self.peek_decision(now, focused_and_composing) {
            MenuClaimDecision::Wait(d) => d.as_millis().clamp(1, i32::MAX as u128) as i32,
            MenuClaimDecision::ClaimNow => 0,
            MenuClaimDecision::Idle => -1,
        }
    }

    /// Clear the local waiting flag after a claim attempt (whether it claimed a
    /// click or found nothing).
    pub fn finish_claim_attempt(&mut self) {
        self.click_waiting_until = None;
    }
}

/// Classification of `pollfd.revents` for auxiliary descriptors.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PollFdStatus {
    Idle,
    Readable,
    Error,
}

/// Classify `poll()` revents: read only on `POLLIN`; drop on error/hangup/invalid.
pub const fn classify_poll_revents(revents: libc::c_short) -> PollFdStatus {
    if revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL) != 0 {
        PollFdStatus::Error
    } else if revents & libc::POLLIN != 0 {
        PollFdStatus::Readable
    } else {
        PollFdStatus::Idle
    }
}

/// Linux `IN_MOVED_TO` and `IN_IGNORED` mask bits (fixed ABI values).
pub const INOTIFY_MOVED_TO: u32 = 0x0000_0080;
pub const INOTIFY_IGNORED: u32 = 0x0000_8000;

/// Parsed events from a raw Linux `inotify` read buffer.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct InotifyVoiceEvents {
    pub clicked: bool,
    pub ignored: bool,
}

/// Parse Linux `struct inotify_event` records from `buf`.
/// Only `IN_MOVED_TO` counts as a click; `IN_IGNORED` signals the watch died.
pub fn parse_inotify_voice_events(buf: &[u8]) -> InotifyVoiceEvents {
    const HEADER_LEN: usize = 16;
    let mut out = InotifyVoiceEvents::default();
    let mut offset = 0usize;
    while offset + HEADER_LEN <= buf.len() {
        let mask = u32::from_ne_bytes(buf[offset + 4..offset + 8].try_into().unwrap());
        let name_len = u32::from_ne_bytes(buf[offset + 12..offset + 16].try_into().unwrap()) as usize;
        if mask & INOTIFY_MOVED_TO != 0 {
            out.clicked = true;
        }
        if mask & INOTIFY_IGNORED != 0 {
            out.ignored = true;
        }
        let Some(next) = offset.checked_add(HEADER_LEN).and_then(|n| n.checked_add(name_len)) else {
            break;
        };
        offset = next;
    }
    out
}

/// Check whether `focus_win` still exists on the X server and X11 `input_focus`
/// belongs to `focus_win`/`client_win`, an ancestor, or a descendant (XIM
/// clients often place X11 focus on a child focus-proxy window).
pub fn x11_window_has_focus(
    focus_win: u32,
    client_win: u32,
    input_focus: u32,
    root: u32,
    mut query_parent: impl FnMut(u32) -> Option<u32>,
) -> bool {
    if focus_win == 0 || input_focus == 0 || input_focus == 1 || input_focus == root {
        return false;
    }
    let Some(focus_parent) = query_parent(focus_win) else {
        return false;
    };
    let is_target = |win: u32| win == focus_win || (client_win != 0 && win == client_win);
    if is_target(input_focus) {
        return true;
    }
    let mut has_ancestor =
        |mut cur: u32, start_at_parent: bool, matches: &dyn Fn(u32) -> bool| -> bool {
            if start_at_parent {
                let Some(parent) = query_parent(cur) else {
                    return false;
                };
                if parent == cur {
                    return false;
                }
                cur = parent;
            }
            for _ in 0..32 {
                if cur == 0 || cur == root {
                    return false;
                }
                if matches(cur) {
                    return true;
                }
                match query_parent(cur) {
                    Some(parent) if parent != cur => cur = parent,
                    _ => return false,
                }
            }
            false
        };
    // Descendant (focus proxy inside focus_win/client_win) or ancestor (enclosing window).
    has_ancestor(input_focus, true, &is_target)
        || has_ancestor(focus_parent, false, &|w| w == input_focus)
        || (client_win != 0
            && client_win != focus_win
            && has_ancestor(client_win, true, &|w| w == input_focus))
}

/// Existing wlroots deactivate debounce window (180 ms).
pub const WLROOTS_DEACTIVATE_DEBOUNCE: Duration = Duration::from_millis(180);

/// Grace window for harmless `deactivate`+`activate` pairs caused by mapping or
/// hiding our own input-method popup when the client sends no surrounding text.
pub const WLROOTS_POPUP_GRACE: Duration = Duration::from_millis(300);

/// Hint `none` and purpose `normal` — what `zwp_input_method_v2::activate`
/// resets content type to.
pub const WLROOTS_DEFAULT_CONTENT_TYPE: (u32, u32) = (0, 0);

const WLROOTS_PURPOSE_PASSWORD: u32 = 8;
const WLROOTS_PURPOSE_PIN: u32 = 9;
const WLROOTS_HINT_SECRET: u32 = 0x40 | 0x80;

/// Whether a wlroots `zwp_text_input_v3` `(hint, purpose)` allows composing.
pub const fn wlroots_content_type_composing(hint: u32, purpose: u32) -> bool {
    !matches!(purpose, WLROOTS_PURPOSE_PASSWORD | WLROOTS_PURPOSE_PIN)
        && (hint & WLROOTS_HINT_SECRET == 0)
}

/// Abstract voice controller implemented by [`DaemonVoice`] in production and
/// by fakes in unit tests.
pub trait VoiceController {
    fn on_voice_toggle(
        &self,
        field: FieldId,
        policy_composing: bool,
        engine_enabled: bool,
    ) -> ToggleOutcome;
    fn on_menu_voice_toggle(
        &self,
        field: FieldId,
        policy_composing: bool,
        engine_enabled: bool,
        clicked_at_ms: u64,
    ) -> ToggleOutcome;
    fn report_commit_result(&self, field: FieldId, pending_id: u64, accepted: bool);
    fn on_focus_in(&self, field: FieldId) -> bool;
    fn end_field(&self, field: FieldId) -> bool;
    fn end_field_on_focus_out(&self, field: FieldId) -> bool;
    fn on_daemon_disabled(&self) -> bool;
}

impl VoiceController for DaemonVoice {
    fn on_voice_toggle(
        &self,
        field: FieldId,
        policy_composing: bool,
        engine_enabled: bool,
    ) -> ToggleOutcome {
        DaemonVoice::on_voice_toggle(self, field, policy_composing, engine_enabled)
    }

    fn on_menu_voice_toggle(
        &self,
        field: FieldId,
        policy_composing: bool,
        engine_enabled: bool,
        clicked_at_ms: u64,
    ) -> ToggleOutcome {
        DaemonVoice::on_menu_voice_toggle(
            self,
            field,
            policy_composing,
            engine_enabled,
            clicked_at_ms,
        )
    }

    fn report_commit_result(&self, field: FieldId, pending_id: u64, accepted: bool) {
        DaemonVoice::report_commit_result(self, field, pending_id, accepted);
    }

    fn on_focus_in(&self, field: FieldId) -> bool {
        DaemonVoice::on_focus_in(self, field)
    }

    fn end_field(&self, field: FieldId) -> bool {
        DaemonVoice::end_field(self, field)
    }

    fn end_field_on_focus_out(&self, field: FieldId) -> bool {
        DaemonVoice::end_field_on_focus_out(self, field)
    }

    fn on_daemon_disabled(&self) -> bool {
        DaemonVoice::on_daemon_disabled(self)
    }
}

/// Scope guard that cancels any active dictation owned by `backend` whenever a
/// backend loop returns (disconnect, error, or shutdown) and runs optional UI
/// cleanup.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub struct BackendVoiceGuard<F: FnOnce()> {
    on_exit: Option<F>,
}

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
impl<F: FnOnce()> BackendVoiceGuard<F> {
    pub fn new(on_exit: F) -> Self {
        Self {
            on_exit: Some(on_exit),
        }
    }
}

impl<F: FnOnce()> Drop for BackendVoiceGuard<F> {
    fn drop(&mut self) {
        if let Some(on_exit) = self.on_exit.take() {
            on_exit();
        }
    }
}

// ── X11 monitor work-area cache (Finding 10) ──────────────────────────────────

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CachedMonitorRect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

/// Caches the X11 monitor work area so animation frames (16 ms) never perform
/// per-frame RandR `GetMonitors` round-trips; refreshed only when the voice bar
/// appears or when the caret moves.
#[derive(Default, Debug)]
pub struct VoiceMonitorCache {
    anchor: Option<(i32, i32)>,
    monitor: Option<CachedMonitorRect>,
}

impl VoiceMonitorCache {
    pub fn get_or_query(
        &mut self,
        anchor: (i32, i32),
        was_visible: bool,
        fetch: impl FnOnce() -> CachedMonitorRect,
    ) -> CachedMonitorRect {
        if was_visible && self.anchor == Some(anchor) {
            if let Some(rect) = self.monitor {
                return rect;
            }
        }
        let rect = fetch();
        self.anchor = Some(anchor);
        self.monitor = Some(rect);
        rect
    }

    pub fn invalidate(&mut self) {
        self.anchor = None;
        self.monitor = None;
    }
}

// ── wlroots Wayland voice wiring (Findings 2, 3, 6, 9) ────────────────────────

#[derive(Clone, Debug, PartialEq, Eq)]
struct WlrootsFieldSnapshot {
    content_type: (u32, u32),
    surrounding: Option<(String, u32, u32)>,
}

impl WlrootsFieldSnapshot {
    fn matches_continuation(
        &self,
        new_content_type: (u32, u32),
        new_surrounding: &Option<(String, u32, u32)>,
        last_popup_transition: Option<Instant>,
        now: Instant,
    ) -> bool {
        // Two fields can hold the same text. Only our own popup, shown or hidden
        // just now, makes a compositor leave and enter the same field again.
        wlroots_content_type_composing(new_content_type.0, new_content_type.1)
            && new_content_type == self.content_type
            && *new_surrounding == self.surrounding
            && last_popup_transition
                .is_some_and(|t| now.saturating_duration_since(t) <= WLROOTS_POPUP_GRACE)
    }
}

/// Outcome of processing one wlroots `zwp_input_method_v2::Event::Done`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct WlrootsDoneEffect {
    pub next_active: Option<bool>,
    pub content_type: Option<(u32, u32)>,
    /// True when voice had to end the previous field and clear/redraw UI.
    pub voice_ended: bool,
    /// True when `activate` within 180 ms continued the existing field.
    pub continued_field: bool,
}

/// Host callbacks supplied by `wayland_backend::App` (or a fake in tests).
pub trait WlrootsVoiceHost {
    fn has_input_method(&self) -> bool;
    fn policy_composing(&self) -> bool;
    fn engine_enabled(&self) -> bool;
    fn has_open_composition(&self) -> bool;
    /// Step 1a: commit the open composition alone (same path as AI shortcuts).
    /// Must return `true` if `im.commit(serial)` was sent.
    fn commit_composition_alone(&mut self, serial: u32) -> bool;
    /// Commit composition produced by pressing the voice shortcut itself.
    /// Must return `true` if `im.commit(serial)` was sent.
    fn commit_toggle_composition(&mut self, serial: u32) -> bool;
    /// Step 1b: write voice text as a single `commit_string` + `commit(serial)`.
    fn commit_voice_text(&mut self, text: &str, serial: u32) -> bool;
    /// Show or hide/redraw the voice bar popup.
    fn sync_voice_bar(&mut self, has_bar: bool, had_bar: bool);
    /// Record the swallowed shortcut key when voice accepted the press.
    fn record_swallowed(&mut self, key: LinuxPhysicalKey);
}

/// Embedded directly in `wayland_backend::App`. Tracks the double-buffered
/// field identity, 180 ms deactivate debounce, and 300 ms popup-transition grace.
pub struct WlrootsVoiceState {
    pub field_epoch: u64,
    pub serial: u32,
    pub active: bool,
    pub pending_active: Option<bool>,
    pending_deactivate_seen: bool,
    pub deactivate_deadline: Option<Instant>,
    current_content_type: (u32, u32),
    pending_content_type: Option<(u32, u32)>,
    current_surrounding: Option<(String, u32, u32)>,
    pending_surrounding_update: bool,
    pending_surrounding: Option<(String, u32, u32)>,
    deactivated_snapshot: Option<WlrootsFieldSnapshot>,
    last_popup_transition: Option<Instant>,
    pub voice_bar: Option<VoiceBarFrame>,
    pub voice_poll_ms: i32,
}

impl Default for WlrootsVoiceState {
    fn default() -> Self {
        Self::new()
    }
}

impl WlrootsVoiceState {
    pub fn new() -> Self {
        Self {
            field_epoch: 1,
            serial: 0,
            active: false,
            pending_active: None,
            pending_deactivate_seen: false,
            deactivate_deadline: None,
            current_content_type: WLROOTS_DEFAULT_CONTENT_TYPE,
            pending_content_type: None,
            current_surrounding: None,
            pending_surrounding_update: false,
            pending_surrounding: None,
            deactivated_snapshot: None,
            last_popup_transition: None,
            voice_bar: None,
            voice_poll_ms: -1,
        }
    }

    pub fn field_id(&self) -> FieldId {
        FieldId::WaylandWlroots(self.field_epoch)
    }

    pub fn clear_voice_ui(&mut self) {
        self.voice_bar = None;
        self.voice_poll_ms = -1;
    }

    pub fn note_popup_mapped(&mut self, now: Instant) {
        self.last_popup_transition = Some(now);
    }

    pub fn note_popup_hidden(&mut self, now: Instant) {
        self.last_popup_transition = Some(now);
    }

    #[cfg(all(target_os = "linux", test))]
    pub fn last_popup_transition(&self) -> Option<Instant> {
        self.last_popup_transition
    }

    pub fn on_activate(&mut self) {
        if self.active && self.deactivated_snapshot.is_none() {
            self.deactivated_snapshot = Some(WlrootsFieldSnapshot {
                content_type: self.current_content_type,
                surrounding: self.current_surrounding.clone(),
            });
        }
        self.pending_active = Some(true);
        self.pending_content_type = Some(WLROOTS_DEFAULT_CONTENT_TYPE);
        self.pending_surrounding_update = true;
        self.pending_surrounding = None;
    }

    pub fn on_deactivate(&mut self) {
        if self.active && self.deactivated_snapshot.is_none() {
            self.deactivated_snapshot = Some(WlrootsFieldSnapshot {
                content_type: self.current_content_type,
                surrounding: self.current_surrounding.clone(),
            });
        }
        self.pending_active = Some(false);
        self.pending_deactivate_seen = true;
    }

    pub fn on_surrounding_text(&mut self, text: String, cursor: u32, anchor: u32) {
        self.pending_surrounding_update = true;
        self.pending_surrounding = Some((text, cursor, anchor));
    }

    pub fn on_content_type(&mut self, hint: u32, purpose: u32) {
        self.pending_content_type = Some((hint, purpose));
    }

    /// Single "this field has ended" entry point for wlroots.
    pub fn end_field(&mut self, voice: &dyn VoiceController) -> bool {
        self.end_field_inner(voice, false)
    }

    pub fn end_field_on_focus_out(&mut self, voice: &dyn VoiceController) -> bool {
        self.end_field_inner(voice, true)
    }

    fn end_field_inner(&mut self, voice: &dyn VoiceController, focus_out: bool) -> bool {
        let had_bar = self.voice_bar.is_some();
        let cancelled = if focus_out {
            voice.end_field_on_focus_out(self.field_id())
        } else {
            voice.end_field(self.field_id())
        };
        self.field_epoch = self.field_epoch.wrapping_add(1);
        self.clear_voice_ui();
        had_bar || cancelled
    }

    pub fn on_done(&mut self, now: Instant, voice: &dyn VoiceController) -> WlrootsDoneEffect {
        self.serial = self.serial.wrapping_add(1);

        let new_surrounding = if std::mem::take(&mut self.pending_surrounding_update) {
            self.pending_surrounding.take()
        } else {
            self.current_surrounding.clone()
        };
        let content_type_update = self.pending_content_type.take();
        let new_content_type = content_type_update.unwrap_or(self.current_content_type);
        let next_active = self.pending_active.take();
        let saw_deactivate = std::mem::take(&mut self.pending_deactivate_seen);

        match next_active {
            Some(false) => {
                // Keep the microphone open at most 180 ms while writing nothing.
                self.deactivate_deadline = Some(now + WLROOTS_DEACTIVATE_DEBOUNCE);
                self.current_surrounding = None;
                WlrootsDoneEffect {
                    next_active,
                    content_type: content_type_update,
                    voice_ended: false,
                    continued_field: false,
                }
            }
            Some(true) => {
                let within_debounce = self.deactivate_deadline.is_some_and(|dl| now < dl)
                    || saw_deactivate
                    || self.active;
                let continued = within_debounce
                    && self.deactivated_snapshot.as_ref().is_some_and(|prev| {
                        prev.matches_continuation(
                            new_content_type,
                            &new_surrounding,
                            self.last_popup_transition,
                            now,
                        )
                    });
                self.deactivate_deadline = None;
                self.deactivated_snapshot = None;
                self.active = true;
                self.current_content_type = new_content_type;
                self.current_surrounding = new_surrounding;
                if continued {
                    WlrootsDoneEffect {
                        next_active,
                        content_type: content_type_update,
                        voice_ended: false,
                        continued_field: true,
                    }
                } else {
                    let voice_ended = self.end_field_on_focus_out(voice);
                    let _ = voice.on_focus_in(self.field_id());
                    WlrootsDoneEffect {
                        next_active,
                        content_type: content_type_update,
                        voice_ended,
                        continued_field: false,
                    }
                }
            }
            None => {
                self.current_content_type = new_content_type;
                self.current_surrounding = new_surrounding;
                let voice_ended =
                    if !wlroots_content_type_composing(new_content_type.0, new_content_type.1) {
                        self.end_field(voice)
                    } else {
                        false
                    };
                WlrootsDoneEffect {
                    next_active,
                    content_type: content_type_update,
                    voice_ended,
                    continued_field: false,
                }
            }
        }
    }

    /// Expire the 180 ms deactivate debounce window. Returns true when
    /// deactivation completed (and cancels any open voice dictation).
    pub fn expire_deactivate_if_due(&mut self, now: Instant, voice: &dyn VoiceController) -> bool {
        if !self.deactivate_deadline.is_some_and(|dl| now >= dl) {
            return false;
        }
        self.deactivate_deadline = None;
        self.deactivated_snapshot = None;
        self.active = false;
        self.current_surrounding = None;
        let _ = self.end_field_on_focus_out(voice);
        true
    }

    pub fn can_commit(&self, has_im: bool) -> bool {
        has_im
            && self.active
            && self.deactivate_deadline.is_none()
            && self.pending_active != Some(false)
    }

    pub fn apply_tick<H: WlrootsVoiceHost + ?Sized>(
        &mut self,
        tick: VoiceTick,
        voice: &dyn VoiceController,
        host: &mut H,
    ) {
        self.voice_poll_ms = tick.poll_timeout_ms();
        match tick.commit {
            Some(VoiceCommitAction::CommitComposition { .. }) => {
                if self.can_commit(host.has_input_method())
                    && host.policy_composing()
                    && host.engine_enabled()
                    && host.has_open_composition()
                {
                    let _ = host.commit_composition_alone(self.serial);
                }
            }
            Some(VoiceCommitAction::WriteText { id, text }) => {
                if !host.policy_composing() {
                    let had = self.end_field(voice);
                    if had {
                        host.sync_voice_bar(false, true);
                    }
                    return;
                }
                if !host.engine_enabled() {
                    voice.on_daemon_disabled();
                    let had = self.voice_bar.is_some();
                    self.clear_voice_ui();
                    if had {
                        host.sync_voice_bar(false, true);
                    }
                    return;
                }
                if !host.has_open_composition()
                    && self.active
                    && self.deactivate_deadline.is_none()
                    && self.pending_active != Some(false)
                {
                    let ok = if host.has_input_method() {
                        host.commit_voice_text(&text, self.serial)
                    } else {
                        false
                    };
                    voice.report_commit_result(self.field_id(), id, ok);
                }
            }
            None => {}
        }

        let had_bar = self.voice_bar.is_some();
        self.voice_bar = tick.bar;
        let has_bar = self.voice_bar.is_some();
        if has_bar || had_bar {
            host.sync_voice_bar(has_bar, had_bar);
        }
        if tick.next_poll.is_none() {
            self.voice_poll_ms = -1;
        }
    }

    fn handle_toggle_inner<H: WlrootsVoiceHost + ?Sized>(
        &mut self,
        physical_key: Option<LinuxPhysicalKey>,
        clicked_at_ms: Option<u64>,
        commit_open_composition: bool,
        voice: &dyn VoiceController,
        host: &mut H,
    ) -> bool {
        let outcome = match clicked_at_ms {
            Some(ts) => voice.on_menu_voice_toggle(
                self.field_id(),
                host.policy_composing(),
                host.engine_enabled(),
                ts,
            ),
            None => voice.on_voice_toggle(
                self.field_id(),
                host.policy_composing(),
                host.engine_enabled(),
            ),
        };
        match outcome {
            ToggleOutcome::Handled(tick) => {
                // Finding 9: record swallowed key ONLY when voice took a physical press.
                if let Some(key) = physical_key {
                    host.record_swallowed(key);
                }
                if commit_open_composition && self.can_commit(host.has_input_method()) {
                    let _ = host.commit_toggle_composition(self.serial);
                }
                self.apply_tick(tick, voice, host);
                true
            }
            ToggleOutcome::HelperMissing | ToggleOutcome::Ignored => false,
        }
    }

    pub fn handle_toggle<H: WlrootsVoiceHost>(
        &mut self,
        physical_key: LinuxPhysicalKey,
        commit_open_composition: bool,
        voice: &dyn VoiceController,
        host: &mut H,
    ) -> bool {
        self.handle_toggle_inner(Some(physical_key), None, commit_open_composition, voice, host)
    }

    /// Trigger voice toggle from the tray menu (no physical key to swallow).
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn handle_menu_toggle<H: WlrootsVoiceHost + ?Sized>(
        &mut self,
        clicked_at_ms: u64,
        commit_open_composition: bool,
        voice: &dyn VoiceController,
        host: &mut H,
    ) -> bool {
        self.handle_toggle_inner(None, Some(clicked_at_ms), commit_open_composition, voice, host)
    }
}

// ── KDE Wayland voice wiring (Findings 5, 6, 9) ───────────────────────────────

pub trait KdeVoiceHost {
    fn has_context(&self) -> bool;
    fn active(&self) -> bool;
    fn policy_composing(&self) -> bool;
    fn engine_enabled(&self) -> bool;
    fn has_open_composition(&self) -> bool;
    fn uses_kimpanel_only(&self) -> bool;
    fn commit_composition_alone(&mut self);
    fn commit_toggle_composition(&mut self);
    fn commit_voice_text(&mut self, text: &str) -> bool;
    fn sync_kimpanel_aux(&mut self, text: Option<String>);
    fn sync_voice_bar(&mut self, has_bar: bool, had_bar: bool);
    fn record_swallowed(&mut self, key: LinuxPhysicalKey);
}

pub struct KdeVoiceState {
    pub field_epoch: u64,
    pub voice_bar: Option<VoiceBarFrame>,
    pub voice_aux_last: Option<String>,
    pub voice_poll_ms: i32,
}

impl Default for KdeVoiceState {
    fn default() -> Self {
        Self::new()
    }
}

impl KdeVoiceState {
    pub fn new() -> Self {
        Self {
            field_epoch: 1,
            voice_bar: None,
            voice_aux_last: None,
            voice_poll_ms: -1,
        }
    }

    pub fn field_id(&self) -> FieldId {
        FieldId::WaylandKde(self.field_epoch)
    }

    /// Single "this field has ended" entry point for KDE Wayland (called by
    /// `Activate`, `Deactivate`, `Reset`, sensitive `ContentType`, and reload
    /// disable).
    pub fn end_field(&mut self, voice: &dyn VoiceController) -> bool {
        self.end_field_inner(voice, false)
    }

    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn end_field_on_focus_out(&mut self, voice: &dyn VoiceController) -> bool {
        self.end_field_inner(voice, true)
    }

    fn end_field_inner(&mut self, voice: &dyn VoiceController, focus_out: bool) -> bool {
        let had_ui = self.voice_bar.is_some() || self.voice_aux_last.is_some();
        let cancelled = if focus_out {
            voice.end_field_on_focus_out(self.field_id())
        } else {
            voice.end_field(self.field_id())
        };
        self.field_epoch = self.field_epoch.wrapping_add(1);
        self.voice_bar = None;
        self.voice_poll_ms = -1;
        had_ui || cancelled
    }

    pub fn apply_tick<H: KdeVoiceHost + ?Sized>(
        &mut self,
        tick: VoiceTick,
        voice: &dyn VoiceController,
        host: &mut H,
    ) {
        self.voice_poll_ms = tick.poll_timeout_ms();
        match tick.commit {
            Some(VoiceCommitAction::CommitComposition { .. }) => {
                if host.active()
                    && host.has_context()
                    && host.policy_composing()
                    && host.engine_enabled()
                    && host.has_open_composition()
                {
                    host.commit_composition_alone();
                }
            }
            Some(VoiceCommitAction::WriteText { id, text }) => {
                if !host.policy_composing() {
                    let had_bar = self.voice_bar.is_some();
                    self.end_field(voice);
                    self.voice_aux_last = None;
                    host.sync_kimpanel_aux(None);
                    if had_bar {
                        host.sync_voice_bar(false, true);
                    }
                    return;
                }
                if !host.engine_enabled() {
                    voice.on_daemon_disabled();
                    let had_bar = self.voice_bar.is_some();
                    self.voice_bar = None;
                    self.voice_poll_ms = -1;
                    self.voice_aux_last = None;
                    host.sync_kimpanel_aux(None);
                    if had_bar {
                        host.sync_voice_bar(false, true);
                    }
                    return;
                }
                if host.active() && host.has_context() && !host.has_open_composition() {
                    let ok = host.commit_voice_text(&text);
                    voice.report_commit_result(self.field_id(), id, ok);
                }
            }
            None => {}
        }

        if host.uses_kimpanel_only() {
            self.voice_bar = None;
            if self.voice_aux_last != tick.auxiliary_text {
                self.voice_aux_last = tick.auxiliary_text.clone();
                host.sync_kimpanel_aux(tick.auxiliary_text);
            }
        } else {
            if self.voice_aux_last.is_some() {
                self.voice_aux_last = None;
                host.sync_kimpanel_aux(None);
            }
            let had_bar = self.voice_bar.is_some();
            self.voice_bar = tick.bar;
            let has_bar = self.voice_bar.is_some();
            if has_bar || had_bar {
                host.sync_voice_bar(has_bar, had_bar);
            }
        }
        if tick.next_poll.is_none() {
            self.voice_poll_ms = -1;
        }
    }

    fn handle_toggle_inner<H: KdeVoiceHost + ?Sized>(
        &mut self,
        physical_key: Option<LinuxPhysicalKey>,
        clicked_at_ms: Option<u64>,
        commit_open_composition: bool,
        voice: &dyn VoiceController,
        host: &mut H,
    ) -> bool {
        let outcome = match clicked_at_ms {
            Some(ts) => voice.on_menu_voice_toggle(
                self.field_id(),
                host.policy_composing(),
                host.engine_enabled(),
                ts,
            ),
            None => voice.on_voice_toggle(
                self.field_id(),
                host.policy_composing(),
                host.engine_enabled(),
            ),
        };
        match outcome {
            ToggleOutcome::Handled(tick) => {
                if let Some(key) = physical_key {
                    host.record_swallowed(key);
                }
                if commit_open_composition {
                    host.commit_toggle_composition();
                }
                self.apply_tick(tick, voice, host);
                true
            }
            ToggleOutcome::HelperMissing | ToggleOutcome::Ignored => false,
        }
    }

    pub fn handle_toggle<H: KdeVoiceHost>(
        &mut self,
        physical_key: LinuxPhysicalKey,
        commit_open_composition: bool,
        voice: &dyn VoiceController,
        host: &mut H,
    ) -> bool {
        self.handle_toggle_inner(Some(physical_key), None, commit_open_composition, voice, host)
    }

    /// Trigger voice toggle from the tray menu (no physical key to swallow).
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn handle_menu_toggle<H: KdeVoiceHost + ?Sized>(
        &mut self,
        clicked_at_ms: u64,
        commit_open_composition: bool,
        voice: &dyn VoiceController,
        host: &mut H,
    ) -> bool {
        self.handle_toggle_inner(None, Some(clicked_at_ms), commit_open_composition, voice, host)
    }
}

// ── X11 / XIM voice wiring (Findings 6, 8, 9, 10) ─────────────────────────────

pub trait X11VoiceHost {
    fn engine_enabled(&self) -> bool;
    fn has_open_composition(&self) -> bool;
    fn commit_composition_alone(&mut self);
    fn commit_voice_text(&mut self, text: &str) -> bool;
    fn show_voice_bar(&mut self, frame: &VoiceBarFrame);
    fn hide_voice_bar(&mut self);
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum X11SetIcValuesAction {
    /// Not the active voice IC.
    None,
    /// Same IC and same focus window: caret moved, reposition the bar.
    Reposition,
    /// Same IC switched its focus/client window: dictation was ended.
    EndedField,
}

/// Tracks X11 windows temporarily subscribed to `StructureNotify` while a voice
/// dictation runs, preserving and restoring each window's prior `your_event_mask`
/// when dictation ends (Findings 3 & 7).
#[derive(Default, Debug)]
pub struct X11WindowWatchState {
    watched: Vec<(u32, u32)>,
}

impl X11WindowWatchState {
    pub fn watch_windows<FGet, FSet>(
        &mut self,
        targets: &[u32],
        structure_notify_mask: u32,
        mut get_mask: FGet,
        mut set_mask: FSet,
    ) where
        FGet: FnMut(u32) -> Option<u32>,
        FSet: FnMut(u32, u32),
    {
        let mut retained = Vec::with_capacity(self.watched.len());
        for (win, prev_mask) in self.watched.drain(..) {
            if targets.contains(&win) {
                retained.push((win, prev_mask));
            } else {
                set_mask(win, prev_mask);
            }
        }
        self.watched = retained;

        for &win in targets {
            if win == 0 || self.watched.iter().any(|(w, _)| *w == win) {
                continue;
            }
            let Some(prev_mask) = get_mask(win) else {
                continue;
            };
            if prev_mask & structure_notify_mask == 0 {
                set_mask(win, prev_mask | structure_notify_mask);
                self.watched.push((win, prev_mask));
            }
        }
    }

    pub fn restore_all<FSet>(&mut self, skip_destroyed: Option<u32>, mut set_mask: FSet)
    where
        FSet: FnMut(u32, u32),
    {
        for (win, prev_mask) in self.watched.drain(..) {
            if skip_destroyed != Some(win) {
                set_mask(win, prev_mask);
            }
        }
    }

    #[cfg(test)]
    pub fn watched(&self) -> &[(u32, u32)] {
        &self.watched
    }
}

#[derive(Default)]
pub struct X11VoiceState {
    pub owner_field: Option<FieldId>,
    pub voice_poll_ms: i32,
    pub monitor_cache: VoiceMonitorCache,
}

impl X11VoiceState {
    /// Single "this field has ended" entry point for X11/XIM (`DestroyIC`,
    /// `ResetIC`, `UnsetFocus`, `SetICValues` focus-window change, `DestroyNotify`).
    pub fn end_field(&mut self, field: FieldId, voice: &dyn VoiceController) -> bool {
        self.end_field_inner(field, voice, false)
    }

    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn end_field_on_focus_out(&mut self, field: FieldId, voice: &dyn VoiceController) -> bool {
        self.end_field_inner(field, voice, true)
    }

    fn end_field_inner(
        &mut self,
        field: FieldId,
        voice: &dyn VoiceController,
        focus_out: bool,
    ) -> bool {
        let cancelled = if focus_out {
            voice.end_field_on_focus_out(field)
        } else {
            voice.end_field(field)
        };
        if cancelled || self.owner_field == Some(field) {
            self.owner_field = None;
            self.voice_poll_ms = -1;
            self.monitor_cache.invalidate();
            true
        } else {
            false
        }
    }

    /// Cancel dictation when either the focused target window or the XIM client
    /// window is destroyed abruptly (without `XIM_DESTROY_IC`).
    pub fn on_window_destroyed(
        &mut self,
        window: u32,
        voice: &dyn VoiceController,
    ) -> bool {
        let Some(field) = self.owner_field else {
            return false;
        };
        if matches!(
            field,
            FieldId::X11 {
                client_win,
                focus_win,
                ..
            } if client_win == window || focus_win == window
        ) {
            self.end_field(field, voice)
        } else {
            false
        }
    }

    /// Handle `XIM_SET_IC_VALUES` for an IC. A change of `focus_win`
    /// (`app_focus_win`, else `app_win`, else `client_win`) on the active IC
    /// ends dictation immediately; keeping the same focus window repositions
    /// the voice bar.
    pub fn on_set_ic_values(
        &mut self,
        client_win: u32,
        focus_win: u32,
        im_id: u16,
        ic_id: u16,
        voice: &dyn VoiceController,
    ) -> X11SetIcValuesAction {
        let Some(owner) = self.owner_field else {
            return X11SetIcValuesAction::None;
        };
        match owner {
            FieldId::X11 {
                client_win: owner_client,
                focus_win: owner_focus,
                im_id: owner_im,
                ic_id: owner_ic,
                ..
            } if owner_client == client_win
                && owner_im == im_id
                && owner_ic == ic_id =>
            {
                if owner_focus != focus_win {
                    self.end_field(owner, voice);
                    X11SetIcValuesAction::EndedField
                } else {
                    X11SetIcValuesAction::Reposition
                }
            }
            _ => X11SetIcValuesAction::None,
        }
    }

    pub fn on_focus_in(&mut self, field: FieldId, voice: &dyn VoiceController) -> bool {
        if voice.on_focus_in(field) {
            self.owner_field = None;
            self.voice_poll_ms = -1;
            self.monitor_cache.invalidate();
            true
        } else {
            false
        }
    }

    pub fn apply_tick<H: X11VoiceHost>(
        &mut self,
        tick: VoiceTick,
        voice: &dyn VoiceController,
        host: &mut H,
    ) {
        self.voice_poll_ms = tick.poll_timeout_ms();
        match tick.commit {
            Some(VoiceCommitAction::CommitComposition { .. }) => {
                if self.owner_field.is_some()
                    && host.engine_enabled()
                    && host.has_open_composition()
                {
                    host.commit_composition_alone();
                }
            }
            Some(VoiceCommitAction::WriteText { id, text }) => {
                if !host.engine_enabled() {
                    voice.on_daemon_disabled();
                    self.owner_field = None;
                    self.voice_poll_ms = -1;
                    self.monitor_cache.invalidate();
                    host.hide_voice_bar();
                    return;
                }
                if let Some(field) = self.owner_field {
                    if !host.has_open_composition() {
                        let ok = host.commit_voice_text(&text);
                        voice.report_commit_result(field, id, ok);
                    }
                }
            }
            None => {}
        }

        if let Some(frame) = tick.bar.as_ref() {
            host.show_voice_bar(frame);
        } else {
            self.monitor_cache.invalidate();
            host.hide_voice_bar();
        }
        if tick.next_poll.is_none() {
            self.owner_field = None;
            self.voice_poll_ms = -1;
        }
    }

    pub fn handle_toggle(
        &mut self,
        field: FieldId,
        physical_key: LinuxPhysicalKey,
        swallowed_ai_keys: &SwallowedAiKeys,
        engine_enabled: bool,
        voice: &dyn VoiceController,
    ) -> Option<VoiceTick> {
        match voice.on_voice_toggle(field, true, engine_enabled) {
            ToggleOutcome::Handled(tick) => {
                self.owner_field = Some(field);
                swallowed_ai_keys.record_swallowed(physical_key);
                Some(tick)
            }
            ToggleOutcome::HelperMissing | ToggleOutcome::Ignored => None,
        }
    }

    /// Trigger voice toggle from the tray menu (no physical key to swallow).
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn handle_menu_toggle(
        &mut self,
        field: FieldId,
        clicked_at_ms: u64,
        engine_enabled: bool,
        voice: &dyn VoiceController,
    ) -> Option<VoiceTick> {
        match voice.on_menu_voice_toggle(field, true, engine_enabled, clicked_at_ms) {
            ToggleOutcome::Handled(tick) => {
                self.owner_field = Some(field);
                Some(tick)
            }
            ToggleOutcome::HelperMissing | ToggleOutcome::Ignored => None,
        }
    }
}

// ── IBus shim & GNOME IBus shared voice seam (Findings 1, 4, 6, 7, 9) ─────────

/// What an IBus / GNOME backend should do for `tick.commit` AFTER releasing
/// any active-context lock (amendment rules 1, 2, 4, 8).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum IbusCommitStep {
    None,
    /// Step 1a: commit the open composition alone, leaving voice text untouched.
    CommitComposition,
    /// Step 1b: write voice text once and report the result.
    WriteText { id: u64, text: String },
    /// Field turned sensitive right before writing: cancel and write nothing.
    CancelSensitive,
    /// Daemon was disabled right before writing: cancel and write nothing.
    CancelDisabled,
}

pub fn plan_ibus_commit_step(
    commit: Option<VoiceCommitAction>,
    is_active: bool,
    closed: bool,
    policy_composing: bool,
    engine_enabled: bool,
    composition_open: bool,
) -> IbusCommitStep {
    match commit {
        None => IbusCommitStep::None,
        Some(VoiceCommitAction::CommitComposition { .. }) => {
            if !closed && is_active && policy_composing && engine_enabled && composition_open {
                IbusCommitStep::CommitComposition
            } else {
                IbusCommitStep::None
            }
        }
        Some(VoiceCommitAction::WriteText { id, text }) => {
            if !policy_composing {
                IbusCommitStep::CancelSensitive
            } else if !engine_enabled {
                IbusCommitStep::CancelDisabled
            } else if !closed && is_active && !composition_open {
                IbusCommitStep::WriteText { id, text }
            } else {
                IbusCommitStep::None
            }
        }
    }
}

/// UI update derived from a `VoiceTick` for IBus shim or GNOME IBus.
#[derive(Clone, Debug, PartialEq)]
pub struct IbusUiPlan {
    pub show_overlay: Option<VoiceBarFrame>,
    pub hide_overlay: bool,
    pub aux_text: Option<String>,
    pub force_system_aux: bool,
    pub stop_ticker: bool,
}

pub fn plan_ibus_ui(tick: &VoiceTick, uses_overlay: bool) -> IbusUiPlan {
    if uses_overlay {
        IbusUiPlan {
            show_overlay: tick.bar.clone(),
            hide_overlay: tick.bar.is_none(),
            aux_text: None,
            force_system_aux: false,
            stop_ticker: tick.next_poll.is_none(),
        }
    } else {
        IbusUiPlan {
            show_overlay: None,
            hide_overlay: true,
            aux_text: tick.auxiliary_text.clone(),
            force_system_aux: true,
            stop_ticker: tick.next_poll.is_none(),
        }
    }
}

/// Tracks the single active background voice ticker task for an IBus/GNOME
/// context, keyed by dictation number so a new dictation or a re-armed ticker
/// while the old one is on its way out always starts a fresh ticker and an
/// exiting ticker can never overwrite or clear a newer one (Finding 5).
#[derive(Debug)]
pub struct VoiceTickerSlot<H> {
    next_token: u64,
    active: Option<VoiceTickerEntry<H>>,
}

#[derive(Debug)]
struct VoiceTickerEntry<H> {
    token: u64,
    dictation: u64,
    exiting: bool,
    handle: H,
}

impl<H> Default for VoiceTickerSlot<H> {
    fn default() -> Self {
        Self {
            next_token: 1,
            active: None,
        }
    }
}

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
impl<H> VoiceTickerSlot<H> {
    pub fn needs_spawn(&self, dictation: u64, is_finished: impl FnOnce(&H) -> bool) -> bool {
        match &self.active {
            None => true,
            Some(entry) => {
                entry.exiting
                    || (dictation != 0 && entry.dictation != dictation)
                    || is_finished(&entry.handle)
            }
        }
    }

    pub fn reserve_token(&mut self) -> u64 {
        let token = self.next_token;
        self.next_token = self.next_token.wrapping_add(1).max(1);
        token
    }

    /// Install a newly spawned ticker handle for `dictation` under `token`.
    /// Returns any replaced non-exiting handle that should be aborted.
    pub fn install(&mut self, token: u64, dictation: u64, handle: H) -> Option<H> {
        let prev = self.active.replace(VoiceTickerEntry {
            token,
            dictation,
            exiting: false,
            handle,
        });
        prev.filter(|entry| !entry.exiting).map(|entry| entry.handle)
    }

    /// Mark the active ticker as on its way out (before awaiting final I/O).
    pub fn mark_exiting(&mut self, token: u64) {
        if let Some(entry) = &mut self.active {
            if entry.token == token {
                entry.exiting = true;
            }
        }
    }

    /// True if `token` still owns the slot.
    pub fn is_current(&self, token: u64) -> bool {
        self.active.as_ref().is_some_and(|e| e.token == token)
    }

    /// Clear the slot when ticker `token` finishes cleanly without disturbing
    /// a newer replacement ticker.
    pub fn finish(&mut self, token: u64) {
        if self.active.as_ref().is_some_and(|e| e.token == token) {
            self.active = None;
        }
    }

    /// Remove any active ticker handle for explicit stop / abort.
    pub fn take(&mut self) -> Option<H> {
        self.active.take().map(|e| e.handle)
    }
}

/// Toggle voice for IBus shim / GNOME IBus, recording the swallowed key ONLY
/// when voice accepted the press (Finding 9).
pub fn handle_ibus_voice_toggle(
    field: FieldId,
    physical_key: LinuxPhysicalKey,
    swallowed_ai_keys: &SwallowedAiKeys,
    policy_composing: bool,
    engine_enabled: bool,
    voice: &dyn VoiceController,
) -> Option<VoiceTick> {
    let tick = match voice.on_voice_toggle(field, policy_composing, engine_enabled) {
        ToggleOutcome::Handled(tick) => tick,
        ToggleOutcome::HelperMissing | ToggleOutcome::Ignored => return None,
    };
    swallowed_ai_keys.record_swallowed(physical_key);
    Some(tick)
}

/// Toggle voice for IBus shim / GNOME IBus from the tray menu (no physical key
/// to swallow).
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn handle_ibus_voice_toggle_without_key(
    field: FieldId,
    clicked_at_ms: u64,
    policy_composing: bool,
    engine_enabled: bool,
    voice: &dyn VoiceController,
) -> Option<VoiceTick> {
    match voice.on_menu_voice_toggle(field, policy_composing, engine_enabled, clicked_at_ms) {
        ToggleOutcome::Handled(tick) => Some(tick),
        ToggleOutcome::HelperMissing | ToggleOutcome::Ignored => None,
    }
}

/// Whether `KeyOutcome::Forward | KeyOutcome::Consumed` should hide voice UI
/// (Finding 7: ONLY when an error bar was just dismissed, never on normal
/// keystrokes when voice was never used).
pub const fn should_hide_voice_on_key(dismissed_voice_error: bool) -> bool {
    dismissed_voice_error
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::voice::BackendKind;
    use keytao_theme::voice_bar::VoiceBarPhase;
    use std::sync::{Arc, Mutex};

    // ── Fake VoiceController for deterministic backend wiring tests ───────────

    #[derive(Default)]
    struct FakeVoiceInner {
        available: bool,
        toggle_outcome: Option<ToggleOutcome>,
        ended_fields: Vec<FieldId>,
        ended_backends: Vec<BackendKind>,
        focus_ins: Vec<FieldId>,
        commit_results: Vec<(FieldId, u64, bool)>,
        disabled_calls: usize,
    }

    #[derive(Clone, Default)]
    struct FakeVoice(Arc<Mutex<FakeVoiceInner>>);

    impl FakeVoice {
        fn available() -> Self {
            let v = Self::default();
            v.0.lock().unwrap().available = true;
            v
        }

        fn set_toggle(&self, outcome: ToggleOutcome) {
            self.0.lock().unwrap().toggle_outcome = Some(outcome);
        }

        fn end_backend(&self, backend: BackendKind) -> bool {
            self.0.lock().unwrap().ended_backends.push(backend);
            true
        }

        fn ended_fields(&self) -> Vec<FieldId> {
            self.0.lock().unwrap().ended_fields.clone()
        }

        fn ended_backends(&self) -> Vec<BackendKind> {
            self.0.lock().unwrap().ended_backends.clone()
        }

        fn commit_results(&self) -> Vec<(FieldId, u64, bool)> {
            self.0.lock().unwrap().commit_results.clone()
        }
    }

    impl VoiceController for FakeVoice {
        fn on_voice_toggle(&self, _: FieldId, policy: bool, enabled: bool) -> ToggleOutcome {
            if !policy || !enabled {
                return ToggleOutcome::Ignored;
            }
            let mut g = self.0.lock().unwrap();
            if !g.available {
                return ToggleOutcome::HelperMissing;
            }
            g.toggle_outcome
                .take()
                .unwrap_or_else(|| ToggleOutcome::Handled(VoiceTick::idle()))
        }

        fn on_menu_voice_toggle(
            &self,
            field: FieldId,
            policy: bool,
            enabled: bool,
            _clicked_at_ms: u64,
        ) -> ToggleOutcome {
            self.on_voice_toggle(field, policy, enabled)
        }

        fn report_commit_result(&self, field: FieldId, pending_id: u64, accepted: bool) {
            self.0
                .lock()
                .unwrap()
                .commit_results
                .push((field, pending_id, accepted));
        }

        fn on_focus_in(&self, field: FieldId) -> bool {
            self.0.lock().unwrap().focus_ins.push(field);
            false
        }

        fn end_field(&self, field: FieldId) -> bool {
            self.0.lock().unwrap().ended_fields.push(field);
            true
        }

        fn end_field_on_focus_out(&self, field: FieldId) -> bool {
            self.end_field(field)
        }

        fn on_daemon_disabled(&self) -> bool {
            self.0.lock().unwrap().disabled_calls += 1;
            true
        }
    }

    fn sample_listening_frame() -> VoiceBarFrame {
        VoiceBarFrame {
            dictation: 1,
            phase: VoiceBarPhase::Listening,
            text: "测试".into(),
            level: 0.5,
            anim_time: Duration::from_millis(32),
            opacity: 1.0,
            offset_y: 0.0,
            reduce_motion: true,
        }
    }

    // ── Finding 1: IBus deadlock regression test with strict time limit ───────

    #[test]
    fn finding1_ibus_toggle_with_waiting_text_and_open_composition_never_deadlocks() {
        // Reproduce the exact Finding 1 scenario:
        // - Non-reentrant Mutex<Option<u64>> mirrors InputContext::active.
        // - Finished text is waiting while a composition is open.
        // - Shortcut (VoiceToggle) is pressed: composition commits, voice returns
        //   WriteText immediately, and apply_voice_tick re-checks `active` lock.
        let active_lock: Arc<Mutex<Option<u64>>> = Arc::new(Mutex::new(Some(42)));
        let active_clone = Arc::clone(&active_lock);
        let (done_tx, done_rx) = std::sync::mpsc::channel();

        std::thread::spawn(move || {
            let voice = FakeVoice::available();
            let swallowed = SwallowedAiKeys::default();
            let key = LinuxPhysicalKey::new(27, b'r' as u32);
            let field = FieldId::IbusContext(42);
            voice.set_toggle(ToggleOutcome::Handled(VoiceTick {
                dictation: 1,
                bar: Some(sample_listening_frame()),
                auxiliary_text: None,
                commit: Some(VoiceCommitAction::WriteText {
                    id: 7,
                    text: "等待的语音".into(),
                }),
                next_poll: Some(Duration::from_millis(80)),
            }));

            let mut composition_open = true;
            let mut committed: Vec<String> = Vec::new();

            // Rule 8: read active state under lock, RELEASE lock before acting.
            let is_active = {
                let guard = active_clone.lock().unwrap();
                *guard == Some(42)
            };
            assert!(is_active);

            // Commit the open composition produced by VoiceToggle.
            if composition_open {
                committed.push("拼音组成".into());
                composition_open = false;
            }

            let tick = handle_ibus_voice_toggle(field, key, &swallowed, true, true, &voice)
                .expect("toggle handled");

            // apply_voice_tick re-acquires `active_clone` briefly, releases it, then commits.
            let active_now = {
                let guard = active_clone.lock().unwrap();
                *guard == Some(42)
            };
            match plan_ibus_commit_step(tick.commit, active_now, false, true, true, composition_open)
            {
                IbusCommitStep::WriteText { id, text } => {
                    committed.push(text);
                    voice.report_commit_result(field, id, true);
                }
                other => panic!("expected WriteText, got {other:?}"),
            }
            let _ = done_tx.send((committed, voice.commit_results(), swallowed.take_release(key, None)));
        });

        let (committed, results, swallowed_release) = done_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("IBus VoiceToggle with waiting text deadlocked!");
        assert_eq!(committed, vec!["拼音组成", "等待的语音"]);
        assert_eq!(results, vec![(FieldId::IbusContext(42), 7, true)]);
        assert!(swallowed_release);
    }

    // ── Findings 2 + 3: wlroots deactivate/activate debounce & serial gating ──

    struct FakeWlrootsHost {
        has_im: bool,
        policy_composing: bool,
        engine_enabled: bool,
        composition_open: bool,
        commits: Vec<(String, u32)>,
        bar_syncs: Vec<(bool, bool)>,
        swallowed: Vec<LinuxPhysicalKey>,
    }

    impl Default for FakeWlrootsHost {
        fn default() -> Self {
            Self {
                has_im: true,
                policy_composing: true,
                engine_enabled: true,
                composition_open: false,
                commits: Vec::new(),
                bar_syncs: Vec::new(),
                swallowed: Vec::new(),
            }
        }
    }

    impl WlrootsVoiceHost for FakeWlrootsHost {
        fn has_input_method(&self) -> bool {
            self.has_im
        }
        fn policy_composing(&self) -> bool {
            self.policy_composing
        }
        fn engine_enabled(&self) -> bool {
            self.engine_enabled
        }
        fn has_open_composition(&self) -> bool {
            self.composition_open
        }
        fn commit_composition_alone(&mut self, serial: u32) -> bool {
            self.composition_open = false;
            self.commits.push(("COMP".into(), serial));
            true
        }
        fn commit_toggle_composition(&mut self, serial: u32) -> bool {
            self.composition_open = false;
            self.commits.push(("TOGGLE_COMP".into(), serial));
            true
        }
        fn commit_voice_text(&mut self, text: &str, serial: u32) -> bool {
            self.commits.push((text.to_owned(), serial));
            true
        }
        fn sync_voice_bar(&mut self, has_bar: bool, had_bar: bool) {
            self.bar_syncs.push((has_bar, had_bar));
        }
        fn record_swallowed(&mut self, key: LinuxPhysicalKey) {
            self.swallowed.push(key);
        }
    }

    #[test]
    fn finding2_wlroots_deactivate_activate_continuation_and_cancellation_rules() {
        let voice = FakeVoice::available();
        let mut wl = WlrootsVoiceState::new();
        let t0 = Instant::now();

        // Initial activation with surrounding text "abc" cursor=3, normal content type.
        wl.on_activate();
        wl.on_surrounding_text("abc".into(), 3, 3);
        wl.on_content_type(0, 0);
        wl.on_done(t0, &voice);
        let epoch1 = wl.field_epoch;

        // 1) Our popup appeared, then deactivate + activate within 180 ms with SAME surrounding & content type -> CONTINUES!
        wl.note_popup_mapped(t0 + Duration::from_millis(10));
        wl.on_deactivate();
        wl.on_done(t0 + Duration::from_millis(20), &voice);
        assert!(wl.deactivate_deadline.is_some());
        wl.on_activate();
        wl.on_surrounding_text("abc".into(), 3, 3);
        wl.on_content_type(0, 0);
        let eff = wl.on_done(t0 + Duration::from_millis(60), &voice);
        assert!(eff.continued_field);
        assert!(!eff.voice_ended);
        assert_eq!(wl.field_epoch, epoch1);

        // 2) Deactivate + activate within 180 ms with DIFFERENT cursor -> CANCELS!
        wl.on_deactivate();
        wl.on_done(t0 + Duration::from_millis(100), &voice);
        wl.on_activate();
        wl.on_surrounding_text("abc".into(), 1, 1);
        wl.on_content_type(0, 0);
        let eff2 = wl.on_done(t0 + Duration::from_millis(140), &voice);
        assert!(!eff2.continued_field);
        assert!(eff2.voice_ended);
        assert_ne!(wl.field_epoch, epoch1);

        // 3) Deactivate + activate with DIFFERENT content type -> CANCELS!
        let epoch2 = wl.field_epoch;
        wl.on_deactivate();
        wl.on_done(t0 + Duration::from_millis(200), &voice);
        wl.on_activate();
        wl.on_surrounding_text("abc".into(), 1, 1);
        wl.on_content_type(0, 5); // different purpose
        let eff3 = wl.on_done(t0 + Duration::from_millis(240), &voice);
        assert!(!eff3.continued_field);
        assert!(eff3.voice_ended);
        assert_ne!(wl.field_epoch, epoch2);

        // 4) Program gives NO surrounding text: continues ONLY if we mapped/hid popup within 300 ms!
        wl.on_activate();
        wl.on_content_type(0, 0);
        wl.on_done(t0 + Duration::from_millis(300), &voice);
        let epoch3 = wl.field_epoch;

        // Popup mapped at +310 ms -> deactivate/activate at +350 ms continues!
        wl.note_popup_mapped(t0 + Duration::from_millis(310));
        wl.on_deactivate();
        wl.on_done(t0 + Duration::from_millis(330), &voice);
        wl.on_activate();
        wl.on_content_type(0, 0);
        let eff4 = wl.on_done(t0 + Duration::from_millis(350), &voice);
        assert!(eff4.continued_field);
        assert_eq!(wl.field_epoch, epoch3);

        // No popup transition for > 300 ms -> deactivate/activate at +700 ms CANCELS!
        wl.on_deactivate();
        wl.on_done(t0 + Duration::from_millis(680), &voice);
        wl.on_activate();
        wl.on_content_type(0, 0);
        let eff5 = wl.on_done(t0 + Duration::from_millis(700), &voice);
        assert!(!eff5.continued_field);
        assert!(eff5.voice_ended);
        assert_ne!(wl.field_epoch, epoch3);

        // Another field with the SAME non-empty text and no popup transition -> CANCELS!
        wl.on_surrounding_text("0".into(), 1, 1);
        wl.on_done(t0 + Duration::from_millis(720), &voice);
        let epoch_same_text = wl.field_epoch;
        wl.on_deactivate();
        wl.on_done(t0 + Duration::from_millis(740), &voice);
        wl.on_activate();
        wl.on_surrounding_text("0".into(), 1, 1);
        wl.on_content_type(0, 0);
        let eff_same_text = wl.on_done(t0 + Duration::from_millis(760), &voice);
        assert!(!eff_same_text.continued_field);
        assert!(eff_same_text.voice_ended);
        assert_ne!(wl.field_epoch, epoch_same_text);

        // 5) Deactivate with NO activate within 180 ms -> deadline expires and CANCELS!
        let epoch4 = wl.field_epoch;
        wl.on_deactivate();
        wl.on_done(t0 + Duration::from_millis(800), &voice);
        assert!(!wl.expire_deactivate_if_due(t0 + Duration::from_millis(900), &voice));
        assert!(wl.expire_deactivate_if_due(t0 + Duration::from_millis(980), &voice));
        assert_ne!(wl.field_epoch, epoch4);
        assert!(voice.ended_fields().contains(&FieldId::WaylandWlroots(epoch4)));
    }

    #[test]
    fn wlroots_blocks_write_during_deactivate_and_allows_repeated_commits_without_done() {
        let voice = FakeVoice::available();
        let mut wl = WlrootsVoiceState::new();
        let mut host = FakeWlrootsHost::default();
        let t0 = Instant::now();

        // Client activates once and NEVER sends `done` after commits (e.g. Foot / Alacritty / Electron).
        wl.on_activate();
        wl.on_content_type(0, 0);
        wl.on_done(t0, &voice);
        let serial = wl.serial;

        // Deactivate armed: WriteText must NOT commit or report accepted=true!
        wl.on_deactivate();
        wl.on_done(t0 + Duration::from_millis(10), &voice);
        wl.apply_tick(
            VoiceTick {
                dictation: 1,
                bar: None,
                auxiliary_text: None,
                commit: Some(VoiceCommitAction::WriteText {
                    id: 1,
                    text: "不可写入".into(),
                }),
                next_poll: Some(Duration::from_millis(80)),
            },
            &voice,
            &mut host,
        );
        assert!(host.commits.is_empty(), "must not commit after deactivate");
        assert!(
            voice.commit_results().is_empty(),
            "must not mark lost text as written"
        );

        // Harmless activate continues (popup mapped right before deactivate).
        wl.note_popup_mapped(t0 + Duration::from_millis(20));
        wl.on_activate();
        wl.on_content_type(0, 0);
        wl.on_done(t0 + Duration::from_millis(50), &voice);
        let s_stable = wl.serial;
        assert!(s_stable > serial);

        // 1) Plain dictation after typing: multiple commits on the SAME serial succeed
        // without waiting for `done`.
        host.commits.push(("TYPED".into(), s_stable));
        wl.apply_tick(
            VoiceTick {
                dictation: 1,
                bar: None,
                auxiliary_text: None,
                commit: Some(VoiceCommitAction::WriteText {
                    id: 2,
                    text: "普通听写".into(),
                }),
                next_poll: None,
            },
            &voice,
            &mut host,
        );
        assert_eq!(
            host.commits,
            vec![("TYPED".into(), s_stable), ("普通听写".into(), s_stable)]
        );
        assert_eq!(
            voice.commit_results().last(),
            Some(&(wl.field_id(), 2, true))
        );

        // 2) 10 s forced composition rule: TWO separate commits on the SAME serial
        // (step 1a commits composition alone, step 1b writes voice text, no `done` in between).
        host.commits.clear();
        host.composition_open = true;
        wl.apply_tick(
            VoiceTick {
                dictation: 1,
                bar: None,
                auxiliary_text: None,
                commit: Some(VoiceCommitAction::CommitComposition { id: 3 }),
                next_poll: Some(Duration::from_millis(80)),
            },
            &voice,
            &mut host,
        );
        assert_eq!(host.commits, vec![("COMP".into(), s_stable)]);
        assert!(!host.composition_open);

        wl.apply_tick(
            VoiceTick {
                dictation: 1,
                bar: None,
                auxiliary_text: None,
                commit: Some(VoiceCommitAction::WriteText {
                    id: 3,
                    text: "十秒后语音".into(),
                }),
                next_poll: None,
            },
            &voice,
            &mut host,
        );
        assert_eq!(
            host.commits,
            vec![("COMP".into(), s_stable), ("十秒后语音".into(), s_stable)]
        );
        assert_eq!(
            voice.commit_results().last(),
            Some(&(wl.field_id(), 3, true))
        );

        // 3) Composition + shortcut (and waiting finished text from Rule 6) on a client
        // that never echoes `done`: BOTH commits succeed immediately on the same serial!
        host.commits.clear();
        host.composition_open = true;
        let key = LinuxPhysicalKey::new(27, b'r' as u32);
        voice.set_toggle(ToggleOutcome::Handled(VoiceTick {
            dictation: 2,
            bar: Some(sample_listening_frame()),
            auxiliary_text: None,
            commit: Some(VoiceCommitAction::WriteText {
                id: 4,
                text: "旧识别".into(),
            }),
            next_poll: Some(Duration::from_millis(80)),
        }));
        assert!(wl.handle_toggle(key, true, &voice, &mut host));
        assert_eq!(
            host.commits,
            vec![("TOGGLE_COMP".into(), s_stable), ("旧识别".into(), s_stable)]
        );
        assert_eq!(
            voice.commit_results().last(),
            Some(&(wl.field_id(), 4, true))
        );

        // 4) Popup hidden -> 5 s later -> remapped -> deactivate/activate without surrounding
        // text continues dictation.
        let epoch_before = wl.field_epoch;
        wl.note_popup_hidden(t0 + Duration::from_secs(1));
        let t_remap = t0 + Duration::from_secs(6);
        wl.note_popup_mapped(t_remap);
        wl.on_deactivate();
        wl.on_done(t_remap + Duration::from_millis(15), &voice);
        wl.on_activate();
        wl.on_content_type(0, 0);
        let eff = wl.on_done(t_remap + Duration::from_millis(30), &voice);
        assert!(eff.continued_field);
        assert!(!eff.voice_ended);
        assert_eq!(wl.field_epoch, epoch_before);
    }

    // ── Finding 5: KDE Reset cancels voice & fresh password check before write ─

    struct FakeKdeHost {
        has_context: bool,
        active: bool,
        policy_composing: bool,
        engine_enabled: bool,
        composition_open: bool,
        kimpanel_only: bool,
        commits: Vec<String>,
        aux_history: Vec<Option<String>>,
        swallowed: Vec<LinuxPhysicalKey>,
    }

    impl Default for FakeKdeHost {
        fn default() -> Self {
            Self {
                has_context: true,
                active: true,
                policy_composing: true,
                engine_enabled: true,
                composition_open: false,
                kimpanel_only: false,
                commits: Vec::new(),
                aux_history: Vec::new(),
                swallowed: Vec::new(),
            }
        }
    }

    impl KdeVoiceHost for FakeKdeHost {
        fn has_context(&self) -> bool {
            self.has_context
        }
        fn active(&self) -> bool {
            self.active
        }
        fn policy_composing(&self) -> bool {
            self.policy_composing
        }
        fn engine_enabled(&self) -> bool {
            self.engine_enabled
        }
        fn has_open_composition(&self) -> bool {
            self.composition_open
        }
        fn uses_kimpanel_only(&self) -> bool {
            self.kimpanel_only
        }
        fn commit_composition_alone(&mut self) {
            self.composition_open = false;
            self.commits.push("COMP".into());
        }
        fn commit_toggle_composition(&mut self) {
            self.composition_open = false;
            self.commits.push("TOGGLE_COMP".into());
        }
        fn commit_voice_text(&mut self, text: &str) -> bool {
            self.commits.push(text.to_owned());
            true
        }
        fn sync_kimpanel_aux(&mut self, text: Option<String>) {
            self.aux_history.push(text);
        }
        fn sync_voice_bar(&mut self, _: bool, _: bool) {}
        fn record_swallowed(&mut self, key: LinuxPhysicalKey) {
            self.swallowed.push(key);
        }
    }

    #[test]
    fn finding5_kde_reset_and_sensitive_before_write_cancel_without_writing() {
        let voice = FakeVoice::available();
        let mut kde = KdeVoiceState::new();
        let mut host = FakeKdeHost::default();
        let f1 = kde.field_id();

        // KDE Reset calls end_field -> cancels dictation and rotates field_epoch.
        assert!(kde.end_field(&voice));
        assert_eq!(voice.ended_fields(), vec![f1]);
        assert_ne!(kde.field_id(), f1);

        // Rule 4: if field turned into a password field before WriteText, write nothing and cancel!
        host.policy_composing = false;
        let f2 = kde.field_id();
        kde.apply_tick(
            VoiceTick {
                dictation: 1,
                bar: None,
                auxiliary_text: None,
                commit: Some(VoiceCommitAction::WriteText {
                    id: 9,
                    text: "机密语音".into(),
                }),
                next_poll: None,
            },
            &voice,
            &mut host,
        );
        assert!(host.commits.is_empty());
        assert!(voice.ended_fields().contains(&f2));
    }

    // ── Findings 6, 8, 9, 10: X11 client window kill, swallowed key, monitor cache

    #[test]
    fn finding8_and_9_x11_client_and_focus_window_destroy_set_ic_values_and_masks() {
        let voice = FakeVoice::available();
        let mut x11 = X11VoiceState::default();
        let swallowed = SwallowedAiKeys::default();
        let key = LinuxPhysicalKey::new(27, b'r' as u32);
        let field = FieldId::X11 {
            client_win: 0x1234,
            focus_win: 0x5678,
            im_id: 1,
            ic_id: 1,
            seq: 1,
        };

        // Finding 9: when toggle is Ignored (daemon disabled), key is NOT swallowed and owner NOT set.
        assert!(x11.handle_toggle(field, key, &swallowed, false, &voice).is_none());
        assert_eq!(x11.owner_field, None);
        assert!(
            !swallowed.take_release(key, None),
            "key release must NOT be swallowed when voice ignored toggle"
        );

        // When toggle is Handled, key IS swallowed and owner IS set.
        voice.set_toggle(ToggleOutcome::Handled(VoiceTick {
            dictation: 1,
            bar: Some(sample_listening_frame()),
            auxiliary_text: None,
            commit: None,
            next_poll: Some(Duration::from_millis(80)),
        }));
        assert!(x11.handle_toggle(field, key, &swallowed, true, &voice).is_some());
        assert_eq!(x11.owner_field, Some(field));
        assert!(swallowed.take_release(key, None));

        // Same IC, same focus_win -> Reposition (does not cancel).
        assert_eq!(
            x11.on_set_ic_values(0x1234, 0x5678, 1, 1, &voice),
            X11SetIcValuesAction::Reposition
        );
        assert_eq!(x11.owner_field, Some(field));

        // Two-window program sharing an XIC switches focus_win via XIM_SET_IC_VALUES -> ends dictation!
        assert_eq!(
            x11.on_set_ic_values(0x1234, 0x5679, 1, 1, &voice),
            X11SetIcValuesAction::EndedField
        );
        assert_eq!(x11.owner_field, None);
        assert_eq!(voice.ended_fields(), vec![field]);

        // Re-start dictation on (client_win=0x1234, focus_win=0x5678):
        // DestroyNotify on focus_win (Window 1 closed while XIM connection lives) cancels immediately!
        x11.owner_field = Some(field);
        assert!(!x11.on_window_destroyed(0x9999, &voice));
        assert_eq!(x11.owner_field, Some(field));
        assert!(x11.on_window_destroyed(0x5678, &voice));
        assert_eq!(x11.owner_field, None);

        // DestroyNotify on client_win (full process kill -9) also cancels immediately!
        x11.owner_field = Some(field);
        assert!(x11.on_window_destroyed(0x1234, &voice));
        assert_eq!(x11.owner_field, None);

        // Finding 7: watch adds STRUCTURE_NOTIFY preserving prior mask and restores exact prior mask.
        const STRUCTURE_NOTIFY: u32 = 0x20000;
        const PROPERTY_CHANGE: u32 = 0x400000;
        let masks = std::cell::RefCell::new(std::collections::HashMap::from([
            (0x1234u32, PROPERTY_CHANGE),
            (0x5678u32, 0u32),
            (0x7777u32, STRUCTURE_NOTIFY | PROPERTY_CHANGE),
        ]));
        let mut watches = X11WindowWatchState::default();
        watches.watch_windows(
            &[0x1234, 0x5678, 0x5678, 0x7777],
            STRUCTURE_NOTIFY,
            |w| masks.borrow().get(&w).copied(),
            |w, m| {
                masks.borrow_mut().insert(w, m);
            },
        );
        assert_eq!(masks.borrow()[&0x1234], PROPERTY_CHANGE | STRUCTURE_NOTIFY);
        assert_eq!(masks.borrow()[&0x5678], STRUCTURE_NOTIFY);
        assert_eq!(masks.borrow()[&0x7777], STRUCTURE_NOTIFY | PROPERTY_CHANGE);
        assert_eq!(watches.watched(), &[(0x1234, PROPERTY_CHANGE), (0x5678, 0)]);

        // Restore skipping destroyed 0x5678 restores 0x1234 and leaves 0x7777 untouched.
        watches.restore_all(Some(0x5678), |w, m| {
            masks.borrow_mut().insert(w, m);
        });
        assert_eq!(masks.borrow()[&0x1234], PROPERTY_CHANGE);
        assert_eq!(masks.borrow()[&0x7777], STRUCTURE_NOTIFY | PROPERTY_CHANGE);
        assert!(watches.watched().is_empty());
    }

    #[test]
    fn finding6_backend_guard_cancels_backend_on_exit() {
        let voice = FakeVoice::available();
        {
            let v = voice.clone();
            let _guard = BackendVoiceGuard::new(move || {
                v.end_backend(BackendKind::GnomeIbus);
            });
            assert!(voice.ended_backends().is_empty());
        }
        assert_eq!(voice.ended_backends(), vec![BackendKind::GnomeIbus]);
    }

    #[test]
    fn finding7_ibus_only_hides_voice_on_dismissed_error_and_plans_aux_cleanly() {
        assert!(!should_hide_voice_on_key(false));
        assert!(should_hide_voice_on_key(true));

        let gnome_plan = plan_ibus_ui(
            &VoiceTick {
                dictation: 1,
                bar: Some(sample_listening_frame()),
                auxiliary_text: Some("🎤 测试".into()),
                commit: None,
                next_poll: Some(Duration::from_millis(16)),
            },
            false,
        );
        assert_eq!(gnome_plan.aux_text.as_deref(), Some("🎤 测试"));
        assert!(gnome_plan.force_system_aux);
        assert!(gnome_plan.show_overlay.is_none());
    }

    #[test]
    fn finding10_monitor_cache_queries_once_on_appear_and_move_not_per_frame() {
        let mut cache = VoiceMonitorCache::default();
        let mut queries = 0usize;
        let rect = CachedMonitorRect {
            x: 0,
            y: 0,
            width: 1920,
            height: 1080,
        };

        // Bar appears -> queries once.
        let r1 = cache.get_or_query((100, 200), false, || {
            queries += 1;
            rect
        });
        assert_eq!(r1, rect);
        assert_eq!(queries, 1);

        // 60 subsequent animation frames at same anchor -> ZERO queries.
        for _ in 0..60 {
            let r = cache.get_or_query((100, 200), true, || {
                queries += 1;
                rect
            });
            assert_eq!(r, rect);
        }
        assert_eq!(queries, 1);

        // Caret moves -> queries once.
        let _ = cache.get_or_query((320, 440), true, || {
            queries += 1;
            rect
        });
        assert_eq!(queries, 2);

        // Bar hides and re-appears at same anchor -> queries once.
        cache.invalidate();
        let _ = cache.get_or_query((320, 440), false, || {
            queries += 1;
            rect
        });
        assert_eq!(queries, 3);
    }

    #[test]
    fn finding9_and_3_wlroots_and_kde_handle_toggle_swallow_only_when_handled_and_separate_serials() {
        let voice = FakeVoice::available();
        let mut wl = WlrootsVoiceState::new();
        let mut host = FakeWlrootsHost {
            policy_composing: false, // password field -> Ignored!
            ..FakeWlrootsHost::default()
        };
        let t0 = Instant::now();
        wl.on_activate();
        wl.on_done(t0, &voice);

        let key = LinuxPhysicalKey::new(27, b'r' as u32);
        let swallowed_wl = SwallowedAiKeys::default();
        assert!(!wl.handle_toggle(key, true, &voice, &mut host));
        assert!(!swallowed_wl.take_release(key, None));

        // Now normal field with open composition AND waiting finished text (Rule 6):
        // toggle commits composition and WriteText both on the current serial without needing `done`.
        host.policy_composing = true;
        host.composition_open = true;
        let s_before = wl.serial;
        voice.set_toggle(ToggleOutcome::Handled(VoiceTick {
            dictation: 1,
            bar: Some(sample_listening_frame()),
            auxiliary_text: None,
            commit: Some(VoiceCommitAction::WriteText {
                id: 5,
                text: "旧识别".into(),
            }),
            next_poll: Some(Duration::from_millis(80)),
        }));
        assert!(wl.handle_toggle(key, true, &voice, &mut host));
        assert_eq!(
            host.commits,
            vec![("TOGGLE_COMP".into(), s_before), ("旧识别".into(), s_before)]
        );
        assert_eq!(voice.commit_results(), vec![(wl.field_id(), 5, true)]);

        // Popup hidden grace: hiding popup within 300 ms also allows continuation without surrounding text.
        wl.note_popup_hidden(t0 + Duration::from_millis(20));
        wl.on_deactivate();
        wl.on_done(t0 + Duration::from_millis(40), &voice);
        wl.on_activate();
        let eff = wl.on_done(t0 + Duration::from_millis(60), &voice);
        assert!(eff.continued_field);

        // KDE handle_toggle: Ignored does not swallow; Handled commits toggle composition and swallows.
        let mut kde = KdeVoiceState::new();
        let mut kde_host = FakeKdeHost {
            policy_composing: false,
            ..FakeKdeHost::default()
        };
        assert!(!kde.handle_toggle(key, true, &voice, &mut kde_host));
        assert!(kde_host.commits.is_empty());

        kde_host.policy_composing = true;
        kde_host.composition_open = true;
        voice.set_toggle(ToggleOutcome::Handled(VoiceTick {
            dictation: 1,
            bar: Some(sample_listening_frame()),
            auxiliary_text: Some("🎤 测试".into()),
            commit: None,
            next_poll: Some(Duration::from_millis(80)),
        }));
        assert!(kde.handle_toggle(key, true, &voice, &mut kde_host));
        assert_eq!(kde_host.commits, vec!["TOGGLE_COMP"]);
    }

    #[test]
    fn x11_apply_tick_two_step_commit_and_focus_in_cancels_other_field() {
        struct FakeX11Host {
            engine_enabled: bool,
            composition_open: bool,
            commits: Vec<String>,
            bars_shown: usize,
            bars_hidden: usize,
        }
        impl X11VoiceHost for FakeX11Host {
            fn engine_enabled(&self) -> bool {
                self.engine_enabled
            }
            fn has_open_composition(&self) -> bool {
                self.composition_open
            }
            fn commit_composition_alone(&mut self) {
                self.composition_open = false;
                self.commits.push("COMP".into());
            }
            fn commit_voice_text(&mut self, text: &str) -> bool {
                self.commits.push(text.to_owned());
                true
            }
            fn show_voice_bar(&mut self, _: &VoiceBarFrame) {
                self.bars_shown += 1;
            }
            fn hide_voice_bar(&mut self) {
                self.bars_hidden += 1;
            }
        }

        let voice = FakeVoice::available();
        let mut x11 = X11VoiceState::default();
        let mut host = FakeX11Host {
            engine_enabled: true,
            composition_open: true,
            commits: Vec::new(),
            bars_shown: 0,
            bars_hidden: 0,
        };
        let f1 = FieldId::X11 {
            client_win: 10,
            focus_win: 11,
            im_id: 1,
            ic_id: 1,
            seq: 1,
        };
        let f2 = FieldId::X11 {
            client_win: 20,
            focus_win: 21,
            im_id: 1,
            ic_id: 2,
            seq: 2,
        };
        x11.owner_field = Some(f1);

        // Step 1a: CommitComposition alone.
        x11.apply_tick(
            VoiceTick {
                dictation: 1,
                bar: None,
                auxiliary_text: None,
                commit: Some(VoiceCommitAction::CommitComposition { id: 1 }),
                next_poll: Some(Duration::from_millis(80)),
            },
            &voice,
            &mut host,
        );
        assert_eq!(host.commits, vec!["COMP"]);
        assert!(!host.composition_open);

        // Step 1b: WriteText writes voice text and reports accepted.
        x11.apply_tick(
            VoiceTick {
                dictation: 1,
                bar: Some(sample_listening_frame()),
                auxiliary_text: None,
                commit: Some(VoiceCommitAction::WriteText {
                    id: 1,
                    text: "X11识别".into(),
                }),
                next_poll: None,
            },
            &voice,
            &mut host,
        );
        assert_eq!(host.commits, vec!["COMP", "X11识别"]);
        assert_eq!(voice.commit_results(), vec![(f1, 1, true)]);
        assert_eq!(host.bars_shown, 1);

        // Focus into another field forwards on_focus_in cleanly.
        assert!(!x11.on_focus_in(f2, &voice));
    }

    #[test]
    fn two_empty_fields_cancel_without_popup_grace_and_continue_with_it() {
        let voice = FakeVoice::available();
        let mut wl = WlrootsVoiceState::new();
        let t0 = Instant::now();

        // Activate Window A's empty input field: surrounding ("", 0, 0).
        wl.on_activate();
        wl.on_surrounding_text(String::new(), 0, 0);
        wl.on_content_type(0, 0);
        wl.on_done(t0, &voice);
        let epoch_a = wl.field_epoch;

        // Switch focus to Window B's empty input field within 180 ms (NO popup transition):
        // empty ("", 0, 0) says as little as None -> MUST cancel and rotate field_epoch!
        wl.on_deactivate();
        wl.on_done(t0 + Duration::from_millis(20), &voice);
        wl.on_activate();
        wl.on_surrounding_text(String::new(), 0, 0);
        wl.on_content_type(0, 0);
        let eff_switch = wl.on_done(t0 + Duration::from_millis(60), &voice);
        assert!(
            !eff_switch.continued_field,
            "switching between two empty fields without a popup transition must not continue dictation"
        );
        assert!(eff_switch.voice_ended);
        assert_ne!(wl.field_epoch, epoch_a);

        // Same empty field when deactivate+activate happens inside one done (no popup transition): MUST cancel!
        let epoch_b = wl.field_epoch;
        wl.on_deactivate();
        wl.on_activate();
        wl.on_surrounding_text(String::new(), 0, 0);
        wl.on_content_type(0, 0);
        let eff_single_done = wl.on_done(t0 + Duration::from_millis(120), &voice);
        assert!(!eff_single_done.continued_field);
        assert!(eff_single_done.voice_ended);
        assert_ne!(wl.field_epoch, epoch_b);

        // Own popup transition within WLROOTS_POPUP_GRACE on an empty field -> CONTINUES!
        let epoch_c = wl.field_epoch;
        wl.note_popup_mapped(t0 + Duration::from_millis(150));
        wl.on_deactivate();
        wl.on_done(t0 + Duration::from_millis(170), &voice);
        wl.on_activate();
        wl.on_surrounding_text(String::new(), 0, 0);
        wl.on_content_type(0, 0);
        let eff_popup = wl.on_done(t0 + Duration::from_millis(200), &voice);
        assert!(
            eff_popup.continued_field,
            "own popup transition within WLROOTS_POPUP_GRACE must continue empty field"
        );
        assert!(!eff_popup.voice_ended);
        assert_eq!(wl.field_epoch, epoch_c);

        // Expired popup transition (> 300 ms ago) on an empty field -> CANCELS!
        wl.on_deactivate();
        wl.on_done(t0 + Duration::from_millis(600), &voice);
        wl.on_activate();
        wl.on_surrounding_text(String::new(), 0, 0);
        wl.on_content_type(0, 0);
        let eff_expired = wl.on_done(t0 + Duration::from_millis(620), &voice);
        assert!(!eff_expired.continued_field);
        assert!(eff_expired.voice_ended);
        assert_ne!(wl.field_epoch, epoch_c);
    }

    #[test]
    fn finding5_voice_ticker_slot_restarts_when_old_ticker_is_exiting_or_older_dictation() {
        let mut slot: VoiceTickerSlot<&'static str> = VoiceTickerSlot::default();

        // Dictation 1 starts ticker T1.
        assert!(slot.needs_spawn(1, |_| false));
        let t1 = slot.reserve_token();
        assert_eq!(slot.install(t1, 1, "T1"), None);
        assert!(!slot.needs_spawn(1, |_| false));
        assert!(slot.is_current(t1));

        // T1 observes next_poll == None and marks itself exiting BEFORE awaiting commit_text().
        slot.mark_exiting(t1);
        // Same dictation (e.g. Esc fade-out) or new dictation 2 MUST spawn a fresh ticker!
        assert!(slot.needs_spawn(1, |_| false));
        assert!(slot.needs_spawn(2, |_| false));

        // Dictation 2 installs T2 while T1 is still on its way out; T1 is NOT aborted mid-commit.
        let t2 = slot.reserve_token();
        assert_eq!(slot.install(t2, 2, "T2"), None);
        assert!(!slot.is_current(t1));
        assert!(slot.is_current(t2));

        // When T1 finally exits and calls finish(t1), T2 stays installed untouched!
        slot.finish(t1);
        assert!(slot.is_current(t2));
        assert!(!slot.needs_spawn(2, |_| false));

        // Dictation 3 arrives while T2 is still sleeping (non-exiting): spawns T3 and returns T2 to abort.
        assert!(slot.needs_spawn(3, |_| false));
        let t3 = slot.reserve_token();
        assert_eq!(slot.install(t3, 3, "T3"), Some("T2"));
        assert!(slot.is_current(t3));

        // Explicit stop via take() removes T3 and makes slot empty again.
        assert_eq!(slot.take(), Some("T3"));
        assert!(!slot.is_current(t3));
        assert!(slot.needs_spawn(3, |_| false));
    }

    #[test]
    fn menu_toggle_never_swallows_keys_commits_open_composition_and_honors_gates() {
        let voice = FakeVoice::available();

        // 1) wlroots menu toggle: commits open composition and records NO swallowed key.
        let mut wl = WlrootsVoiceState::new();
        let mut wl_host = FakeWlrootsHost {
            composition_open: true,
            ..FakeWlrootsHost::default()
        };
        let t0 = Instant::now();
        wl.on_activate();
        wl.on_done(t0, &voice);
        let serial = wl.serial;
        voice.set_toggle(ToggleOutcome::Handled(VoiceTick {
            dictation: 1,
            bar: Some(sample_listening_frame()),
            auxiliary_text: None,
            commit: None,
            next_poll: Some(Duration::from_millis(80)),
        }));
        assert!(wl.handle_menu_toggle(1_000, true, &voice, &mut wl_host));
        assert!(
            wl_host.swallowed.is_empty(),
            "menu click has no physical key and must not swallow any key"
        );
        assert_eq!(wl_host.commits, vec![("TOGGLE_COMP".into(), serial)]);
        assert!(wl.voice_bar.is_some());

        // Password field rejects menu toggle without committing composition.
        wl_host.commits.clear();
        wl_host.policy_composing = false;
        wl_host.composition_open = true;
        assert!(!wl.handle_menu_toggle(1_000, true, &voice, &mut wl_host));
        assert!(wl_host.commits.is_empty());
        assert!(wl_host.swallowed.is_empty());

        // 2) KDE menu toggle: commits open composition and records NO swallowed key.
        let mut kde = KdeVoiceState::new();
        let mut kde_host = FakeKdeHost {
            composition_open: true,
            ..FakeKdeHost::default()
        };
        voice.set_toggle(ToggleOutcome::Handled(VoiceTick {
            dictation: 2,
            bar: Some(sample_listening_frame()),
            auxiliary_text: None,
            commit: None,
            next_poll: Some(Duration::from_millis(80)),
        }));
        assert!(kde.handle_menu_toggle(1_000, true, &voice, &mut kde_host));
        assert!(kde_host.swallowed.is_empty());
        assert_eq!(kde_host.commits, vec!["TOGGLE_COMP"]);

        // Disabled engine ignores KDE menu toggle without committing.
        kde_host.commits.clear();
        kde_host.engine_enabled = false;
        kde_host.composition_open = true;
        assert!(!kde.handle_menu_toggle(1_000, true, &voice, &mut kde_host));
        assert!(kde_host.commits.is_empty());

        // 3) X11 menu toggle sets owner only when handled and never touches SwallowedAiKeys.
        let mut x11 = X11VoiceState::default();
        let x11_field = FieldId::X11 {
            client_win: 10,
            focus_win: 11,
            im_id: 1,
            ic_id: 1,
            seq: 1,
        };
        assert!(x11.handle_menu_toggle(x11_field, 1_000, false, &voice).is_none());
        assert_eq!(x11.owner_field, None);
        voice.set_toggle(ToggleOutcome::Handled(VoiceTick {
            dictation: 3,
            bar: Some(sample_listening_frame()),
            auxiliary_text: None,
            commit: None,
            next_poll: Some(Duration::from_millis(80)),
        }));
        assert!(x11.handle_menu_toggle(x11_field, 1_000, true, &voice).is_some());
        assert_eq!(x11.owner_field, Some(x11_field));

        // 4) IBus / GNOME menu toggle honors password & disabled gates without swallowing any key.
        let ibus_field = FieldId::IbusContext(7);
        assert!(
            handle_ibus_voice_toggle_without_key(ibus_field, 1_000, false, true, &voice).is_none()
        );
        assert!(
            handle_ibus_voice_toggle_without_key(ibus_field, 1_000, true, false, &voice).is_none()
        );
        voice.set_toggle(ToggleOutcome::Handled(VoiceTick::idle()));
        assert!(
            handle_ibus_voice_toggle_without_key(ibus_field, 1_000, true, true, &voice).is_some()
        );

        // Missing helper returns None across all menu toggles.
        let unavailable = FakeVoice::default();
        assert!(
            handle_ibus_voice_toggle_without_key(ibus_field, 1_000, true, true, &unavailable)
                .is_none()
        );
        assert!(x11.handle_menu_toggle(x11_field, 1_000, true, &unavailable).is_none());
    }

    #[test]
    fn voice_menu_request_file_clock_rules_single_claim_and_hardening() {
        use std::os::unix::fs::PermissionsExt;

        let base = std::env::temp_dir().join(format!(
            "keytao-voice-menu-req-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();

        // Failed clock = no click (publish fails and writes nothing; claim returns None).
        assert!(publish_voice_menu_request_in(&base, None).is_err());
        assert!(!base
            .join(VOICE_MENU_REQUEST_DIR)
            .join(VOICE_MENU_REQUEST_FILE)
            .exists());

        // Publish at t = 10_000 -> stores clicked_at_ms = 10_000, dir is 0700.
        let clicked = publish_voice_menu_request_in(&base, Some(10_000)).unwrap();
        assert_eq!(clicked, 10_000);
        let dir_meta = fs::symlink_metadata(base.join(VOICE_MENU_REQUEST_DIR)).unwrap();
        assert_eq!(dir_meta.permissions().mode() & 0o7777, 0o700);

        // Failed clock on claim returns None and does not claim the click.
        assert_eq!(claim_voice_menu_request_in(&base, None), None);

        // Exactly one claimant succeeds even at the exact 3-second boundary.
        assert_eq!(claim_voice_menu_request_in(&base, Some(13_000)), Some(10_000));
        assert_eq!(
            claim_voice_menu_request_in(&base, Some(13_000)),
            None,
            "a second backend must never claim the same request"
        );

        // Past 3 seconds (13_001) expires silently and removes the request file.
        publish_voice_menu_request_in(&base, Some(10_000)).unwrap();
        assert_eq!(claim_voice_menu_request_in(&base, Some(13_001)), None);
        assert!(!base
            .join(VOICE_MENU_REQUEST_DIR)
            .join(VOICE_MENU_REQUEST_FILE)
            .exists());

        // L3: future / pre-reboot timestamp (clicked > now) is rejected.
        publish_voice_menu_request_in(&base, Some(86_400_000)).unwrap();
        assert_eq!(
            claim_voice_menu_request_in(&base, Some(10_000)),
            None,
            "future / pre-reboot request must never be claimed"
        );

        // Concurrent claimants: across 8 threads, exactly 1 wins.
        publish_voice_menu_request_in(&base, Some(20_000)).unwrap();
        let barrier = Arc::new(std::sync::Barrier::new(8));
        let mut handles = Vec::new();
        for _ in 0..8 {
            let b = Arc::clone(&barrier);
            let dir = base.clone();
            handles.push(std::thread::spawn(move || {
                b.wait();
                claim_voice_menu_request_in(&dir, Some(20_500)).is_some()
            }));
        }
        let winners = handles
            .into_iter()
            .map(|h| h.join().unwrap())
            .filter(|&won| won)
            .count();
        assert_eq!(winners, 1, "exactly one backend may claim a menu click");

        // Symlink in place of keytao-voice directory is rejected.
        let sym_base = base.join("sym-test");
        let outside = base.join("outside");
        fs::create_dir_all(&sym_base).unwrap();
        fs::create_dir_all(&outside).unwrap();
        std::os::unix::fs::symlink(&outside, sym_base.join(VOICE_MENU_REQUEST_DIR)).unwrap();
        assert!(publish_voice_menu_request_in(&sym_base, Some(30_000)).is_err());
        assert_eq!(claim_voice_menu_request_in(&sym_base, Some(30_000)), None);

        // S1: empty directory leftover owned by us at keytao-voice/request is removed.
        let req_path = base
            .join(VOICE_MENU_REQUEST_DIR)
            .join(VOICE_MENU_REQUEST_FILE);
        fs::create_dir(&req_path).unwrap();
        assert_eq!(claim_voice_menu_request_in(&base, Some(40_000)), None);
        assert_eq!(
            publish_voice_menu_request_in(&base, Some(40_000)).unwrap(),
            40_000
        );
        assert_eq!(claim_voice_menu_request_in(&base, Some(40_500)), Some(40_000));

        // S1: non-empty directory leftover at keytao-voice/request is NOT removed.
        fs::create_dir(&req_path).unwrap();
        fs::write(req_path.join("keep"), b"x").unwrap();
        assert!(publish_voice_menu_request_in(&base, Some(41_000)).is_err());
        assert!(req_path.join("keep").exists());
        let _ = fs::remove_dir_all(&req_path);

        // S6: colliding temp file name retries on AlreadyExists and succeeds.
        let next_seq = VOICE_REQUEST_FILE_SEQ.load(Ordering::Relaxed);
        let colliding = base.join(format!(
            ".keytao-voice-req.{}.{next_seq}.tmp",
            std::process::id()
        ));
        fs::write(&colliding, b"stale").unwrap();
        assert_eq!(
            publish_voice_menu_request_in(&base, Some(42_000)).unwrap(),
            42_000
        );
        assert_eq!(claim_voice_menu_request_in(&base, Some(42_100)), Some(42_000));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn focus_settle_gate_waits_for_password_field_and_claims_immediately_when_already_focused() {
        let t0 = Instant::now();
        let mut gate = MenuVoiceGate::default();

        // Idle focus change does nothing and sets no timer.
        assert!(!gate.on_focus_in(t0));
        assert_eq!(gate.decision(t0, true), MenuClaimDecision::Idle);
        assert_eq!(gate.poll_timeout_ms(t0, true), -1);

        // Exception: field already had settled focus when click came -> claim at once.
        let t_click = t0 + Duration::from_millis(100);
        gate.on_click_notified(t_click);
        assert_eq!(gate.decision(t_click, true), MenuClaimDecision::ClaimNow);
        gate.finish_claim_attempt();
        assert_eq!(gate.decision(t_click, true), MenuClaimDecision::Idle);
        assert_eq!(gate.poll_timeout_ms(t_click, true), -1);

        // L2: click arrives while unfocused -> focus_in arrives -> must wait 50 ms.
        gate.on_focus_out();
        let t1 = t_click + Duration::from_millis(100);
        gate.on_click_notified(t1);
        assert_eq!(gate.decision(t1, true), MenuClaimDecision::Idle);
        assert_eq!(gate.poll_timeout_ms(t1, false), -1);

        // Password field focuses at t1 + 20 ms with default composing=true, then
        // SetContentType(PASSWORD) arrives 15 ms later (before 50 ms settle).
        let t_focus = t1 + Duration::from_millis(20);
        assert!(gate.on_focus_in(t_focus));
        assert_eq!(
            gate.decision(t_focus, true),
            MenuClaimDecision::Wait(Duration::from_millis(50))
        );
        assert_eq!(gate.poll_timeout_ms(t_focus, true), 50);

        let t_pw = t_focus + Duration::from_millis(15);
        assert_eq!(gate.decision(t_pw, false), MenuClaimDecision::Idle);
        assert_eq!(gate.poll_timeout_ms(t_pw, false), -1);
        assert_eq!(
            gate.decision(t_focus + Duration::from_millis(60), false),
            MenuClaimDecision::Idle
        );

        // Focus moves to a normal field at t_pw + 10 ms -> resets 50 ms settle window.
        let t_normal = t_pw + Duration::from_millis(10);
        assert!(gate.on_focus_in(t_normal));
        assert_eq!(
            gate.decision(t_normal + Duration::from_millis(49), true),
            MenuClaimDecision::Wait(Duration::from_millis(1))
        );
        assert_eq!(
            gate.decision(t_normal + Duration::from_millis(50), true),
            MenuClaimDecision::ClaimNow
        );
        gate.finish_claim_attempt();

        // Waiting click expires silently after 3 seconds.
        gate.on_focus_out();
        let t2 = t_normal + Duration::from_secs(1);
        gate.on_click_notified(t2);
        assert!(gate.has_waiting_click(t2 + Duration::from_millis(2999)));
        assert!(!gate.has_waiting_click(t2 + Duration::from_secs(3)));
        assert!(!gate.on_focus_in(t2 + Duration::from_secs(3)));
    }

    #[test]
    fn two_waiting_backends_claim_one_click_only_once_and_both_clear_waiting_state() {
        let base = std::env::temp_dir().join(format!(
            "keytao-two-backends-claim-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();

        let t0 = Instant::now();
        let mut backend_a = MenuVoiceGate::default();
        let mut backend_b = MenuVoiceGate::default();
        backend_a.on_focus_in(t0);
        backend_b.on_focus_in(t0);

        let t1 = t0 + Duration::from_millis(100);
        publish_voice_menu_request_in(&base, Some(50_000)).unwrap();
        backend_a.on_click_notified(t1);
        backend_b.on_click_notified(t1);

        assert_eq!(backend_a.decision(t1, true), MenuClaimDecision::ClaimNow);
        let claimed_a = claim_voice_menu_request_in(&base, Some(50_010));
        backend_a.finish_claim_attempt();
        assert_eq!(claimed_a, Some(50_000));

        assert_eq!(backend_b.decision(t1, true), MenuClaimDecision::ClaimNow);
        let claimed_b = claim_voice_menu_request_in(&base, Some(50_010));
        backend_b.finish_claim_attempt();
        assert_eq!(claimed_b, None);

        // Both backends cleared their local waiting state (no further syscalls).
        assert!(!backend_a.has_waiting_click(t1));
        assert!(!backend_b.has_waiting_click(t1));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn descriptor_error_drops_fd_and_poll_loop_does_not_spin() {
        // Create a pipe and immediately close its read end to get a guaranteed POLLNVAL fd.
        let mut fds = [0i32; 2];
        assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
        let bad_fd = fds[0];
        unsafe {
            libc::close(fds[0]);
            libc::close(fds[1]);
        }

        let mut aux_fd = Some(bad_fd);
        let mut iterations = 0usize;
        let mut dropped = false;
        while let Some(fd) = aux_fd {
            iterations += 1;
            assert!(iterations <= 2, "poll loop must drop bad fd instead of spinning");
            let mut pfd = libc::pollfd {
                fd,
                events: libc::POLLIN,
                revents: 0,
            };
            let ready = unsafe { libc::poll(&mut pfd, 1, 0) };
            assert!(ready > 0);
            match classify_poll_revents(pfd.revents) {
                PollFdStatus::Error => {
                    aux_fd = None;
                    dropped = true;
                }
                PollFdStatus::Readable | PollFdStatus::Idle => {
                    panic!("expected Error for closed fd, got revents={:#x}", pfd.revents);
                }
            }
        }
        assert!(dropped);
        assert_eq!(iterations, 1);
        assert_eq!(classify_poll_revents(0), PollFdStatus::Idle);
        assert_eq!(classify_poll_revents(libc::POLLIN), PollFdStatus::Readable);
        assert_eq!(
            classify_poll_revents(libc::POLLIN | libc::POLLHUP),
            PollFdStatus::Error
        );
        assert_eq!(classify_poll_revents(libc::POLLERR), PollFdStatus::Error);
    }

    #[test]
    fn parse_inotify_voice_events_counts_only_moved_to_and_flags_ignored() {
        fn encode_event(mask: u32, name: &[u8]) -> Vec<u8> {
            let mut v = Vec::new();
            v.extend_from_slice(&1i32.to_ne_bytes());
            v.extend_from_slice(&mask.to_ne_bytes());
            v.extend_from_slice(&0u32.to_ne_bytes());
            v.extend_from_slice(&(name.len() as u32).to_ne_bytes());
            v.extend_from_slice(name);
            v
        }

        // IN_MOVED_FROM / IN_DELETE do not count as a click.
        let mut buf = encode_event(0x0000_0040, b"request\0");
        assert_eq!(
            parse_inotify_voice_events(&buf),
            InotifyVoiceEvents {
                clicked: false,
                ignored: false,
            }
        );

        // IN_MOVED_TO counts as a click; IN_IGNORED flags re-subscribe.
        buf.extend_from_slice(&encode_event(INOTIFY_MOVED_TO, b"request\0"));
        buf.extend_from_slice(&encode_event(INOTIFY_IGNORED, b""));
        assert_eq!(
            parse_inotify_voice_events(&buf),
            InotifyVoiceEvents {
                clicked: true,
                ignored: true,
            }
        );
    }

    #[test]
    fn x11_window_has_focus_checks_existence_and_ancestor_or_descendant() {
        // Window tree: root(5) -> top(10) -> client(20) -> focus(30) -> proxy(40)
        //              root(5) -> other_app(90)
        let parents = |w: u32| -> Option<u32> {
            match w {
                10 => Some(5),
                20 => Some(10),
                30 => Some(20),
                40 => Some(30),
                90 => Some(5),
                _ => None, // destroyed / missing
            }
        };
        // Exact match, descendant focus-proxy, and ancestor top-level window all pass.
        assert!(x11_window_has_focus(30, 20, 30, 5, parents));
        assert!(x11_window_has_focus(30, 20, 20, 5, parents));
        assert!(x11_window_has_focus(30, 20, 40, 5, parents));
        assert!(x11_window_has_focus(30, 20, 10, 5, parents));
        // Unrelated window, root, NONE, PointerRoot(1), or destroyed focus_win all fail.
        assert!(!x11_window_has_focus(30, 20, 90, 5, parents));
        assert!(!x11_window_has_focus(30, 20, 5, 5, parents));
        assert!(!x11_window_has_focus(30, 20, 1, 5, parents));
        assert!(!x11_window_has_focus(30, 20, 0, 5, parents));
        assert!(!x11_window_has_focus(999, 20, 20, 5, parents));
    }
}
