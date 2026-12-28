//! Portable voice worker inbox, pipe-opening stop seam, state-driven window
//! sync with epoch/reentrancy guard, and commit-decision seam shared by the
//! Windows TSF DLL and macOS fake-host tests.

use std::{
    collections::VecDeque,
    sync::{
        atomic::{AtomicBool, AtomicIsize, Ordering},
        Arc, Condvar, Mutex,
    },
    time::Instant,
};

use keytao_ime_ipc::{Request, VoiceView};

use crate::voice_state::{VoiceRpcResult, VOICE_REQUEST_TIMEOUT};

const MAX_MAILBOX_ITEMS: usize = 16;
pub(crate) const MAX_VOICE_WINDOW_SYNC_PASSES: usize = 8;
pub(crate) const MAX_VOICE_WINDOW_SYNC_CONTINUATIONS: u8 = 4;

// ── Pipe opening & cancellation seam ─────────────────────────────────────────

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum PipeRequestError {
    Unsupported,
    /// Nothing was written to the pipe; stream framing is still intact.
    Retryable,
    /// Framing may be out of sync or peer disconnected; close the pipe.
    ClosePipe,
}

pub(crate) trait VoicePipeBackend: Send + 'static {
    type Pipe: Clone + Send + Sync + 'static;

    fn open_pipe(&mut self) -> Result<Self::Pipe, VoiceRpcResult>;
    fn verify_server(&mut self, pipe: &Self::Pipe) -> Result<(), VoiceRpcResult>;
    fn send_hello(
        &mut self,
        pipe: &Self::Pipe,
        stop: &AtomicBool,
        deadline: Instant,
    ) -> Result<(), VoiceRpcResult>;
    fn send_request(
        &mut self,
        pipe: &Self::Pipe,
        request: Request,
        stop: &AtomicBool,
        deadline: Instant,
    ) -> Result<VoiceRpcResult, PipeRequestError>;
    fn send_cancel_best_effort(&mut self, pipe: &Self::Pipe, stop: &AtomicBool);
    fn cancel_io(pipe: &Self::Pipe);
    fn close_pipe(&mut self, pipe: Self::Pipe);
}

/// Manages a single lazy pipe connection with monotonic `connection_id`,
/// registering the OS handle for `CancelIoEx` BEFORE `verify_server` and
/// `Hello`, and checking `stop` after opening, before `Hello`, and before each
/// request.
pub(crate) struct ManagedVoiceTransport<B: VoicePipeBackend> {
    backend: B,
    pipe: Option<B::Pipe>,
    active_pipe: Arc<Mutex<Option<B::Pipe>>>,
    connection_id: u64,
}

impl<B: VoicePipeBackend> ManagedVoiceTransport<B> {
    pub(crate) fn new(backend: B) -> Self {
        Self {
            backend,
            pipe: None,
            active_pipe: Arc::new(Mutex::new(None)),
            connection_id: 0,
        }
    }

    /// Returns a thread-safe cancellation closure for `Deactivate` that calls
    /// `B::cancel_io` while holding a cloned handle, so the handle cannot be
    /// closed or recycled underneath `CancelIoEx`.
    pub(crate) fn cancel_handle(&self) -> Arc<dyn Fn() + Send + Sync> {
        let active_pipe = Arc::clone(&self.active_pipe);
        Arc::new(move || {
            let pipe = active_pipe
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .clone();
            if let Some(pipe) = pipe {
                B::cancel_io(&pipe);
            }
        })
    }

    fn abort_opening(&mut self, pipe: B::Pipe) {
        *self.active_pipe.lock().unwrap_or_else(|p| p.into_inner()) = None;
        B::cancel_io(&pipe);
        self.backend.close_pipe(pipe);
    }

    fn ensure_connection(
        &mut self,
        stop: &AtomicBool,
        deadline: Instant,
    ) -> Result<(), VoiceRpcResult> {
        if self.pipe.is_some() {
            return Ok(());
        }
        if stop.load(Ordering::Acquire) {
            return Err(VoiceRpcResult::TransientError);
        }
        let pipe = self.backend.open_pipe()?;
        // Register the pipe handle for CancelIoEx BEFORE verify_server and Hello
        // so Deactivate can interrupt a slow/hung Hello handshake immediately.
        *self.active_pipe.lock().unwrap_or_else(|p| p.into_inner()) = Some(pipe.clone());
        if stop.load(Ordering::Acquire) {
            self.abort_opening(pipe);
            return Err(VoiceRpcResult::TransientError);
        }
        if let Err(err) = self.backend.verify_server(&pipe) {
            self.abort_opening(pipe);
            return Err(err);
        }
        if stop.load(Ordering::Acquire) {
            self.abort_opening(pipe);
            return Err(VoiceRpcResult::TransientError);
        }
        if let Err(err) = self.backend.send_hello(&pipe, stop, deadline) {
            self.abort_opening(pipe);
            return Err(err);
        }
        if stop.load(Ordering::Acquire) {
            self.abort_opening(pipe);
            return Err(VoiceRpcResult::TransientError);
        }
        self.connection_id = self.connection_id.wrapping_add(1).max(1);
        self.pipe = Some(pipe);
        Ok(())
    }
}

