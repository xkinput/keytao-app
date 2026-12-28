//! Pure, deterministic voice-dictation client state machine for the Windows TSF DLL.
//!
//! Covers session-bound polling, ack-after-write idempotency (including across
//! pipe reconnects), lost answers, commit refusal retries up to 10 s,
//! composition opened while listening (hide bar, wait up to 10 s then commit
//! composition + write), Esc swallowing, error dismissal on next key, and old
//! server `Unsupported` fallback.

use std::{
    collections::VecDeque,
    time::{Duration, Instant},
};

use keytao_ime_ipc::{VoicePhase, VoiceView};

pub(crate) const VOICE_POLL_INTERVAL_MS: u32 = 80;
pub(crate) const VOICE_ANIM_INTERVAL_MS: u32 = 16;
pub(crate) const VOICE_COMMIT_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_WRITTEN_IDS: usize = 64;
const MAX_CONSECUTIVE_ERRORS: u8 = 25;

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
    CommitText { dictation_id: u64, text: String },
    CommitOpenCompositionThenWrite { dictation_id: u64, text: String },
    StartPollTimer,
    StopPollTimer,
    UpdateBar,
    DisableVoiceForSession,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct PendingVoiceCommit {
    dictation_id: u64,
    text: String,
    arrived_at: Instant,
    in_flight: bool,
    composition_commit_sent: bool,
}

#[derive(Debug, Default)]
pub(crate) struct VoiceController {
    server_key: u64,
    written_ids: VecDeque<(u64, u64)>,
    unsupported: bool,
    active: bool,
    awaiting_start: bool,
    last_view: VoiceView,
    pending_commit: Option<PendingVoiceCommit>,
    pending_ack: u64,
    started_generation: Option<u64>,
    started_context_raw: Option<usize>,
    started_hwnd: Option<isize>,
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

    pub(crate) fn is_written(&self, dictation_id: u64) -> bool {
        dictation_id != 0
            && self
                .written_ids
                .iter()
                .any(|&(server, id)| server == self.server_key && id == dictation_id)
    }

    fn record_written(&mut self, dictation_id: u64) {
        if dictation_id == 0 || self.is_written(dictation_id) {
            return;
        }
        if self.written_ids.len() >= MAX_WRITTEN_IDS {
            self.written_ids.pop_front();
        }
        self.written_ids.push_back((self.server_key, dictation_id));
    }

    /// Call when connecting to a pipe server (or reconnecting after a disconnect).
    /// Reconnecting to the same `server_key` keeps `written_ids` intact so an id
    /// that was written is never written again even across a new connection.
    pub(crate) fn set_server_key(&mut self, server_key: u64) {
        if self.server_key != server_key {
            self.server_key = server_key;
            self.unsupported = false;
        }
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
        self.started_context_raw = None;
        self.started_hwnd = None;
        self.consecutive_errors = 0;
    }

