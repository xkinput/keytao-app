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
pub(crate) const VOICE_MENU_FOCUS_TICK_INTERVAL: Duration = Duration::from_millis(25);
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
pub(crate) struct MenuRestorePlan {
    /// Window passed to `SetForegroundWindow` when the hidden menu owner still
    /// holds foreground.
    pub restore_hwnd: Option<isize>,
    /// Own-process window expected to hold foreground for the voice action.
    /// `None` means no own-process window is known, so voice must not start.
    pub voice_target_hwnd: Option<isize>,
}

/// Choose which window `MenuOwner` restores when the native popup menu closes.
///
/// For the voice entry only: when `previous_foreground` does not belong to this
/// process (e.g., right-clicking the taskbar activated `Shell_TrayWnd`), restore
/// the top-level window of the field this thread held before the menu opened.
/// All other entries keep `previous_foreground` unchanged.
pub(crate) fn plan_menu_restore(
    selected_voice: bool,
    previous_foreground: Option<isize>,
    previous_foreground_is_ours: bool,
    field_root_window: Option<isize>,
) -> MenuRestorePlan {
    if selected_voice {
        if previous_foreground_is_ours && previous_foreground.is_some() {
            MenuRestorePlan {
                restore_hwnd: previous_foreground,
                voice_target_hwnd: previous_foreground,
            }
        } else if let Some(root) = field_root_window {
            MenuRestorePlan {
                restore_hwnd: Some(root),
                voice_target_hwnd: Some(root),
            }
        } else {
            MenuRestorePlan {
                restore_hwnd: previous_foreground,
                voice_target_hwnd: None,
            }
        }
    } else {
        MenuRestorePlan {
            restore_hwnd: previous_foreground,
            voice_target_hwnd: previous_foreground_is_ours
                .then_some(previous_foreground)
                .flatten(),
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
pub(crate) struct FocusStabilityState {
    pub foreground_hwnd: Option<isize>,
    pub focus_hwnd: Option<isize>,
    pub focused_context_id: Option<usize>,
    pub input_generation: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct FocusReturnSnapshot {
    pub foreground_hwnd: Option<isize>,
    pub foreground_is_ours: bool,
    pub focus_hwnd: Option<isize>,
    pub focused_context_id: Option<usize>,
    pub input_generation: u64,
    pub thread_has_focus: bool,
    pub voice_field_match: FieldMatch,
    pub voice_still_active: bool,
}

impl FocusReturnSnapshot {
    fn stability_state(&self) -> FocusStabilityState {
        FocusStabilityState {
            foreground_hwnd: self.foreground_hwnd,
            focus_hwnd: self.focus_hwnd,
            focused_context_id: self.focused_context_id,
            input_generation: self.input_generation,
        }
    }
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
    /// Entered only when a dictation is already running when the context menu
    /// opens. Without an active dictation, the guard stays `Idle` while the
    /// menu is open so every focus callback behaves as before.
    MenuOpenWithVoice {
        owner_hwnd: isize,
        deferred_focus_reset: bool,
    },
    AwaitingFocusReturn {
        target_foreground: Option<isize>,
        foreign_previous_foreground: Option<isize>,
        toggle_pending: bool,
        had_active_voice: bool,
        deferred_focus_reset: bool,
        restoring_menu_focus: bool,
        stable: Option<(FocusStabilityState, Instant)>,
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

    pub(crate) fn is_ready_for_timer(&self) -> bool {
        matches!(
            self.phase,
            MenuVoicePhase::AwaitingFocusReturn {
                restoring_menu_focus: false,
                ..
            }
        )
    }

    pub(crate) fn had_active_voice(&self) -> bool {
        match self.phase {
            MenuVoicePhase::Idle => false,
            MenuVoicePhase::MenuOpenWithVoice { .. } => true,
            MenuVoicePhase::AwaitingFocusReturn {
                had_active_voice, ..
            } => had_active_voice,
        }
    }

    /// Focus callbacks are only suppressed when a dictation was already active
    /// when the menu opened.
    pub(crate) fn suppresses_focus_callbacks(&self) -> bool {
        self.had_active_voice()
    }

    pub(crate) fn begin_menu(&mut self, owner_hwnd: isize, had_active_voice: bool) {
        if had_active_voice {
            self.phase = MenuVoicePhase::MenuOpenWithVoice {
                owner_hwnd,
                deferred_focus_reset: false,
            };
        } else {
            self.phase = MenuVoicePhase::Idle;
        }
    }

    pub(crate) fn finish_menu_before_restore(
        &mut self,
        selected_voice: bool,
        menu_dismissed: bool,
        menu_still_foreground: bool,
        voice_target_hwnd: Option<isize>,
        foreign_previous_foreground: Option<isize>,
        now: Instant,
    ) -> MenuCloseAction {
        match self.phase {
            MenuVoicePhase::Idle => {
                if selected_voice && menu_still_foreground {
                    if let Some(target) = voice_target_hwnd {
                        self.phase = MenuVoicePhase::AwaitingFocusReturn {
                            target_foreground: Some(target),
                            foreign_previous_foreground,
                            toggle_pending: true,
                            had_active_voice: false,
                            deferred_focus_reset: false,
                            restoring_menu_focus: true,
                            stable: None,
                            deadline: now + VOICE_MENU_FOCUS_RETURN_TIMEOUT,
                        };
                        return MenuCloseAction::WaitForRestore;
                    }
                }
                MenuCloseAction::None
            }
            MenuVoicePhase::MenuOpenWithVoice {
                deferred_focus_reset,
                ..
            } => {
                if selected_voice && menu_still_foreground {
                    if let Some(target) = voice_target_hwnd {
                        self.phase = MenuVoicePhase::AwaitingFocusReturn {
                            target_foreground: Some(target),
                            foreign_previous_foreground,
                            toggle_pending: true,
                            had_active_voice: true,
                            deferred_focus_reset,
                            restoring_menu_focus: true,
                            stable: None,
                            deadline: now + VOICE_MENU_FOCUS_RETURN_TIMEOUT,
                        };
                        return MenuCloseAction::WaitForRestore;
                    }
                } else if menu_dismissed && menu_still_foreground {
                    self.phase = MenuVoicePhase::AwaitingFocusReturn {
                        target_foreground: voice_target_hwnd,
                        foreign_previous_foreground,
                        toggle_pending: false,
                        had_active_voice: true,
                        deferred_focus_reset,
                        restoring_menu_focus: true,
                        stable: None,
                        deadline: now + VOICE_MENU_FOCUS_RETURN_TIMEOUT,
                    };
                    return MenuCloseAction::WaitForRestore;
                }
                self.phase = MenuVoicePhase::Idle;
                if deferred_focus_reset || !menu_still_foreground {
                    MenuCloseAction::RunDeferredReset
                } else {
                    MenuCloseAction::None
                }
            }
            MenuVoicePhase::AwaitingFocusReturn { .. } => MenuCloseAction::None,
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
    ) -> bool {
        if !self.is_idle() || !foreground_is_ours || foreground.is_none() {
            return false;
        }
        self.phase = MenuVoicePhase::AwaitingFocusReturn {
            target_foreground: foreground,
            foreign_previous_foreground: None,
            toggle_pending: true,
            had_active_voice,
            deferred_focus_reset: false,
            restoring_menu_focus: false,
            stable: None,
            deadline: now + VOICE_MENU_FOCUS_RETURN_TIMEOUT,
        };
        true
    }

    pub(crate) fn note_focus_callback(&mut self) {
        if let MenuVoicePhase::AwaitingFocusReturn { stable, .. } = &mut self.phase {
            *stable = None;
        }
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
            MenuVoicePhase::MenuOpenWithVoice {
                owner_hwnd,
                ref mut deferred_focus_reset,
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
                had_active_voice: false,
                ref mut stable,
                ..
            } => {
                *stable = None;
                FocusCallbackDecision::NormalReset
            }
            MenuVoicePhase::AwaitingFocusReturn {
                target_foreground,
                foreign_previous_foreground,
                had_active_voice: true,
                ref mut deferred_focus_reset,
                ref mut stable,
                ..
            } => {
                *stable = None;
                let foreground_in_transit = current_foreground.is_none()
                    || (foreign_previous_foreground.is_some()
                        && current_foreground == foreign_previous_foreground);
                let foreground_moved_away = !foreground_in_transit
                    && (!current_foreground_is_ours
                        || target_foreground.is_some_and(|t| current_foreground != Some(t)));
                if foreground_moved_away {
                    self.phase = MenuVoicePhase::Idle;
                    return FocusCallbackDecision::NormalReset;
                }
                if is_kill_focus {
                    *deferred_focus_reset = true;
                    return FocusCallbackDecision::SuppressReset;
                }
                match returning_same_context {
                    Some(false) => {
                        self.phase = MenuVoicePhase::Idle;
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
            MenuVoicePhase::MenuOpenWithVoice { owner_hwnd, .. } => {
                current_foreground == Some(owner_hwnd) || current_foreground.is_none()
            }
            MenuVoicePhase::AwaitingFocusReturn {
                had_active_voice: false,
                ..
            } => false,
            MenuVoicePhase::AwaitingFocusReturn {
                target_foreground,
                foreign_previous_foreground,
                had_active_voice: true,
                restoring_menu_focus,
                deadline,
                ..
            } => {
                if restoring_menu_focus {
                    true
                } else if now >= deadline {
                    false
                } else if current_foreground.is_none()
                    || (foreign_previous_foreground.is_some()
                        && current_foreground == foreign_previous_foreground)
                {
                    true
                } else if let Some(target) = target_foreground {
                    current_foreground == Some(target)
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
            target_foreground,
            foreign_previous_foreground,
            toggle_pending,
            had_active_voice,
            deferred_focus_reset,
            restoring_menu_focus,
            ref mut stable,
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
        let foreground_in_transit = snapshot.foreground_hwnd.is_none()
            || (foreign_previous_foreground.is_some()
                && snapshot.foreground_hwnd == foreign_previous_foreground);
        let foreground_moved_away = !foreground_in_transit
            && (!snapshot.foreground_is_ours
                || target_foreground.is_some_and(|target| snapshot.foreground_hwnd != Some(target)));
        if foreground_moved_away {
            self.phase = MenuVoicePhase::Idle;
            return FocusReturnDecision::Abort {
                run_deferred_reset: had_active_voice || deferred_focus_reset,
            };
        }
        if now >= deadline {
            self.phase = MenuVoicePhase::Idle;
            return FocusReturnDecision::Abort {
                run_deferred_reset: had_active_voice || deferred_focus_reset,
            };
        }
        let foreground_ready = snapshot.foreground_is_ours
            && target_foreground.map_or(true, |target| snapshot.foreground_hwnd == Some(target));
        let field_ready = if foreground_ready
            && snapshot.focused_context_id.is_some()
            && snapshot.thread_has_focus
        {
            if had_active_voice {
                match snapshot.voice_field_match {
                    FieldMatch::Same => true,
                    FieldMatch::Different => {
                        self.phase = MenuVoicePhase::Idle;
                        return FocusReturnDecision::Abort {
                            run_deferred_reset: true,
                        };
                    }
                    FieldMatch::Unknown => false,
                }
            } else {
                true
            }
        } else {
            false
        };
        if !field_ready {
            *stable = None;
            return FocusReturnDecision::Wait;
        }
        let current = snapshot.stability_state();
        match *stable {
            Some((prev, first_seen_at)) if prev == current => {
                if now.saturating_duration_since(first_seen_at) >= VOICE_MENU_FOCUS_TICK_INTERVAL {
                    self.phase = MenuVoicePhase::Idle;
                    if toggle_pending {
                        FocusReturnDecision::ExecuteToggle
                    } else {
                        FocusReturnDecision::ResumeActiveVoice
                    }
                } else {
                    FocusReturnDecision::Wait
                }
            }
            _ => {
                *stable = Some((current, now));
                FocusReturnDecision::Wait
            }
        }
    }

    pub(crate) fn reset(&mut self) -> bool {
        let had_deferred = match self.phase {
            MenuVoicePhase::Idle => false,
            MenuVoicePhase::MenuOpenWithVoice {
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
