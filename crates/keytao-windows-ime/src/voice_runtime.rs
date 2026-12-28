//! Portable voice worker inbox, reentrancy-safe detached-window slot, and
//! commit-decision seam shared by the Windows TSF DLL and macOS fake-host tests.

use std::{
    collections::VecDeque,
    sync::{
        atomic::{AtomicIsize, Ordering},
        Arc, Condvar, Mutex,
    },
};

use keytao_ime_ipc::Request;

use crate::voice_state::VoiceRpcResult;

const MAX_MAILBOX_ITEMS: usize = 16;

// ── Pipe transport & non-blocking inbox worker ───────────────────────────────

pub(crate) trait VoiceTransport: Send + 'static {
    fn send(&mut self, request: Request) -> (u64, VoiceRpcResult);
    fn cancel_if_connected(&mut self);
    fn close(&mut self);
}

#[derive(Default)]
struct VoiceInbox {
    stop: bool,
    cancel: bool,
    close_idle: bool,
    toggle: bool,
    poll_ack: Option<u64>,
}

pub(crate) struct VoiceWorker {
    inbox: Arc<(Mutex<VoiceInbox>, Condvar)>,
    cancel_io: Arc<dyn Fn() + Send + Sync>,
}

impl VoiceWorker {
    pub(crate) fn spawn<T, F>(
        result_hwnd: Arc<AtomicIsize>,
        mailbox: Arc<Mutex<VecDeque<(u64, VoiceRpcResult)>>>,
        mut transport: T,
        cancel_io: Arc<dyn Fn() + Send + Sync>,
        notify_hwnd: F,
        thread_guard: impl Send + 'static,
    ) -> Result<Self, String>
    where
        T: VoiceTransport,
        F: Fn(isize) + Send + Sync + 'static,
    {
        let inbox = Arc::new((Mutex::new(VoiceInbox::default()), Condvar::new()));
        let worker_inbox = Arc::clone(&inbox);
        std::thread::Builder::new()
            .name("keytao-voice-pipe".into())
            .spawn(move || {
                let _guard = thread_guard;
                let (lock, cv) = &*worker_inbox;
                loop {
                    enum Step {
                        Stop,
                        Cancel,
                        CloseIdle,
                        Toggle,
                        Poll(u64),
                    }
                    let step = {
                        let mut guard = lock.lock().unwrap_or_else(|p| p.into_inner());
                        while !guard.stop
                            && !guard.cancel
                            && !guard.close_idle
                            && !guard.toggle
                            && guard.poll_ack.is_none()
                        {
                            guard = cv.wait(guard).unwrap_or_else(|p| p.into_inner());
                        }
                        if guard.stop {
                            Step::Stop
                        } else if guard.cancel {
                            guard.cancel = false;
                            Step::Cancel
                        } else if guard.close_idle && !guard.toggle && guard.poll_ack.is_none() {
                            guard.close_idle = false;
                            Step::CloseIdle
                        } else if guard.toggle {
                            guard.toggle = false;
                            Step::Toggle
                        } else if let Some(ack) = guard.poll_ack.take() {
                            Step::Poll(ack)
                        } else {
                            continue;
                        }
                    };

                    match step {
                        Step::Stop => {
                            transport.close();
                            break;
                        }
                        Step::Cancel => {
                            transport.cancel_if_connected();
                        }
                        Step::CloseIdle => {
                            transport.close();
                        }
                        Step::Toggle => {
                            let (conn_id, result) = transport.send(Request::VoiceToggle);
                            if !is_stopped(lock) {
                                push_and_notify(&result_hwnd, &mailbox, conn_id, result, &notify_hwnd);
                            }
                        }
                        Step::Poll(ack) => {
                            let (conn_id, result) = transport.send(Request::VoicePoll { ack });
                            if !is_stopped(lock) {
                                push_and_notify(&result_hwnd, &mailbox, conn_id, result, &notify_hwnd);
                            }
                        }
                    }
                }
            })
            .map_err(|e| format!("spawn voice pipe worker: {e}"))?;
        Ok(Self { inbox, cancel_io })
    }

    pub(crate) fn send_toggle(&self) {
        let (lock, cv) = &*self.inbox;
        let mut guard = lock.lock().unwrap_or_else(|p| p.into_inner());
        if guard.stop {
            return;
        }
        guard.close_idle = false;
        guard.toggle = true;
        cv.notify_one();
    }

    pub(crate) fn send_poll(&self, ack: u64) {
        let (lock, cv) = &*self.inbox;
        let mut guard = lock.lock().unwrap_or_else(|p| p.into_inner());
        if guard.stop {
            return;
        }
        guard.close_idle = false;
        // Preserve a nonzero ack if a plain poll(0) arrives before the worker wakes.
        guard.poll_ack = Some(match guard.poll_ack {
            Some(prev) if prev != 0 && ack == 0 => prev,
            _ => ack,
        });
        cv.notify_one();
    }

    /// `cancel` clears any waiting `toggle` or `poll` and never opens a new pipe.
    pub(crate) fn send_cancel(&self) {
        let (lock, cv) = &*self.inbox;
        let mut guard = lock.lock().unwrap_or_else(|p| p.into_inner());
        if guard.stop {
            return;
        }
        guard.toggle = false;
        guard.poll_ack = None;
        guard.close_idle = false;
        guard.cancel = true;
        cv.notify_one();
    }

    pub(crate) fn send_close_idle(&self) {
        let (lock, cv) = &*self.inbox;
        let mut guard = lock.lock().unwrap_or_else(|p| p.into_inner());
        if guard.stop {
            return;
        }
        guard.close_idle = true;
        cv.notify_one();
    }