impl<B: VoicePipeBackend> Drop for ManagedVoiceTransport<B> {
    fn drop(&mut self) {
        VoiceTransport::close(self);
    }
}

impl<B: VoicePipeBackend> VoiceTransport for ManagedVoiceTransport<B> {
    fn send(&mut self, request: Request, stop: &AtomicBool) -> (u64, VoiceRpcResult) {
        // Share a single VOICE_REQUEST_TIMEOUT budget across Hello and the
        // first request on a cold connection.
        let deadline = Instant::now() + VOICE_REQUEST_TIMEOUT;
        if stop.load(Ordering::Acquire) {
            self.close();
            return (self.connection_id, VoiceRpcResult::TransientError);
        }
        if let Err(err) = self.ensure_connection(stop, deadline) {
            return (self.connection_id, err);
        }
        if stop.load(Ordering::Acquire) {
            self.close();
            return (self.connection_id, VoiceRpcResult::TransientError);
        }
        let conn_id = self.connection_id;
        let pipe = self.pipe.as_ref().unwrap().clone();
        match self.backend.send_request(&pipe, request, stop, deadline) {
            Ok(result) => (conn_id, result),
            Err(PipeRequestError::Unsupported) => {
                self.close();
                (conn_id, VoiceRpcResult::Unsupported)
            }
            Err(PipeRequestError::Retryable) => (conn_id, VoiceRpcResult::TransientError),
            Err(PipeRequestError::ClosePipe) => {
                self.close();
                (conn_id, VoiceRpcResult::TransientError)
            }
        }
    }

    fn cancel_if_connected(&mut self, stop: &AtomicBool) {
        if !stop.load(Ordering::Acquire) {
            if let Some(pipe) = self.pipe.as_ref().cloned() {
                self.backend.send_cancel_best_effort(&pipe, stop);
            }
        }
        self.close();
    }

    fn close(&mut self) {
        *self.active_pipe.lock().unwrap_or_else(|p| p.into_inner()) = None;
        if let Some(pipe) = self.pipe.take() {
            B::cancel_io(&pipe);
            self.backend.close_pipe(pipe);
        }
    }
}

// ── Pipe transport & non-blocking inbox worker ───────────────────────────────

pub(crate) trait VoiceTransport: Send + 'static {
    fn send(&mut self, request: Request, stop: &AtomicBool) -> (u64, VoiceRpcResult);
    fn cancel_if_connected(&mut self, stop: &AtomicBool);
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
    stopped: Arc<AtomicBool>,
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
        let stopped = Arc::new(AtomicBool::new(false));
        let worker_stopped = Arc::clone(&stopped);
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

                    if worker_stopped.load(Ordering::Acquire) {
                        transport.close();
                        break;
                    }

                    match step {
                        Step::Stop => {
                            transport.close();
                            break;
                        }
                        Step::Cancel => {
                            transport.cancel_if_connected(&worker_stopped);
                        }
                        Step::CloseIdle => {
                            transport.close();
                        }
                        Step::Toggle => {
                            let (conn_id, result) =
                                transport.send(Request::VoiceToggle, &worker_stopped);
                            if !worker_stopped.load(Ordering::Acquire) && !is_stopped(lock) {
                                push_and_notify(
                                    &result_hwnd,
                                    &mailbox,
                                    conn_id,
                                    result,
                                    &notify_hwnd,
                                );
                            }
                        }
                        Step::Poll(ack) => {
                            let (conn_id, result) =
                                transport.send(Request::VoicePoll { ack }, &worker_stopped);
                            if !worker_stopped.load(Ordering::Acquire) && !is_stopped(lock) {
                                push_and_notify(
                                    &result_hwnd,
                                    &mailbox,
                                    conn_id,
                                    result,
                                    &notify_hwnd,
                                );
                            }
                        }
                    }
                }
            })
            .map_err(|e| format!("spawn voice pipe worker: {e}"))?;
        Ok(Self {
            stopped,
            inbox,
            cancel_io,
        })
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
        self.stopped.store(true, Ordering::Release);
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

