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

pub(crate) const VOICE_POLL_INTERVAL_MS: u32 = 80;
pub(crate) const VOICE_ANIM_INTERVAL_MS: u32 = 16;
pub(crate) const VOICE_COMMIT_TIMEOUT: Duration = Duration::from_secs(10);
pub(crate) const VOICE_FIELD_UNKNOWN_TIMEOUT: Duration = Duration::from_millis(300);
pub(crate) const VOICE_REQUEST_TIMEOUT: Duration = Duration::from_secs(2);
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
    CommitOpenComposition,
    CommitText {
        connection_id: u64,
        dictation_id: u64,
        text: String,
    },
    StartPollTimer,
    StopPollTimer,
    UpdateBar,
    DisableVoiceForSession,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct PendingVoiceCommit {
    connection_id: u64,
    dictation_id: u64,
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
    unsupported: bool,
    active: bool,
    awaiting_start: bool,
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

    #[cfg(test)]
    pub(crate) fn pending_ack(&self) -> u64 {
        self.pending_ack
    }

    #[cfg(test)]
    #[allow(dead_code)]
    pub(crate) fn has_pending_commit(&self) -> bool {
        self.pending_commit.is_some()
    }

    pub(crate) fn should_swallow_esc(&self, composing: bool) -> bool {
        !composing
            && (self.awaiting_start
                || matches!(
                    self.last_view.phase,
                    VoicePhase::Listening | VoicePhase::Converting
                ))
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

    fn record_written(&mut self, connection_id: u64, dictation_id: u64) {
        if dictation_id == 0 || self.is_written(connection_id, dictation_id) {
            return;
        }
        if self.written_ids.len() >= MAX_WRITTEN_IDS {
            self.written_ids.pop_front();
        }
        self.written_ids.push_back((connection_id, dictation_id));
    }

    pub(crate) fn reset_unsupported(&mut self) {
        self.unsupported = false;
    }

    fn reset_active_state(&mut self) {
        self.active = false;
        self.awaiting_start = false;
        self.last_view = VoiceView::default();
        self.pending_commit = None;
        self.pending_ack = 0;
        self.started_generation = None;
        self.field_unknown_since = None;
        self.consecutive_errors = 0;
    }

    fn check_field(&mut self, field: FieldSnapshot, now: Instant) -> FieldDecision {
        let changed = self
            .started_generation
            .is_some_and(|started| started != field.generation)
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
    ) -> Vec<VoiceClientAction> {
        if blocked_or_password || self.unsupported {
            return Vec::new();
        }
        if !self.active {
            self.started_generation = Some(generation);
            self.field_unknown_since = None;
            self.active = true;
            self.awaiting_start = true;
            self.consecutive_errors = 0;
        }
        vec![
            VoiceClientAction::SendToggle,
            VoiceClientAction::StartPollTimer,
        ]
    }

    pub(crate) fn on_cancel(&mut self) -> Vec<VoiceClientAction> {
        if !self.is_active() && self.last_view.phase == VoicePhase::Hidden {
            return Vec::new();
        }
        self.reset_active_state();
        vec![
            VoiceClientAction::SendCancel,
            VoiceClientAction::StopPollTimer,
            VoiceClientAction::UpdateBar,
        ]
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
            actions.push(VoiceClientAction::StopPollTimer);
            actions.push(VoiceClientAction::UpdateBar);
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
                self.consecutive_errors = self.consecutive_errors.saturating_add(1);
                if field_decision == FieldDecision::OkToWrite {
                    self.try_dispatch_pending_commit(composing, now, &mut actions);
                }
                if self.consecutive_errors >= MAX_CONSECUTIVE_ERRORS
                    && self.pending_commit.is_none()
                {
                    self.reset_active_state();
                    actions.push(VoiceClientAction::StopPollTimer);
                    actions.push(VoiceClientAction::UpdateBar);
                }
            }
            VoiceRpcResult::View(view) => {
                self.consecutive_errors = 0;
                self.awaiting_start = false;
                if self.pending_ack != 0
                    && (view.finished.is_none() || view.dictation != self.pending_ack)
                {
                    self.pending_ack = 0;
                }
                if let Some(text) = view.finished.as_deref() {
                    if !text.is_empty() && view.dictation != 0 {
                        if self.is_written(connection_id, view.dictation) {
                            // Never write an already-written id again on the same connection.
                            self.pending_ack = view.dictation;
                            actions.push(VoiceClientAction::SendPoll {
                                ack: view.dictation,
                            });
                        } else if self.pending_commit.as_ref().is_none_or(|pending| {
                            pending.connection_id != connection_id
                                || pending.dictation_id != view.dictation
                        }) {
                            self.pending_commit = Some(PendingVoiceCommit {
                                connection_id,
                                dictation_id: view.dictation,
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
                    self.started_generation = None;
                    self.field_unknown_since = None;
                    actions.push(VoiceClientAction::StopPollTimer);
                }
                actions.push(VoiceClientAction::UpdateBar);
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
            return vec![VoiceClientAction::StopPollTimer];
        }
        let field_decision = self.check_field(field, now);
        if field_decision == FieldDecision::Cancel {
            return self.on_cancel();
        }
        let mut actions = Vec::new();
        if field_decision == FieldDecision::OkToWrite {
            self.try_dispatch_pending_commit(composing, now, &mut actions);
        }
        actions.push(VoiceClientAction::SendPoll {
            ack: self.pending_ack,
        });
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
        if self.is_active() {
            actions.push(VoiceClientAction::UpdateBar);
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
        self.pending_ack = dictation_id;
        vec![VoiceClientAction::SendPoll { ack: dictation_id }]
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
            self.pending_commit = None;
            self.pending_ack = dictation_id;
            return vec![
                VoiceClientAction::SendPoll { ack: dictation_id },
                VoiceClientAction::UpdateBar,
            ];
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
            let dropped_id = pending.dictation_id;
            self.pending_commit = None;
            self.pending_ack = dropped_id;
            actions.push(VoiceClientAction::SendPoll { ack: dropped_id });
            actions.push(VoiceClientAction::UpdateBar);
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
