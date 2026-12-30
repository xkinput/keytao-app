//! Pure, deterministic voice-dictation client state machine for the Windows TSF DLL.
//!
//! Covers session-bound polling, ack-after-write idempotency keyed by
//! `(connection_id, dictation_id)`, lost answers, two-step open-composition
//! commit (Amendment 1 rule 1), refusal retries for 10 s from the first write
//! attempt, field identity + 300 ms unknown-field cancel (Amendment 1 rule 3),
//! Esc swallowing without modifiers, error dismissal on next key, and old
//! server `Unsupported` fallback.

use std::{
    collections::VecDeque,
    time::{Duration, Instant},
};

use keytao_ime_ipc::{VoicePhase, VoiceView};

pub(crate) const VOICE_POLL_INTERVAL_MS: u32 = 33;
pub(crate) const VOICE_ANIM_INTERVAL_MS: u32 = 16;
pub(crate) const VOICE_COMMIT_TIMEOUT: Duration = Duration::from_secs(10);
pub(crate) const VOICE_FIELD_UNKNOWN_TIMEOUT: Duration = Duration::from_millis(300);
pub(crate) const VOICE_REQUEST_TIMEOUT: Duration = Duration::from_secs(2);
pub(crate) const VOICE_START_ESC_TIMEOUT: Duration = VOICE_REQUEST_TIMEOUT;
pub(crate) const VOICE_LOCAL_ERROR_TIMEOUT: Duration = Duration::from_secs(4);
pub(crate) const VOICE_START_FAILED_TEXT: &str = "语音输入没有启动";
pub(crate) const VOICE_MENU_FOCUS_CANCEL_WINDOW: Duration = Duration::from_secs(1);
pub(crate) const VOICE_MENU_START_TIMEOUT: Duration = Duration::from_millis(500);
/// Windows `SECURITY_MANDATORY_MEDIUM_RID` (`S-1-16-8192`).
pub(crate) const SECURITY_MANDATORY_MEDIUM_RID: u32 = 0x2000;
const MAX_WRITTEN_IDS: usize = 64;
const MAX_CONSECUTIVE_ERRORS: u8 = 25;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum FieldMatch {
    Same,
    Different,
    Unknown,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct FieldSnapshot {
    pub generation: u64,
    pub context: FieldMatch,
    pub hwnd: FieldMatch,
    pub blocked_or_password: bool,
}

impl FieldSnapshot {
    #[cfg(test)]
    pub(crate) fn same(generation: u64) -> Self {
        Self {
            generation,
            context: FieldMatch::Same,
            hwnd: FieldMatch::Same,
            blocked_or_password: false,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum FieldDecision {
    OkToWrite,
    WaitUnknown,
    Cancel,
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) enum VoiceRpcResult {
    View(VoiceView),
    Unsupported,
    TransientError,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum VoiceClientAction {
    SendToggle,
    SendCancel,
    SendPoll { ack: u64 },
    CloseIdle,
    CommitOpenComposition,
    CommitText {
        connection_id: u64,
        dictation_id: u64,
        text: String,
    },
    DisableVoiceForSession,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct PendingVoiceCommit {
    connection_id: u64,
    dictation_id: u64,
    generation: u64,
    text: String,
    arrived_at: Instant,
    write_started_at: Option<Instant>,
    in_flight: bool,
    composition_commit_sent: bool,
}

/// Esc only cancels voice when pressed with no modifiers (Shift/Ctrl/Alt/Super).
pub(crate) fn is_plain_esc(
    vk: u16,
    mods: u32,
    vk_escape: u16,
    mod_shift: u32,
    mod_control: u32,
    mod_alt: u32,
    mod_super: u32,
) -> bool {
    vk == vk_escape && (mods & (mod_shift | mod_control | mod_alt | mod_super)) == 0
}

/// Voice shortcuts are active only when backed by the pipe server and not
/// disabled as unsupported.
pub(crate) fn voice_shortcut_enabled(engine_supports_voice: bool, voice_unsupported: bool) -> bool {
    engine_supports_voice && !voice_unsupported
}

/// Same process-identity rule as `keytao-windows-ime-server`'s
/// `voice_allowed_for_connection` (excluding the server-side helper file check).
pub(crate) fn voice_allowed_for_process_identity(
    token_is_appcontainer: Option<bool>,
    integrity_level: Option<u32>,
) -> bool {
    matches!(token_is_appcontainer, Some(false))
        && integrity_level.is_some_and(|level| level >= SECURITY_MANDATORY_MEDIUM_RID)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum VoiceMenuClickAction {
    StopRunning,
    DoNothing,
    Start,
}

pub(crate) fn voice_menu_had_voice_at_open(
    is_dictating: bool,
    focus_cancelled_at: Option<Instant>,
    now: Instant,
) -> bool {
    is_dictating
        || focus_cancelled_at
            .is_some_and(|at| now.saturating_duration_since(at) < VOICE_MENU_FOCUS_CANCEL_WINDOW)
}

pub(crate) fn voice_menu_click_action(
    voice_at_open: bool,
    is_dictating: bool,
    focus_cancelled_at: &mut Option<Instant>,
) -> VoiceMenuClickAction {
    match (voice_at_open, is_dictating) {
        (true, true) => VoiceMenuClickAction::StopRunning,
        (true, false) => {
            *focus_cancelled_at = None;
            VoiceMenuClickAction::DoNothing
        }
        (false, _) => VoiceMenuClickAction::Start,
    }
}

pub(crate) fn is_taskbar_window_class(class_name: &str) -> bool {
    matches!(
        class_name,
        "Shell_TrayWnd"
            | "Shell_SecondaryTrayWnd"
            | "NotifyIconOverflowWindow"
            | "TopLevelWindowForOverflowXamlIsland"
    )
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum VoiceMenuStartTick {
    Wait,
    Start,
    Drop,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct PendingVoiceMenuStart {
    context_id: usize,
    focus_hwnd: Option<isize>,
    deadline: Instant,
    matched_hwnd: Option<isize>,
}

impl PendingVoiceMenuStart {
    pub(crate) fn new(context_id: usize, focus_hwnd: Option<isize>, now: Instant) -> Self {
        Self {
            context_id,
            focus_hwnd,
            deadline: now + VOICE_MENU_START_TIMEOUT,
            matched_hwnd: None,
        }
    }

    pub(crate) fn poll(
        &mut self,
        focus_hwnd: Option<isize>,
        focused_context_id: Option<usize>,
        now: Instant,
    ) -> VoiceMenuStartTick {
        if now >= self.deadline
            || (focus_hwnd.is_some()
                && focused_context_id.is_some_and(|id| id != self.context_id))
        {
            return VoiceMenuStartTick::Drop;
        }
        let hwnd_ok = focus_hwnd.is_some_and(|h| self.focus_hwnd.is_none_or(|exp| exp == h));
        if focused_context_id == Some(self.context_id) && hwnd_ok {
            if self.matched_hwnd == focus_hwnd {
                return VoiceMenuStartTick::Start;
            }
            self.matched_hwnd = focus_hwnd;
        } else {
            self.matched_hwnd = None;
        }
        VoiceMenuStartTick::Wait
    }
}

#[derive(Debug, Default)]
pub(crate) struct VoiceController {
    written_ids: VecDeque<(u64, u64)>,
    dropped_ids: VecDeque<(u64, u64)>,
    current_connection_id: u64,
    unsupported: bool,
    active: bool,
    awaiting_start: Option<Instant>,
    local_error_since: Option<Instant>,
    start_pressed_at: Option<Instant>,
    logged_listening_dictation: Option<(u64, u64)>,
    last_start_latency: Option<Duration>,
    hide_immediately: bool,
    last_view: VoiceView,
    pending_commit: Option<PendingVoiceCommit>,
    pending_ack: u64,
    started_generation: Option<u64>,
    field_unknown_since: Option<Instant>,
    consecutive_errors: u8,
}

impl VoiceController {
    pub(crate) fn is_unsupported(&self) -> bool {
        self.unsupported
    }

    pub(crate) fn is_active(&self) -> bool {
        self.active || self.pending_commit.is_some() || self.pending_ack != 0
    }

    pub(crate) fn is_dictating(&self) -> bool {
        let finished_this = self.last_view.finished.is_some()
            && self
                .last_view
                .finished_id
                .is_none_or(|id| id == self.last_view.dictation);
        self.active
            && (self.awaiting_start.is_some()
                || matches!(
                    self.last_view.phase,
                    VoicePhase::Listening | VoicePhase::Converting
                )
                || (self.last_view.dictation != 0
                    && self.last_view.phase == VoicePhase::Hidden
                    && !finished_this))
    }

    pub(crate) fn is_awaiting_start(&self) -> bool {
        self.awaiting_start.is_some()
    }

    pub(crate) fn take_start_latency(&mut self) -> Option<Duration> {
        self.last_start_latency.take()
    }

    pub(crate) fn wants_poll_timer(&self) -> bool {
        self.is_active() || self.local_error_since.is_some()
    }

    pub(crate) fn should_hide_immediately(&self, composing: bool) -> bool {
        composing || self.hide_immediately
    }

    #[cfg(test)]
    pub(crate) fn pending_ack(&self) -> u64 {
        self.pending_ack
    }

    #[cfg(test)]
    #[allow(dead_code)]
    pub(crate) fn has_pending_commit(&self) -> bool {
        self.pending_commit.is_some()
    }

    pub(crate) fn should_swallow_esc(&self, composing: bool, now: Instant) -> bool {
        if composing {
            return false;
        }
        if let Some(pressed_at) = self.awaiting_start {
            return now.saturating_duration_since(pressed_at) < VOICE_START_ESC_TIMEOUT;
        }
        matches!(
            self.last_view.phase,
            VoicePhase::Listening | VoicePhase::Converting
        ) || (self.last_view.dictation != 0
            && self.last_view.phase == VoicePhase::Hidden
            && self.last_view.finished.is_none())
    }

    pub(crate) fn is_showing_error(&self) -> bool {
        matches!(
            self.last_view.phase,
            VoicePhase::NoPermission
                | VoicePhase::NoMicrophone
                | VoicePhase::NoModel
                | VoicePhase::Failed
        )
    }

    /// Bar is hidden whenever a composition is open (candidate panel owns the
    /// space) or the server phase is `Hidden`.
    pub(crate) fn visible_view(&self, composing: bool) -> Option<&VoiceView> {
        if composing || self.last_view.phase == VoicePhase::Hidden {
            None
        } else {
            Some(&self.last_view)
        }
    }

    /// Already-written deduplication is keyed by `(connection_id, dictation_id)`.
    /// A new pipe connection (e.g. after server restart) gets a new `connection_id`
    /// so ids restarting from 1 are never dropped, while duplicates on the same
    /// session are never written twice.
    pub(crate) fn is_written(&self, connection_id: u64, dictation_id: u64) -> bool {
        dictation_id != 0
            && self
                .written_ids
                .iter()
                .any(|&(conn, id)| conn == connection_id && id == dictation_id)
    }

    fn is_dropped(&self, connection_id: u64, dictation_id: u64) -> bool {
        dictation_id != 0
            && self
                .dropped_ids
                .iter()
                .any(|&(conn, id)| conn == connection_id && id == dictation_id)
    }

    fn is_settled(&self, connection_id: u64, dictation_id: u64) -> bool {
        self.is_written(connection_id, dictation_id) || self.is_dropped(connection_id, dictation_id)
    }

    fn record_written(&mut self, connection_id: u64, dictation_id: u64) {
        if dictation_id == 0 || self.is_written(connection_id, dictation_id) {
            return;
        }
        if self.written_ids.len() >= MAX_WRITTEN_IDS {
            self.written_ids.pop_front();
        }
        self.written_ids.push_back((connection_id, dictation_id));
    }

    fn record_dropped(&mut self, connection_id: u64, dictation_id: u64) {
        if dictation_id == 0 || self.is_dropped(connection_id, dictation_id) {
            return;
        }
        if self.dropped_ids.len() >= MAX_WRITTEN_IDS {
            self.dropped_ids.pop_front();
        }
        self.dropped_ids.push_back((connection_id, dictation_id));
    }

    pub(crate) fn reset_unsupported(&mut self) {
        self.unsupported = false;
    }

    fn reset_active_state(&mut self) {
        self.active = false;
        self.awaiting_start = None;
        self.local_error_since = None;
        self.start_pressed_at = None;
        self.last_view = VoiceView::default();
        self.pending_commit = None;
        self.pending_ack = 0;
        self.started_generation = None;
        self.field_unknown_since = None;
        self.consecutive_errors = 0;
    }

    fn show_local_start_error(&mut self, now: Instant) {
        self.active = false;
        self.awaiting_start = None;
        self.start_pressed_at = None;
        self.local_error_since = Some(now);
        self.hide_immediately = false;
        self.consecutive_errors = 0;
        self.last_view = VoiceView {
            epoch: self.last_view.epoch.wrapping_add(1).max(1),
            dictation: 0,
            phase: VoicePhase::Failed,
            text: VOICE_START_FAILED_TEXT.to_owned(),
            level: 0.0,
            finished_id: None,
            finished: None,
        };
    }

    pub(crate) fn on_start_refused(&mut self, now: Instant) {
        self.show_local_start_error(now);
    }

    fn check_field(&mut self, field: FieldSnapshot, now: Instant) -> FieldDecision {
        let changed = self
            .started_generation
            .is_some_and(|started| started != field.generation)
            || self
                .pending_commit
                .as_ref()
                .is_some_and(|pending| pending.generation != field.generation)
            || field.context == FieldMatch::Different
            || field.hwnd == FieldMatch::Different
            || field.blocked_or_password;
        if changed {
            return FieldDecision::Cancel;
        }
        if field.context == FieldMatch::Unknown || field.hwnd == FieldMatch::Unknown {
            let since = *self.field_unknown_since.get_or_insert(now);
            if now.saturating_duration_since(since) >= VOICE_FIELD_UNKNOWN_TIMEOUT {
                return FieldDecision::Cancel;
            }
            return FieldDecision::WaitUnknown;
        }
        self.field_unknown_since = None;
        FieldDecision::OkToWrite
    }

    pub(crate) fn on_toggle(
        &mut self,
        generation: u64,
        blocked_or_password: bool,
        now: Instant,
    ) -> Vec<VoiceClientAction> {
        if blocked_or_password || self.unsupported {
            return Vec::new();
        }
        let mut actions = Vec::new();
        if self.is_active() && self.started_generation.is_some_and(|g| g != generation) {
            // Field changed before toggle: drop previous field's session/queue
            // before starting a fresh dictation in the new field.
            actions.extend(self.on_cancel());
        }
        if !self.active {
            self.started_generation = Some(generation);
            self.field_unknown_since = None;
            self.active = true;
            self.awaiting_start = Some(now);
            self.start_pressed_at = Some(now);
            self.local_error_since = None;
            self.hide_immediately = false;
            self.consecutive_errors = 0;
            self.last_view = VoiceView {
                epoch: self.last_view.epoch.wrapping_add(1).max(1),
                dictation: 0,
                phase: VoicePhase::Converting,
                text: String::new(),
                level: 0.0,
                finished_id: None,
                finished: None,
            };
        } else if (self.last_view.dictation == 0 && self.last_view.phase == VoicePhase::Hidden)
            || self.is_showing_error()
        {
            self.awaiting_start = Some(now);
            self.start_pressed_at = Some(now);
            self.local_error_since = None;
            self.hide_immediately = false;
            self.last_view = VoiceView {
                epoch: self.last_view.epoch.wrapping_add(1).max(1),
                dictation: 0,
                phase: VoicePhase::Converting,
                text: String::new(),
                level: 0.0,
                finished_id: None,
                finished: None,
            };
        }
        actions.push(VoiceClientAction::SendToggle);
        actions
    }

    pub(crate) fn on_cancel(&mut self) -> Vec<VoiceClientAction> {
        let was_active = self.is_active();
        if !was_active && self.last_view.phase == VoicePhase::Hidden && self.local_error_since.is_none()
        {
            return Vec::new();
        }
        self.reset_active_state();
        self.hide_immediately = true;
        if was_active {
            vec![VoiceClientAction::SendCancel]
        } else {
            vec![VoiceClientAction::CloseIdle]
        }
    }

    fn ack_action_for(&mut self, connection_id: u64, dictation_id: u64) -> VoiceClientAction {
        if self.current_connection_id == 0 || connection_id == self.current_connection_id {
            self.pending_ack = dictation_id;
            VoiceClientAction::SendPoll { ack: dictation_id }
        } else {
            VoiceClientAction::SendPoll { ack: 0 }
        }
    }

    pub(crate) fn on_rpc_result(
        &mut self,
        connection_id: u64,
        result: VoiceRpcResult,
        field: FieldSnapshot,
        composing: bool,
        now: Instant,
    ) -> Vec<VoiceClientAction> {
        let mut actions = Vec::new();
        if matches!(result, VoiceRpcResult::Unsupported) {
            let show_error =
                self.is_active() && self.check_field(field, now) != FieldDecision::Cancel;
            self.unsupported = true;
            self.reset_active_state();
            if show_error {
                self.show_local_start_error(now);
            } else {
                self.hide_immediately = true;
            }
            actions.push(VoiceClientAction::CloseIdle);
            actions.push(VoiceClientAction::DisableVoiceForSession);
            return actions;
        }
        if !self.is_active() {
            return actions;
        }
        let field_decision = self.check_field(field, now);
        if field_decision == FieldDecision::Cancel {
            return self.on_cancel();
        }

        match result {
            VoiceRpcResult::Unsupported => unreachable!(),
            VoiceRpcResult::TransientError => {
                if self.awaiting_start.take().is_some() {
                    // First failed or timed-out VoiceToggle shows the short
                    // start-failed bar for 4 s; waiting texts stay intact.
                    self.show_local_start_error(now);
                    if field_decision == FieldDecision::OkToWrite {
                        self.try_dispatch_pending_commit(composing, now, &mut actions);
                    }
                    if !self.is_active() {
                        self.started_generation = None;
                        self.field_unknown_since = None;
                        actions.push(VoiceClientAction::CloseIdle);
                    }
                } else {
                    self.consecutive_errors = self.consecutive_errors.saturating_add(1);
                    if field_decision == FieldDecision::OkToWrite {
                        self.try_dispatch_pending_commit(composing, now, &mut actions);
                    }
                    if self.consecutive_errors >= MAX_CONSECUTIVE_ERRORS
                        && self.pending_commit.is_none()
                    {
                        self.reset_active_state();
                        self.hide_immediately = true;
                        actions.push(VoiceClientAction::CloseIdle);
                    }
                }
            }
            VoiceRpcResult::View(view) => {
                self.consecutive_errors = 0;
                self.current_connection_id = connection_id;
                self.awaiting_start = None;
                self.local_error_since = None;
                if view.phase == VoicePhase::Listening && view.dictation != 0 {
                    if let Some(pressed) = self.start_pressed_at.take() {
                        if self.logged_listening_dictation != Some((connection_id, view.dictation)) {
                            self.logged_listening_dictation = Some((connection_id, view.dictation));
                            self.last_start_latency =
                                Some(now.saturating_duration_since(pressed));
                        }
                    }
                } else if view.phase != VoicePhase::Converting {
                    self.start_pressed_at = None;
                }
                if view.phase != VoicePhase::Hidden {
                    self.hide_immediately = false;
                }
                let finished_id = view
                    .finished_id
                    .or_else(|| view.finished.as_ref().map(|_| view.dictation))
                    .unwrap_or(0);
                if self.pending_ack != 0
                    && (view.finished.is_none() || finished_id != self.pending_ack)
                {
                    self.pending_ack = 0;
                }
                if let Some(text) = view.finished.as_deref() {
                    if !text.is_empty() && finished_id != 0 {
                        if self.is_settled(connection_id, finished_id) {
                            // Never write or re-queue an already written or dropped id on the same connection.
                            self.pending_ack = finished_id;
                            actions.push(VoiceClientAction::SendPoll { ack: finished_id });
                        } else if self.pending_commit.is_none() {
                            // Take the next finished text only after the previous one
                            // has been written or given up; never replace it.
                            self.pending_commit = Some(PendingVoiceCommit {
                                connection_id,
                                dictation_id: finished_id,
                                generation: self.started_generation.unwrap_or(field.generation),
                                text: text.to_owned(),
                                arrived_at: now,
                                write_started_at: None,
                                in_flight: false,
                                composition_commit_sent: false,
                            });
                        }
                    }
                }
                self.last_view = view;
                if field_decision == FieldDecision::OkToWrite {
                    self.try_dispatch_pending_commit(composing, now, &mut actions);
                }
                let server_idle = self.last_view.dictation == 0
                    && self.last_view.phase == VoicePhase::Hidden
                    && self.last_view.finished.is_none();
                if server_idle && self.pending_commit.is_none() && self.pending_ack == 0 {
                    self.active = false;
                    self.awaiting_start = None;
                    self.started_generation = None;
                    self.field_unknown_since = None;
                    actions.push(VoiceClientAction::CloseIdle);
                }
            }
        }
        actions
    }

    pub(crate) fn on_poll_tick(
        &mut self,
        field: FieldSnapshot,
        composing: bool,
        now: Instant,
    ) -> Vec<VoiceClientAction> {
        if let Some(since) = self.local_error_since {
            if now.saturating_duration_since(since) >= VOICE_LOCAL_ERROR_TIMEOUT {
                self.local_error_since = None;
                if !self.active {
                    self.last_view = VoiceView::default();
                }
                if !self.is_active() {
                    return vec![VoiceClientAction::CloseIdle];
                }
            } else if !self.is_active() {
                return Vec::new();
            }
        }
        if !self.is_active() {
            return vec![VoiceClientAction::CloseIdle];
        }
        let field_decision = self.check_field(field, now);
        if field_decision == FieldDecision::Cancel {
            return self.on_cancel();
        }
        let mut actions = Vec::new();
        if field_decision == FieldDecision::OkToWrite {
            self.try_dispatch_pending_commit(composing, now, &mut actions);
        }
        if (self.active && self.awaiting_start.is_none()) || self.pending_ack != 0 {
            actions.push(VoiceClientAction::SendPoll {
                ack: self.pending_ack,
            });
        }
        actions
    }

    pub(crate) fn on_composition_ended(
        &mut self,
        field: FieldSnapshot,
        now: Instant,
    ) -> Vec<VoiceClientAction> {
        if !self.is_active() {
            return Vec::new();
        }
        let field_decision = self.check_field(field, now);
        if field_decision == FieldDecision::Cancel {
            return self.on_cancel();
        }
        let mut actions = Vec::new();
        if field_decision == FieldDecision::OkToWrite {
            self.try_dispatch_pending_commit(false, now, &mut actions);
        }
        actions
    }

    pub(crate) fn on_commit_succeeded(
        &mut self,
        connection_id: u64,
        dictation_id: u64,
    ) -> Vec<VoiceClientAction> {
        self.record_written(connection_id, dictation_id);
        if self.pending_commit.as_ref().is_some_and(|pending| {
            pending.connection_id == connection_id && pending.dictation_id == dictation_id
        }) {
            self.pending_commit = None;
        }
        vec![self.ack_action_for(connection_id, dictation_id)]
    }

    pub(crate) fn on_commit_refused(
        &mut self,
        connection_id: u64,
        dictation_id: u64,
        now: Instant,
    ) -> Vec<VoiceClientAction> {
        let expired = if let Some(pending) = self.pending_commit.as_mut() {
            if pending.connection_id != connection_id || pending.dictation_id != dictation_id {
                return Vec::new();
            }
            pending.in_flight = false;
            pending
                .write_started_at
                .is_some_and(|first| now.saturating_duration_since(first) >= VOICE_COMMIT_TIMEOUT)
        } else {
            return Vec::new();
        };
        if expired {
            self.record_dropped(connection_id, dictation_id);
            self.pending_commit = None;
            return vec![self.ack_action_for(connection_id, dictation_id)];
        }
        Vec::new()
    }

    fn try_dispatch_pending_commit(
        &mut self,
        composing: bool,
        now: Instant,
        actions: &mut Vec<VoiceClientAction>,
    ) {
        let Some(pending) = self.pending_commit.as_mut() else {
            return;
        };
        if composing {
            // Amendment 1 rule 1a: wait 10 s, then commit the COMPOSITION alone
            // without touching the voice text.
            if !pending.composition_commit_sent
                && now.saturating_duration_since(pending.arrived_at) >= VOICE_COMMIT_TIMEOUT
            {
                pending.composition_commit_sent = true;
                actions.push(VoiceClientAction::CommitOpenComposition);
            }
            return;
        }
        if pending.in_flight {
            return;
        }
        // Amendment 1 rule 1b: 10 s refusal timeout starts with the FIRST try
        // of writing the voice text (after no composition is open), not when
        // the text arrived.
        let first_try = *pending.write_started_at.get_or_insert(now);
        if now.saturating_duration_since(first_try) >= VOICE_COMMIT_TIMEOUT {
            let conn_id = pending.connection_id;
            let dropped_id = pending.dictation_id;
            self.record_dropped(conn_id, dropped_id);
            self.pending_commit = None;
            let ack = self.ack_action_for(conn_id, dropped_id);
            actions.push(ack);
            return;
        }
        pending.in_flight = true;
        actions.push(VoiceClientAction::CommitText {
            connection_id: pending.connection_id,
            dictation_id: pending.dictation_id,
            text: pending.text.clone(),
        });
    }
}
