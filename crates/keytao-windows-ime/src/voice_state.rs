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
pub(crate) const VOICE_START_ESC_TIMEOUT: Duration = Duration::from_secs(1);
pub(crate) const VOICE_REQUEST_TIMEOUT: Duration = Duration::from_secs(2);
pub(crate) const VOICE_MENU_FOCUS_RETURN_TIMEOUT: Duration = Duration::from_millis(500);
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
    pub menu_focus_suspended: bool,
}

impl FieldSnapshot {
    #[cfg(test)]
    pub(crate) fn same(generation: u64) -> Self {
        Self {
            generation,
            context: FieldMatch::Same,
            hwnd: FieldMatch::Same,
            blocked_or_password: false,
            menu_focus_suspended: false,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum MenuCloseAction {
    None,
    WaitForRestore,
    RunDeferredReset,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum FocusCallbackDecision {
    NormalReset,
    SuppressReset,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct FocusReturnSnapshot {
    pub foreground_hwnd: Option<isize>,
    pub foreground_is_ours: bool,
    pub has_focused_context: bool,
    pub thread_has_focus: bool,
    pub voice_field_match: FieldMatch,
    pub voice_still_active: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum FocusReturnDecision {
    Idle,
    Wait,
    ExecuteToggle,
    ResumeActiveVoice,
    Abort { run_deferred_reset: bool },
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum MenuVoicePhase {
    #[default]
    Idle,
    MenuOpen {
        owner_hwnd: isize,
        previous_foreground: Option<isize>,
        previous_foreground_is_ours: bool,
        had_active_voice: bool,
        deferred_focus_reset: bool,
    },
    AwaitingFocusReturn {
        previous_foreground: Option<isize>,
        previous_foreground_is_ours: bool,
        toggle_pending: bool,
        had_active_voice: bool,
        deferred_focus_reset: bool,
        restoring_menu_focus: bool,
        deadline: Instant,
    },
}

/// Coordinates foreground focus loss/return around the native language-bar
/// context menu so opening the menu neither cancels an active dictation nor
/// starts dictation in another program's field.
#[derive(Debug, Default)]
pub(crate) struct VoiceMenuFocusGuard {
    phase: MenuVoicePhase,
}

impl VoiceMenuFocusGuard {
    pub(crate) fn is_idle(&self) -> bool {
        matches!(self.phase, MenuVoicePhase::Idle)
    }

    pub(crate) fn is_awaiting_focus_return(&self) -> bool {
        matches!(self.phase, MenuVoicePhase::AwaitingFocusReturn { .. })
    }

    pub(crate) fn had_active_voice(&self) -> bool {
        match self.phase {
            MenuVoicePhase::Idle => false,
            MenuVoicePhase::MenuOpen {
                had_active_voice, ..
            }
            | MenuVoicePhase::AwaitingFocusReturn {
                had_active_voice, ..
            } => had_active_voice,
        }
    }

    pub(crate) fn begin_menu(
        &mut self,
        owner_hwnd: isize,
        previous_foreground: Option<isize>,
        previous_foreground_is_ours: bool,
        had_active_voice: bool,
    ) {
        self.phase = MenuVoicePhase::MenuOpen {
            owner_hwnd,
            previous_foreground,
            previous_foreground_is_ours,
            had_active_voice,
            deferred_focus_reset: false,
        };
    }

    pub(crate) fn finish_menu_before_restore(
        &mut self,
        selected_voice: bool,
        menu_dismissed: bool,
        menu_still_foreground: bool,
        now: Instant,
    ) -> MenuCloseAction {
        let MenuVoicePhase::MenuOpen {
            previous_foreground,
            previous_foreground_is_ours,
            had_active_voice,
            deferred_focus_reset,
            ..
        } = self.phase
        else {
            return MenuCloseAction::None;
        };
        if selected_voice {
            self.phase = MenuVoicePhase::AwaitingFocusReturn {
                previous_foreground,
                previous_foreground_is_ours,
                toggle_pending: true,
                had_active_voice,
                deferred_focus_reset,
                restoring_menu_focus: true,
                deadline: now + VOICE_MENU_FOCUS_RETURN_TIMEOUT,
            };
            MenuCloseAction::WaitForRestore
        } else if menu_dismissed && had_active_voice && menu_still_foreground {
            self.phase = MenuVoicePhase::AwaitingFocusReturn {
                previous_foreground,
                previous_foreground_is_ours,
                toggle_pending: false,
                had_active_voice: true,
                deferred_focus_reset,
                restoring_menu_focus: true,
                deadline: now + VOICE_MENU_FOCUS_RETURN_TIMEOUT,
            };
            MenuCloseAction::WaitForRestore
        } else {
            self.phase = MenuVoicePhase::Idle;
            if deferred_focus_reset || (had_active_voice && !menu_still_foreground) {
                MenuCloseAction::RunDeferredReset
            } else {
                MenuCloseAction::None
            }
        }
    }

    pub(crate) fn mark_menu_restore_finished(&mut self) {
        if let MenuVoicePhase::AwaitingFocusReturn {
            restoring_menu_focus,
            ..
        } = &mut self.phase
        {
            *restoring_menu_focus = false;
        }
    }

    pub(crate) fn begin_direct_menu_select(
        &mut self,
        foreground: Option<isize>,
        foreground_is_ours: bool,
        had_active_voice: bool,
        now: Instant,
    ) {
        if !self.is_idle() {
            return;
        }
        self.phase = MenuVoicePhase::AwaitingFocusReturn {
            previous_foreground: foreground,
            previous_foreground_is_ours: foreground_is_ours,
            toggle_pending: true,
            had_active_voice,
            deferred_focus_reset: false,
            restoring_menu_focus: false,
            deadline: now + VOICE_MENU_FOCUS_RETURN_TIMEOUT,
        };
    }

    pub(crate) fn on_focus_callback(
        &mut self,
        current_foreground: Option<isize>,
        current_foreground_is_ours: bool,
        returning_same_context: Option<bool>,
        is_kill_focus: bool,
    ) -> FocusCallbackDecision {
        match self.phase {
            MenuVoicePhase::Idle => FocusCallbackDecision::NormalReset,
            MenuVoicePhase::MenuOpen {
                owner_hwnd,
                ref mut deferred_focus_reset,
                ..
            } => {
                if current_foreground == Some(owner_hwnd) || current_foreground.is_none() {
                    *deferred_focus_reset = true;
                    FocusCallbackDecision::SuppressReset
                } else {
                    self.phase = MenuVoicePhase::Idle;
                    FocusCallbackDecision::NormalReset
                }
            }
            MenuVoicePhase::AwaitingFocusReturn {
                previous_foreground,
                previous_foreground_is_ours,
                had_active_voice,
                ref mut deferred_focus_reset,
                ..
            } => {
                if is_kill_focus {
                    if previous_foreground_is_ours
                        && current_foreground.is_some()
                        && (!current_foreground_is_ours
                            || current_foreground != previous_foreground)
                    {
                        self.phase = MenuVoicePhase::Idle;
                        return FocusCallbackDecision::NormalReset;
                    }
                    *deferred_focus_reset = true;
                    return FocusCallbackDecision::SuppressReset;
                }
                if !current_foreground_is_ours && current_foreground.is_some() {
                    if previous_foreground_is_ours {
                        self.phase = MenuVoicePhase::Idle;
                    }
                    return FocusCallbackDecision::NormalReset;
                }
                if previous_foreground_is_ours
                    && current_foreground.is_some()
                    && current_foreground != previous_foreground
                {
                    self.phase = MenuVoicePhase::Idle;
                    return FocusCallbackDecision::NormalReset;
                }
                match returning_same_context {
                    Some(false) => {
                        if had_active_voice {
                            self.phase = MenuVoicePhase::Idle;
                        }
                        FocusCallbackDecision::NormalReset
                    }
                    Some(true) | None => FocusCallbackDecision::SuppressReset,
                }
            }
        }
    }

    pub(crate) fn is_focus_suspended(
        &self,
        current_foreground: Option<isize>,
        now: Instant,
    ) -> bool {
        match self.phase {
            MenuVoicePhase::Idle => false,
            MenuVoicePhase::MenuOpen { owner_hwnd, .. } => {
                current_foreground == Some(owner_hwnd) || current_foreground.is_none()
            }
            MenuVoicePhase::AwaitingFocusReturn {
                previous_foreground,
                previous_foreground_is_ours,
                restoring_menu_focus,
                deadline,
                ..
            } => {
                if restoring_menu_focus {
                    true
                } else if now >= deadline {
                    false
                } else if previous_foreground_is_ours
                    && current_foreground.is_some()
                    && current_foreground != previous_foreground
                {
                    false
                } else {
                    true
                }
            }
        }
    }

    pub(crate) fn evaluate_focus_return(
        &mut self,
        snapshot: FocusReturnSnapshot,
        now: Instant,
    ) -> FocusReturnDecision {
        let MenuVoicePhase::AwaitingFocusReturn {
            previous_foreground,
            previous_foreground_is_ours,
            toggle_pending,
            had_active_voice,
            deferred_focus_reset,
            restoring_menu_focus,
            deadline,
        } = self.phase
        else {
            return FocusReturnDecision::Idle;
        };
        if restoring_menu_focus {
            return FocusReturnDecision::Idle;
        }
        if had_active_voice && !snapshot.voice_still_active {
            self.phase = MenuVoicePhase::Idle;
            return FocusReturnDecision::Abort {
                run_deferred_reset: deferred_focus_reset,
            };
        }
        let foreground_moved_away = previous_foreground_is_ours
            && snapshot.foreground_hwnd.is_some()
            && (!snapshot.foreground_is_ours || snapshot.foreground_hwnd != previous_foreground);
        if foreground_moved_away {
            self.phase = MenuVoicePhase::Idle;
            return FocusReturnDecision::Abort {
                run_deferred_reset: had_active_voice || deferred_focus_reset,
            };
        }
        let foreground_ready = snapshot.foreground_is_ours
            && (!previous_foreground_is_ours || snapshot.foreground_hwnd == previous_foreground);
        if foreground_ready && snapshot.has_focused_context && snapshot.thread_has_focus {
            if had_active_voice {
                match snapshot.voice_field_match {
                    FieldMatch::Same => {
                        self.phase = MenuVoicePhase::Idle;
                        return if toggle_pending {
                            FocusReturnDecision::ExecuteToggle
                        } else {
                            FocusReturnDecision::ResumeActiveVoice
                        };
                    }
                    FieldMatch::Different => {
                        self.phase = MenuVoicePhase::Idle;
                        return FocusReturnDecision::Abort {
                            run_deferred_reset: true,
                        };
                    }
                    FieldMatch::Unknown => {}
                }
            } else {
                self.phase = MenuVoicePhase::Idle;
                return if toggle_pending {
                    FocusReturnDecision::ExecuteToggle
                } else {
                    FocusReturnDecision::Idle
                };
            }
        }
        if now >= deadline {
            self.phase = MenuVoicePhase::Idle;
            FocusReturnDecision::Abort {
                run_deferred_reset: had_active_voice || deferred_focus_reset,
            }
        } else {
            FocusReturnDecision::Wait
        }
    }

    pub(crate) fn reset(&mut self) -> bool {
        let had_deferred = match self.phase {
            MenuVoicePhase::Idle => false,
            MenuVoicePhase::MenuOpen {
                deferred_focus_reset,
                ..
            }
            | MenuVoicePhase::AwaitingFocusReturn {
                deferred_focus_reset,
                ..
            } => deferred_focus_reset,
        };
        self.phase = MenuVoicePhase::Idle;
        had_deferred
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

#[derive(Debug, Default)]
pub(crate) struct VoiceController {
    written_ids: VecDeque<(u64, u64)>,
    dropped_ids: VecDeque<(u64, u64)>,
    current_connection_id: u64,
    unsupported: bool,
    active: bool,
    awaiting_start: Option<Instant>,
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

    pub(crate) fn wants_poll_timer(&self) -> bool {
        self.is_active()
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
        let dictation_running = matches!(
            self.last_view.phase,
            VoicePhase::Listening | VoicePhase::Converting
        ) || (self.last_view.dictation != 0
            && self.last_view.phase == VoicePhase::Hidden
            && self.last_view.finished.is_none());
        if dictation_running {
            return true;
        }
        self.awaiting_start.is_some_and(|pressed_at| {
            now.saturating_duration_since(pressed_at) < VOICE_START_ESC_TIMEOUT
        })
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
        self.last_view = VoiceView::default();
        self.pending_commit = None;
        self.pending_ack = 0;
        self.started_generation = None;
        self.field_unknown_since = None;
        self.consecutive_errors = 0;
    }

    fn check_field(&mut self, field: FieldSnapshot, now: Instant) -> FieldDecision {
        let generation_changed = self
            .started_generation
            .is_some_and(|started| started != field.generation)
            || self
                .pending_commit
                .as_ref()
                .is_some_and(|pending| pending.generation != field.generation);
        if generation_changed || field.blocked_or_password {
            return FieldDecision::Cancel;
        }
        if field.menu_focus_suspended {
            self.field_unknown_since = None;
            return FieldDecision::WaitUnknown;
        }
        if field.context == FieldMatch::Different || field.hwnd == FieldMatch::Different {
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
            self.hide_immediately = false;
            self.consecutive_errors = 0;
        } else if self.last_view.dictation == 0 && self.last_view.phase == VoicePhase::Hidden {
            self.awaiting_start = Some(now);
            self.hide_immediately = false;
        }
        actions.push(VoiceClientAction::SendToggle);
        actions
    }

    pub(crate) fn on_cancel(&mut self) -> Vec<VoiceClientAction> {
        if !self.is_active() && self.last_view.phase == VoicePhase::Hidden {
            return Vec::new();
        }
        self.reset_active_state();
        self.hide_immediately = true;
        vec![VoiceClientAction::SendCancel]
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
            self.unsupported = true;
            self.reset_active_state();
            self.hide_immediately = true;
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
                    // First failed VoiceToggle ends the start at once:
                    // awaiting_start is cleared, no poll loop, waiting texts stay.
                    self.active = false;
                    self.consecutive_errors = 0;
                    if field_decision == FieldDecision::OkToWrite {
                        self.try_dispatch_pending_commit(composing, now, &mut actions);
                    }
                    if !self.is_active() {
                        self.started_generation = None;
                        self.field_unknown_since = None;
                        self.hide_immediately = true;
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