    /// Signal stop, wake the worker, cancel any in-flight I/O, and return
    /// immediately without joining the thread (DLL is pinned; worker exits alone).
    pub(crate) fn stop(&self) {
        {
            let (lock, cv) = &*self.inbox;
            let mut guard = lock.lock().unwrap_or_else(|p| p.into_inner());
            guard.stop = true;
            guard.cancel = false;
            guard.toggle = false;
            guard.poll_ack = None;
            guard.close_idle = false;
            cv.notify_all();
        }
        (self.cancel_io)();
    }
}

fn is_stopped(lock: &Mutex<VoiceInbox>) -> bool {
    lock.lock().unwrap_or_else(|p| p.into_inner()).stop
}

fn push_and_notify<F: Fn(isize)>(
    result_hwnd: &AtomicIsize,
    mailbox: &Mutex<VecDeque<(u64, VoiceRpcResult)>>,
    conn_id: u64,
    result: VoiceRpcResult,
    notify_hwnd: &F,
) {
    {
        let mut queue = mailbox.lock().unwrap_or_else(|p| p.into_inner());
        if queue.len() >= MAX_MAILBOX_ITEMS {
            queue.pop_front();
        }
        queue.push_back((conn_id, result));
    }
    let hwnd_raw = result_hwnd.load(Ordering::Acquire);
    if hwnd_raw != 0 {
        notify_hwnd(hwnd_raw);
    }
}

// ── Reentrancy-safe detached window slot with epoch guard ────────────────────

pub(crate) enum ReattachOutcome<W> {
    Restored { drain_pending: bool },
    Destroy(W),
}

pub(crate) struct DetachedWindowSlot<W> {
    epoch: u64,
    window: Option<W>,
    detached: bool,
    result_pending: bool,
}

impl<W> Default for DetachedWindowSlot<W> {
    fn default() -> Self {
        Self {
            epoch: 0,
            window: None,
            detached: false,
            result_pending: false,
        }
    }
}

impl<W> DetachedWindowSlot<W> {
    pub(crate) fn as_ref(&self) -> Option<&W> {
        self.window.as_ref()
    }

    pub(crate) fn detach(
        &mut self,
        create_if_missing: bool,
        create: impl FnOnce() -> W,
    ) -> Option<(u64, W)> {
        let win = match self.window.take() {
            Some(win) => win,
            None if create_if_missing && !self.detached => create(),
            None => return None,
        };
        self.detached = true;
        Some((self.epoch, win))
    }

    /// Put a detached window back if `epoch` has not changed (no re-entrant
    /// `Deactivate`). Otherwise instruct the caller to destroy `win` outside
    /// any state borrow.
    pub(crate) fn reattach(&mut self, epoch: u64, win: W) -> ReattachOutcome<W> {
        if self.epoch != epoch || self.window.is_some() {
            return ReattachOutcome::Destroy(win);
        }
        self.detached = false;
        self.window = Some(win);
        let drain_pending = std::mem::take(&mut self.result_pending);
        ReattachOutcome::Restored { drain_pending }
    }

    /// Called by `Deactivate`: raises `epoch` so any currently detached window
    /// will be destroyed instead of put back, and returns the attached window
    /// (if any) to destroy outside any borrow.
    pub(crate) fn deactivate(&mut self) -> Option<W> {
        self.epoch = self.epoch.wrapping_add(1);
        self.detached = false;
        self.result_pending = false;
        self.window.take()
    }

    /// Called when `VOICE_RPC_RESULT_MESSAGE` arrives. If the window is
    /// currently detached, marks `result_pending` so items stay in the mailbox
    /// and are drained immediately when the window is reattached.
    pub(crate) fn begin_result_drain(&mut self) -> bool {
        if self.detached {
            self.result_pending = true;
            return false;
        }
        self.window.is_some()
    }
}

// ── Commit decision seam (pre-write + in-session) ────────────────────────────

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum PreWriteCheck {
    Ready,
    FocusOrPasswordBlocked,
    FieldUnknown,
    CompositionOpen,
    NotReady,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum SessionWriteOutcome {
    Written,
    Refused,
    FocusOrPasswordBlocked,
    AlreadyWritten,
}

pub(crate) trait VoiceCommitHost {
    fn check_pre_write(&mut self) -> PreWriteCheck;
    fn request_async_write(&mut self, connection_id: u64, dictation_id: u64, text: String) -> bool;
    fn cancel_voice(&mut self);
    fn on_commit_refused(&mut self, connection_id: u64, dictation_id: u64);
}

pub(crate) fn execute_voice_commit_request(
    host: &mut impl VoiceCommitHost,
    connection_id: u64,
    dictation_id: u64,
    text: String,
) {
    if text.is_empty() {
        return;
    }
    match host.check_pre_write() {
        PreWriteCheck::FocusOrPasswordBlocked => {
            host.cancel_voice();
        }
        PreWriteCheck::FieldUnknown
        | PreWriteCheck::CompositionOpen
        | PreWriteCheck::NotReady => {
            host.on_commit_refused(connection_id, dictation_id);
        }
        PreWriteCheck::Ready => {
            if !host.request_async_write(connection_id, dictation_id, text) {
                host.on_commit_refused(connection_id, dictation_id);
            }
        }
    }
}

pub(crate) fn finish_voice_commit_session<C>(
    ctx: &mut C,
    outcome: SessionWriteOutcome,
    cancel: impl FnOnce(&mut C),
    succeeded: impl FnOnce(&mut C),
    refused: impl FnOnce(&mut C),
) {
    match outcome {
        SessionWriteOutcome::Written => succeeded(ctx),
        SessionWriteOutcome::Refused => refused(ctx),
        SessionWriteOutcome::FocusOrPasswordBlocked => cancel(ctx),
        SessionWriteOutcome::AlreadyWritten => {}
    }
}