impl Drop for VoiceWorker {
    fn drop(&mut self) {
        self.stop();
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

// ── Reentrancy-safe detached window slot + state-driven sync loop ────────────

#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct VoiceWindowDesired<C> {
    pub view: Option<VoiceView>,
    pub caret: Option<C>,
    pub poll_timer_wanted: bool,
    pub hide_immediately: bool,
    pub display_or_dpi_changed: bool,
    pub anim_tick: bool,
}

impl<C> VoiceWindowDesired<C> {
    pub(crate) fn needs_window(&self) -> bool {
        self.view.is_some() || self.poll_timer_wanted
    }
}

pub(crate) enum ReattachOutcome<W> {
    Restored { drain_pending: bool, dirty: bool },
    Destroy(W),
}

pub(crate) struct DetachedWindowSlot<W> {
    epoch: u64,
    window: Option<W>,
    detached: bool,
    dirty: bool,
    display_dirty: bool,
    anim_tick_pending: bool,
    result_pending: bool,
    sync_needed_after_edit: bool,
    sync_message_posted: bool,
    sync_continuations: u8,
}

impl<W> Default for DetachedWindowSlot<W> {
    fn default() -> Self {
        Self {
            epoch: 0,
            window: None,
            detached: false,
            dirty: false,
            display_dirty: false,
            anim_tick_pending: false,
            result_pending: false,
            sync_needed_after_edit: false,
            sync_message_posted: false,
            sync_continuations: 0,
        }
    }
}

impl<W> DetachedWindowSlot<W> {
    #[allow(dead_code)]
    pub(crate) fn as_ref(&self) -> Option<&W> {
        self.window.as_ref()
    }

    pub(crate) fn is_detached(&self) -> bool {
        self.detached
    }

    pub(crate) fn is_dirty(&self) -> bool {
        self.dirty || self.display_dirty || self.anim_tick_pending || self.result_pending
    }

    pub(crate) fn mark_dirty(&mut self) {
        self.dirty = true;
    }

    pub(crate) fn mark_display_dirty(&mut self) {
        self.dirty = true;
        self.display_dirty = true;
    }

    pub(crate) fn mark_anim_tick(&mut self) {
        self.dirty = true;
        self.anim_tick_pending = true;
    }

    pub(crate) fn mark_sync_needed_in_edit_session(&mut self) {
        self.dirty = true;
        self.sync_needed_after_edit = true;
    }

    pub(crate) fn take_sync_needed_after_edit(&mut self) -> bool {
        std::mem::take(&mut self.sync_needed_after_edit)
    }

    pub(crate) fn try_mark_sync_message_posted(&mut self) -> bool {
        if self.sync_message_posted {
            false
        } else {
            self.sync_message_posted = true;
            true
        }
    }

    pub(crate) fn clear_sync_message_posted(&mut self) {
        self.sync_message_posted = false;
    }

    pub(crate) fn on_sync_message_received(&mut self) {
        self.sync_message_posted = false;
    }

    pub(crate) fn reset_sync_continuations(&mut self) {
        self.sync_continuations = 0;
    }

    pub(crate) fn consume_sync_continuation(&mut self) -> bool {
        if self.sync_continuations < MAX_VOICE_WINDOW_SYNC_CONTINUATIONS {
            self.sync_continuations += 1;
            true
        } else {
            false
        }
    }

    pub(crate) fn take_sync_flags(&mut self) -> (bool, bool) {
        self.dirty = false;
        self.sync_needed_after_edit = false;
        (
            std::mem::take(&mut self.display_dirty),
            std::mem::take(&mut self.anim_tick_pending),
        )
    }