    pub(crate) fn on_toggle(
        &mut self,
        generation: u64,
        context_raw: Option<usize>,
        hwnd: Option<isize>,
        blocked_or_password: bool,
    ) -> Vec<VoiceClientAction> {
        if blocked_or_password || self.unsupported {
            return Vec::new();
        }
        if !self.active {
            self.started_generation = Some(generation);
            self.started_context_raw = context_raw;
            self.started_hwnd = hwnd;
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
        result: VoiceRpcResult,
        composing: bool,
        now: Instant,
    ) -> Vec<VoiceClientAction> {
        let mut actions = Vec::new();
        match result {
            VoiceRpcResult::Unsupported => {
                self.unsupported = true;
                self.reset_active_state();
                actions.push(VoiceClientAction::StopPollTimer);
                actions.push(VoiceClientAction::UpdateBar);
                actions.push(VoiceClientAction::DisableVoiceForSession);
            }
            VoiceRpcResult::TransientError => {
                self.consecutive_errors = self.consecutive_errors.saturating_add(1);
                self.try_dispatch_pending_commit(composing, now, &mut actions);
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
                        if self.is_written(view.dictation) {
                            // Never write an already-written id again (even after reconnect).
                            self.pending_ack = view.dictation;
                            actions.push(VoiceClientAction::SendPoll {
                                ack: view.dictation,
                            });
                        } else if self
                            .pending_commit
                            .as_ref()
                            .is_none_or(|pending| pending.dictation_id != view.dictation)
                        {
                            self.pending_commit = Some(PendingVoiceCommit {
                                dictation_id: view.dictation,
                                text: text.to_owned(),
                                arrived_at: now,
                                in_flight: false,
                                composition_commit_sent: false,
                            });
                        }
                    }
                }
                self.last_view = view;
                self.try_dispatch_pending_commit(composing, now, &mut actions);
                let server_idle = self.last_view.dictation == 0
                    && self.last_view.phase == VoicePhase::Hidden
                    && self.last_view.finished.is_none();
                if server_idle && self.pending_commit.is_none() && self.pending_ack == 0 {
                    self.active = false;
                    self.started_generation = None;
                    self.started_context_raw = None;
                    self.started_hwnd = None;
                    actions.push(VoiceClientAction::StopPollTimer);
                }
                actions.push(VoiceClientAction::UpdateBar);
            }
        }
        actions
    }

    pub(crate) fn on_poll_tick(
        &mut self,
        current_generation: u64,
        current_context_raw: Option<usize>,
        current_hwnd: Option<isize>,
        composing: bool,
        now: Instant,
    ) -> Vec<VoiceClientAction> {
        if !self.is_active() {
            return vec![VoiceClientAction::StopPollTimer];
        }
        let focus_changed = self
            .started_generation
            .is_some_and(|started| started != current_generation)
            || (self.started_context_raw.is_some()
                && current_context_raw.is_some()
                && self.started_context_raw != current_context_raw)
            || (self.started_hwnd.is_some()
                && current_hwnd.is_some()
                && self.started_hwnd != current_hwnd);
        if focus_changed {
            return self.on_cancel();
        }
        let mut actions = Vec::new();
        self.try_dispatch_pending_commit(composing, now, &mut actions);
        actions.push(VoiceClientAction::SendPoll {
            ack: self.pending_ack,
        });
        actions
    }

    pub(crate) fn on_composition_ended(&mut self, now: Instant) -> Vec<VoiceClientAction> {
        let mut actions = Vec::new();
        self.try_dispatch_pending_commit(false, now, &mut actions);
        if self.is_active() {
            actions.push(VoiceClientAction::UpdateBar);
        }
        actions
    }

    pub(crate) fn on_commit_succeeded(&mut self, dictation_id: u64) -> Vec<VoiceClientAction> {
        self.record_written(dictation_id);
        if self
            .pending_commit
            .as_ref()
            .is_some_and(|pending| pending.dictation_id == dictation_id)
        {
            self.pending_commit = None;
        }
        self.pending_ack = dictation_id;
        vec![VoiceClientAction::SendPoll { ack: dictation_id }]
    }

    pub(crate) fn on_commit_refused(
        &mut self,
        dictation_id: u64,
        now: Instant,
    ) -> Vec<VoiceClientAction> {
        let expired = if let Some(pending) = self.pending_commit.as_mut() {
            if pending.dictation_id != dictation_id {
                return Vec::new();
            }
            pending.in_flight = false;
            now.saturating_duration_since(pending.arrived_at) >= VOICE_COMMIT_TIMEOUT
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
        if pending.in_flight {
            return;
        }
        let timed_out = now.saturating_duration_since(pending.arrived_at) >= VOICE_COMMIT_TIMEOUT;
        if composing {
            if timed_out && !pending.composition_commit_sent {
                pending.composition_commit_sent = true;
                pending.in_flight = true;
                actions.push(VoiceClientAction::CommitOpenCompositionThenWrite {
                    dictation_id: pending.dictation_id,
                    text: pending.text.clone(),
                });
            }
            return;
        }
        if timed_out {
            let dropped_id = pending.dictation_id;
            self.pending_commit = None;
            self.pending_ack = dropped_id;
            actions.push(VoiceClientAction::SendPoll { ack: dropped_id });
            return;
        }
        pending.in_flight = true;
        actions.push(VoiceClientAction::CommitText {
            dictation_id: pending.dictation_id,
            text: pending.text.clone(),
        });
    }
}