    pub(crate) fn detach(
        &mut self,
        create_if_missing: bool,
        create: impl FnOnce() -> W,
    ) -> Option<(u64, W)> {
        if self.detached {
            return None;
        }
        let win = match self.window.take() {
            Some(win) => win,
            None if create_if_missing => create(),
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
        let dirty = self.dirty || self.display_dirty || self.anim_tick_pending;
        ReattachOutcome::Restored {
            drain_pending,
            dirty,
        }
    }

    /// Called by `Deactivate`: raises `epoch` so any currently detached window
    /// will be destroyed instead of put back, and returns the attached window
    /// (if any) to destroy outside any borrow.
    pub(crate) fn deactivate(&mut self) -> Option<W> {
        self.epoch = self.epoch.wrapping_add(1);
        self.detached = false;
        self.dirty = false;
        self.display_dirty = false;
        self.anim_tick_pending = false;
        self.result_pending = false;
        self.sync_needed_after_edit = false;
        self.sync_message_posted = false;
        self.sync_continuations = 0;
        self.window.take()
    }

    /// Called when `VOICE_RPC_RESULT_MESSAGE` arrives. If the window is
    /// currently detached, marks `result_pending` so items stay in the mailbox
    /// and are drained immediately when the window is reattached.
    pub(crate) fn begin_result_drain(&mut self) -> bool {
        if self.detached {
            self.result_pending = true;
            self.dirty = true;
            return false;
        }
        true
    }
}

pub(crate) trait VoiceSyncHost {
    type Window;
    type Caret: Clone + PartialEq;

    fn in_edit_session(&self) -> bool;
    fn begin_sync_pass(&self) -> Option<(u64, Self::Window, VoiceWindowDesired<Self::Caret>)>;
    fn sync_window(&self, window: &mut Self::Window, desired: VoiceWindowDesired<Self::Caret>);
    fn finish_sync_pass(&self, epoch: u64, window: Self::Window) -> ReattachOutcome<Self::Window>;
    fn destroy_window(&self, window: Self::Window);
    fn drain_results(&self);
    fn needs_another_pass(&self) -> bool;
    fn mark_sync_needed_in_edit_session(&self);
    fn take_sync_needed_after_edit(&self) -> bool;
    fn reset_sync_continuations(&self);
    fn consume_sync_continuation(&self) -> bool;
    fn post_sync_message_once(&self);
}

/// Single state-driven sync loop for `VoiceWindow` invoked by real events and
/// timer ticks (resets the continuation budget).
///
/// Never executes window operations or posts `VOICE_SYNC_WINDOW_MESSAGE` while
/// an edit session flag is set; instead remembers that a sync is needed and
/// lets `on_edit_session_guard_exit_with` post once when the last guard ends.
pub(crate) fn sync_voice_window_with(host: &impl VoiceSyncHost) {
    sync_voice_window_inner(host, false);
}

/// Continuation entry point invoked when `VOICE_SYNC_WINDOW_MESSAGE` arrives.
/// Preserves the consecutive continuation count so at most
/// `MAX_VOICE_WINDOW_SYNC_CONTINUATIONS` continuations run after
/// `MAX_VOICE_WINDOW_SYNC_PASSES` passes before waiting for the next real
/// event or timer tick.
pub(crate) fn sync_voice_window_from_message_with(host: &impl VoiceSyncHost) {
    sync_voice_window_inner(host, true);
}

/// Called when any edit session guard ends. When the last guard clears and a
/// voice sync was requested while the lock was held, posts at most one
/// `VOICE_SYNC_WINDOW_MESSAGE`.
pub(crate) fn on_edit_session_guard_exit_with(host: &impl VoiceSyncHost) {
    if !host.in_edit_session() && host.take_sync_needed_after_edit() {
        host.post_sync_message_once();
    }
}

fn sync_voice_window_inner(host: &impl VoiceSyncHost, from_message: bool) {
    if !from_message {
        host.reset_sync_continuations();
    }
    if host.in_edit_session() {
        host.mark_sync_needed_in_edit_session();
        return;
    }
    for pass in 0..MAX_VOICE_WINDOW_SYNC_PASSES {
        let Some((epoch, mut win, desired)) = host.begin_sync_pass() else {
            return;
        };
        host.sync_window(&mut win, desired);
        match host.finish_sync_pass(epoch, win) {
            ReattachOutcome::Destroy(win) => {
                host.destroy_window(win);
                return;
            }
            ReattachOutcome::Restored {
                drain_pending,
                dirty,
            } => {
                if drain_pending {
                    host.drain_results();
                }
                if host.in_edit_session() {
                    if dirty || host.needs_another_pass() {
                        host.mark_sync_needed_in_edit_session();
                    }
                    return;
                }
                if !dirty && !host.needs_another_pass() {
                    host.reset_sync_continuations();
                    return;
                }
                if pass + 1 == MAX_VOICE_WINDOW_SYNC_PASSES {
                    if host.consume_sync_continuation() {
                        host.post_sync_message_once();
                    }
                    return;
                }
            }
        }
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
