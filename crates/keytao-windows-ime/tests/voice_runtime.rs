//! Host-runnable (macOS/Linux) fake-seam tests exercising the real Windows voice
//! worker inbox, detached-window epoch guard, and commit-decision code that ships
//! in `voice_runtime.rs` and `voice_state.rs`.

#[allow(dead_code)]
#[path = "../src/voice_state.rs"]
mod voice_state;

#[allow(dead_code)]
#[path = "../src/voice_runtime.rs"]
mod voice_runtime;

use std::{
    cell::RefCell,
    collections::VecDeque,
    sync::{
        atomic::{AtomicBool, AtomicIsize, AtomicUsize, Ordering},
        Arc, Condvar, Mutex,
    },
    time::{Duration, Instant},
};

use keytao_ime_ipc::{Request, VoicePhase, VoiceView};
use voice_runtime::{
    execute_voice_commit_request, finish_voice_commit_session, DetachedWindowSlot, PreWriteCheck,
    ReattachOutcome, SessionWriteOutcome, VoiceCommitHost, VoiceTransport, VoiceWorker,
};
use voice_state::{
    FieldMatch, FieldSnapshot, VoiceClientAction, VoiceController, VoiceRpcResult,
    VOICE_COMMIT_TIMEOUT,
};

fn finished_view(id: u64, text: &str) -> VoiceView {
    VoiceView {
        epoch: id + 1,
        dictation: id,
        phase: VoicePhase::Hidden,
        text: String::new(),
        level: 0.0,
        finished: Some(text.to_owned()),
    }
}

fn wait_until(timeout: Duration, mut pred: impl FnMut() -> bool) -> bool {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if pred() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    pred()
}

// ── 1. Reentrant Deactivate while detached & result arrival while detached ───

#[test]
fn reentrant_deactivate_while_detached_destroys_window_instead_of_orphaning() {
    struct FakeWindow {
        id: usize,
        destroyed: Arc<AtomicUsize>,
    }
    impl FakeWindow {
        fn destroy(&mut self) {
            self.destroyed.fetch_add(1, Ordering::SeqCst);
        }
    }

    let destroyed = Arc::new(AtomicUsize::new(0));
    let slot = RefCell::new(DetachedWindowSlot::<FakeWindow>::default());

    let (epoch, win) = slot
        .borrow_mut()
        .detach(true, || FakeWindow {
            id: 1,
            destroyed: Arc::clone(&destroyed),
        })
        .expect("window created and detached");
    assert_eq!(win.id, 1);

    // Simulate a Win32 call synchronously re-entering Deactivate while detached!
    assert!(slot.borrow_mut().deactivate().is_none());

    // When the outer Win32 call finishes and tries to put `win` back, the
    // changed epoch forces immediate destruction instead of reattaching.
    match slot.borrow_mut().reattach(epoch, win) {
        ReattachOutcome::Destroy(mut w) => w.destroy(),
        ReattachOutcome::Restored { .. } => panic!("must not put window back after Deactivate"),
    }
    assert_eq!(destroyed.load(Ordering::SeqCst), 1);
    assert!(slot.borrow().as_ref().is_none());
}

#[test]
fn rpc_result_arriving_while_window_detached_is_drained_immediately_on_reattach() {
    let slot = RefCell::new(DetachedWindowSlot::<usize>::default());
    let (epoch, win) = slot.borrow_mut().detach(true, || 42).unwrap();

    // VOICE_RPC_RESULT_MESSAGE arrives during CreateWindowExW/UpdateLayeredWindow.
    assert!(!slot.borrow_mut().begin_result_drain());

    // As soon as the window is put back, `drain_pending` is true so mailbox items
    // are never stranded.
    match slot.borrow_mut().reattach(epoch, win) {
        ReattachOutcome::Restored { drain_pending } => assert!(drain_pending),
        ReattachOutcome::Destroy(_) => panic!("epoch did not change"),
    }
    assert!(slot.borrow_mut().begin_result_drain());
}

// ── 2. Slow server at Deactivate: returns in < 20 ms without join ────────────

#[test]
fn slow_server_at_deactivate_returns_under_20ms_and_interrupts_io() {
    struct BlockingTransport {
        entered_send: Arc<AtomicBool>,
        cancelled: Arc<(Mutex<bool>, Condvar)>,
        closed: Arc<AtomicBool>,
    }

    impl VoiceTransport for BlockingTransport {
        fn send(&mut self, _request: Request) -> (u64, VoiceRpcResult) {
            self.entered_send.store(true, Ordering::Release);
            let (lock, cv) = &*self.cancelled;
            let mut guard = lock.lock().unwrap();
            let deadline = Instant::now() + Duration::from_secs(2);
            while !*guard {
                let rem = deadline.saturating_duration_since(Instant::now());
                if rem.is_zero() {
                    break;
                }
                let (g, _) = cv.wait_timeout(guard, rem).unwrap();
                guard = g;
            }
            (1, VoiceRpcResult::TransientError)
        }
        fn cancel_if_connected(&mut self) {}
        fn close(&mut self) {
            self.closed.store(true, Ordering::Release);
        }
    }

    let entered_send = Arc::new(AtomicBool::new(false));
    let cancelled = Arc::new((Mutex::new(false), Condvar::new()));
    let closed = Arc::new(AtomicBool::new(false));
    let cancel_io_called = Arc::new(AtomicBool::new(false));

    let transport = BlockingTransport {
        entered_send: Arc::clone(&entered_send),
        cancelled: Arc::clone(&cancelled),
        closed: Arc::clone(&closed),
    };
    let cancel_io = {
        let cancelled = Arc::clone(&cancelled);
        let cancel_io_called = Arc::clone(&cancel_io_called);
        Arc::new(move || {
            cancel_io_called.store(true, Ordering::Release);
            let (lock, cv) = &*cancelled;
            *lock.lock().unwrap() = true;
            cv.notify_all();
        })
    };

    let hwnd = Arc::new(AtomicIsize::new(0x1001));
    let mailbox = Arc::new(Mutex::new(VecDeque::new()));
    let worker = VoiceWorker::spawn(
        Arc::clone(&hwnd),
        Arc::clone(&mailbox),
        transport,
        cancel_io,
        |_| {},
        (),
    )
    .unwrap();

    worker.send_toggle();
    assert!(wait_until(Duration::from_secs(1), || {
        entered_send.load(Ordering::Acquire)
    }));

    let t0 = Instant::now();
    worker.stop();
    let elapsed = t0.elapsed();
    assert!(
        elapsed < Duration::from_millis(20),
        "Deactivate stop() blocked for {elapsed:?}, expected < 20 ms"
    );
    assert!(cancel_io_called.load(Ordering::Acquire));
    assert!(wait_until(Duration::from_secs(1), || {
        closed.load(Ordering::Acquire)
    }));
    // Stopped worker does not post a spurious TransientError into the mailbox.
    assert!(mailbox.lock().unwrap().is_empty());
}

// ── 2b. Cancel clears waiting toggle & never opens a pipe + atomic HWND ──────

#[test]
fn cancel_clears_waiting_toggle_never_opens_pipe_and_recreated_hwnd_receives_results() {
    struct InspectTransport {
        connected: Arc<AtomicBool>,
        opened_count: Arc<AtomicUsize>,
        sent: Arc<Mutex<Vec<Request>>>,
        conn_id: u64,
    }
    impl VoiceTransport for InspectTransport {
        fn send(&mut self, request: Request) -> (u64, VoiceRpcResult) {
            if !self.connected.swap(true, Ordering::AcqRel) {
                self.opened_count.fetch_add(1, Ordering::SeqCst);
                self.conn_id += 1;
            }
            self.sent.lock().unwrap().push(request);
            (
                self.conn_id,
                VoiceRpcResult::View(VoiceView {
                    epoch: 1,
                    dictation: 1,
                    phase: VoicePhase::Listening,
                    text: "ok".into(),
                    level: 0.2,
                    finished: None,
                }),
            )
        }
        fn cancel_if_connected(&mut self) {
            if self.connected.swap(false, Ordering::AcqRel) {
                self.sent.lock().unwrap().push(Request::VoiceCancel);
            }
        }
        fn close(&mut self) {
            self.connected.store(false, Ordering::Release);
        }
    }

    let connected = Arc::new(AtomicBool::new(false));
    let opened_count = Arc::new(AtomicUsize::new(0));
    let sent = Arc::new(Mutex::new(Vec::new()));
    let notified_hwnds = Arc::new(Mutex::new(Vec::<isize>::new()));
    let result_hwnd = Arc::new(AtomicIsize::new(0x1111));
    let mailbox = Arc::new(Mutex::new(VecDeque::new()));

    let worker = VoiceWorker::spawn(
        Arc::clone(&result_hwnd),
        Arc::clone(&mailbox),
        InspectTransport {
            connected: Arc::clone(&connected),
            opened_count: Arc::clone(&opened_count),
            sent: Arc::clone(&sent),
            conn_id: 0,
        },
        Arc::new(|| {}),
        {
            let notified = Arc::clone(&notified_hwnds);
            move |h| notified.lock().unwrap().push(h)
        },
        (),
    )
    .unwrap();

    // Cancel while disconnected NEVER opens a connection.
    worker.send_cancel();
    std::thread::sleep(Duration::from_millis(30));
    assert_eq!(opened_count.load(Ordering::SeqCst), 0);
    assert!(sent.lock().unwrap().is_empty());

    // Recreate HWND (Finding 10): worker reads the atomic HWND on every post.
    result_hwnd.store(0x2222, Ordering::Release);
    worker.send_toggle();
    assert!(wait_until(Duration::from_secs(1), || {
        !notified_hwnds.lock().unwrap().is_empty()
    }));
    assert_eq!(*notified_hwnds.lock().unwrap(), vec![0x2222]);

    // While worker is blocked on a poll, a pending toggle followed by cancel must
    // clear the waiting toggle so only cancel runs.
    worker.stop();

    struct GateTransport {
        entered_poll: Arc<AtomicBool>,
        release_poll: Arc<(Mutex<bool>, Condvar)>,
        saw_toggle: Arc<AtomicBool>,
        saw_cancel: Arc<AtomicBool>,
    }
    impl VoiceTransport for GateTransport {
        fn send(&mut self, request: Request) -> (u64, VoiceRpcResult) {
            match request {
                Request::VoicePoll { .. } => {
                    self.entered_poll.store(true, Ordering::Release);
                    let (lock, cv) = &*self.release_poll;
                    let mut g = lock.lock().unwrap();
                    while !*g {
                        g = cv.wait(g).unwrap();
                    }
                    (1, VoiceRpcResult::View(VoiceView::default()))
                }
                Request::VoiceToggle => {
                    self.saw_toggle.store(true, Ordering::Release);
                    (1, VoiceRpcResult::View(VoiceView::default()))
                }
                _ => (1, VoiceRpcResult::View(VoiceView::default())),
            }
        }
        fn cancel_if_connected(&mut self) {
            self.saw_cancel.store(true, Ordering::Release);
        }
        fn close(&mut self) {}
    }

    let entered_poll = Arc::new(AtomicBool::new(false));
    let release_poll = Arc::new((Mutex::new(false), Condvar::new()));
    let saw_toggle = Arc::new(AtomicBool::new(false));
    let saw_cancel = Arc::new(AtomicBool::new(false));
    let w2 = VoiceWorker::spawn(
        Arc::new(AtomicIsize::new(0)),
        Arc::new(Mutex::new(VecDeque::new())),
        GateTransport {
            entered_poll: Arc::clone(&entered_poll),
            release_poll: Arc::clone(&release_poll),
            saw_toggle: Arc::clone(&saw_toggle),
            saw_cancel: Arc::clone(&saw_cancel),
        },
        Arc::new(|| {}),
        |_| {},
        (),
    )
    .unwrap();
    w2.send_poll(0);
    assert!(wait_until(Duration::from_secs(1), || {
        entered_poll.load(Ordering::Acquire)
    }));
    w2.send_toggle();
    w2.send_cancel();
    {
        let (lock, cv) = &*release_poll;
        *lock.lock().unwrap() = true;
        cv.notify_all();
    }
    assert!(wait_until(Duration::from_secs(1), || {
        saw_cancel.load(Ordering::Acquire)
    }));
    std::thread::sleep(Duration::from_millis(20));
    assert!(!saw_toggle.load(Ordering::Acquire), "cancel must clear waiting toggle");
    w2.stop();
}

// ── 3. Slow poll keeps the pipe open and keeps the text ──────────────────────

#[test]
fn slow_poll_keeps_pipe_open_and_delivers_finished_text() {
    struct SlowPollTransport {
        connected: bool,
        conn_id: u64,
        closes: Arc<AtomicUsize>,
    }
    impl VoiceTransport for SlowPollTransport {
        fn send(&mut self, request: Request) -> (u64, VoiceRpcResult) {
            if !self.connected {
                self.connected = true;
                self.conn_id += 1;
            }
            match request {
                Request::VoiceToggle => (
                    self.conn_id,
                    VoiceRpcResult::View(VoiceView {
                        epoch: 1,
                        dictation: 1,
                        phase: VoicePhase::Listening,
                        text: "说".into(),
                        level: 0.3,
                        finished: None,
                    }),
                ),
                Request::VoicePoll { ack: 0 } => {
                    // Exceeds the old 80 ms timeout, well within the 2 s worker limit.
                    let delay = Duration::from_millis(140);
                    std::thread::sleep(delay);
                    if delay > voice_state::VOICE_REQUEST_TIMEOUT {
                        self.close();
                        return (self.conn_id, VoiceRpcResult::TransientError);
                    }
                    (self.conn_id, VoiceRpcResult::View(finished_view(1, "慢速回答保留文本")))
                }
                Request::VoicePoll { ack: 1 } => {
                    (self.conn_id, VoiceRpcResult::View(VoiceView::default()))
                }
                _ => (self.conn_id, VoiceRpcResult::View(VoiceView::default())),
            }
        }
        fn cancel_if_connected(&mut self) {
            self.close();
        }
        fn close(&mut self) {
            if self.connected {
                self.connected = false;
                self.closes.fetch_add(1, Ordering::SeqCst);
            }
        }
    }

    let closes = Arc::new(AtomicUsize::new(0));
    let hwnd = Arc::new(AtomicIsize::new(0x3333));
    let mailbox = Arc::new(Mutex::new(VecDeque::new()));
    let worker = VoiceWorker::spawn(
        Arc::clone(&hwnd),
        Arc::clone(&mailbox),
        SlowPollTransport {
            connected: false,
            conn_id: 0,
            closes: Arc::clone(&closes),
        },
        Arc::new(|| {}),
        |_| {},
        (),
    )
    .unwrap();

    let mut ctrl = VoiceController::default();
    let field = FieldSnapshot::same(1);
    let t0 = Instant::now();
    let _ = ctrl.on_toggle(1, false);
    worker.send_toggle();
    assert!(wait_until(Duration::from_secs(1), || {
        !mailbox.lock().unwrap().is_empty()
    }));
    let (conn1, res1) = mailbox.lock().unwrap().pop_front().unwrap();
    let _ = ctrl.on_rpc_result(conn1, res1, field, false, t0);

    // Trigger slow poll (140 ms): pipe must NOT close and finished text must arrive!
    worker.send_poll(0);
    assert!(wait_until(Duration::from_secs(1), || {
        !mailbox.lock().unwrap().is_empty()
    }));
    let (conn2, res2) = mailbox.lock().unwrap().pop_front().unwrap();
    assert_eq!(conn2, conn1, "slow poll must stay on the same pipe connection");
    assert_eq!(closes.load(Ordering::SeqCst), 0);
    let actions = ctrl.on_rpc_result(conn2, res2, field, false, t0 + Duration::from_millis(150));
    assert!(actions.contains(&VoiceClientAction::CommitText {
        connection_id: conn1,
        dictation_id: 1,
        text: "慢速回答保留文本".into(),
    }));

    worker.stop();
}

// ── 4 & 5. Focus moves between answer & write; password appears later ────────

struct FakeCommitHost {
    ctrl: VoiceController,
    field: FieldSnapshot,
    composing: bool,
    composition_committed: usize,
    password_on_pre_write: bool,
    password_in_session: bool,
    focus_moved_in_session: bool,
    refuse_async_request: bool,
    refuse_in_session_write: bool,
    queued_write: Option<(u64, u64, String)>,
    written_texts: Vec<String>,
    cancelled: usize,
    now: Instant,
}

impl FakeCommitHost {
    fn new(now: Instant) -> Self {
        Self {
            ctrl: VoiceController::default(),
            field: FieldSnapshot::same(1),
            composing: false,
            composition_committed: 0,
            password_on_pre_write: false,
            password_in_session: false,
            focus_moved_in_session: false,
            refuse_async_request: false,
            refuse_in_session_write: false,
            queued_write: None,
            written_texts: Vec::new(),
            cancelled: 0,
            now,
        }
    }

    fn run_actions(&mut self, actions: Vec<VoiceClientAction>) {
        for action in actions {
            match action {
                VoiceClientAction::CommitOpenComposition => {
                    self.composition_committed += 1;
                    self.composing = false;
                }
                VoiceClientAction::CommitText {
                    connection_id,
                    dictation_id,
                    text,
                } => {
                    execute_voice_commit_request(self, connection_id, dictation_id, text);
                }
                _ => {}
            }
        }
    }

    fn run_queued_edit_session(&mut self) {
        let Some((conn_id, dictation_id, text)) = self.queued_write.take() else {
            return;
        };
        let outcome = if self.ctrl.is_written(conn_id, dictation_id) {
            SessionWriteOutcome::AlreadyWritten
        } else if !self.ctrl.is_active()
            || self.password_in_session
            || self.focus_moved_in_session
            || self.field.context != FieldMatch::Same
            || self.field.hwnd != FieldMatch::Same
            || self.field.blocked_or_password
        {
            SessionWriteOutcome::FocusOrPasswordBlocked
        } else if self.composing || self.refuse_in_session_write {
            SessionWriteOutcome::Refused
        } else {
            self.written_texts.push(text);
            SessionWriteOutcome::Written
        };

        let mut follow_up = Vec::new();
        let mut pair = (&mut *self, &mut follow_up);
        finish_voice_commit_session(
            &mut pair,
            outcome,
            |(host, out)| {
                host.cancelled += 1;
                **out = host.ctrl.on_cancel();
            },
            |(host, out)| {
                **out = host.ctrl.on_commit_succeeded(conn_id, dictation_id);
            },
            |(host, out)| {
                **out = host.ctrl.on_commit_refused(conn_id, dictation_id, host.now);
            },
        );
        self.run_actions(follow_up);
    }
}

impl VoiceCommitHost for FakeCommitHost {
    fn check_pre_write(&mut self) -> PreWriteCheck {
        if self.field.context == FieldMatch::Different
            || self.field.hwnd == FieldMatch::Different
            || self.field.blocked_or_password
            || self.password_on_pre_write
        {
            return PreWriteCheck::FocusOrPasswordBlocked;
        }
        if self.field.context == FieldMatch::Unknown || self.field.hwnd == FieldMatch::Unknown {
            return PreWriteCheck::FieldUnknown;
        }
        if self.composing {
            return PreWriteCheck::CompositionOpen;
        }
        PreWriteCheck::Ready
    }

    fn request_async_write(&mut self, connection_id: u64, dictation_id: u64, text: String) -> bool {
        if self.refuse_async_request {
            return false;
        }
        self.queued_write = Some((connection_id, dictation_id, text));
        true
    }

    fn cancel_voice(&mut self) {
        self.cancelled += 1;
        let _ = self.ctrl.on_cancel();
    }

    fn on_commit_refused(&mut self, connection_id: u64, dictation_id: u64) {
        let _ = self.ctrl.on_commit_refused(connection_id, dictation_id, self.now);
    }
}

#[test]
fn focus_moves_between_answer_and_write_drops_text_without_writing() {
    let t0 = Instant::now();
    let mut host = FakeCommitHost::new(t0);
    let _ = host.ctrl.on_toggle(1, false);

    // Case A: focus moves BEFORE the RPC answer is processed.
    host.field.context = FieldMatch::Different;
    let actions = host.ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(finished_view(1, "焦点已切走")),
        host.field,
        false,
        t0,
    );
    host.run_actions(actions);
    assert!(host.written_texts.is_empty());
    assert!(host.queued_write.is_none());
    assert!(!host.ctrl.is_active());

    // Case B: focus is valid when answer arrives & edit session is queued,
    // then focus moves BEFORE DoEditSession executes.
    host.field = FieldSnapshot::same(2);
    let _ = host.ctrl.on_toggle(2, false);
    let actions = host.ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(finished_view(2, "会话前切走")),
        host.field,
        false,
        t0,
    );
    host.run_actions(actions);
    assert!(host.queued_write.is_some());

    host.focus_moved_in_session = true;
    host.run_queued_edit_session();
    assert!(host.written_texts.is_empty());
    assert!(!host.ctrl.is_written(1, 2));
    assert!(!host.ctrl.is_active());
}

#[test]
fn password_appearing_later_cancels_before_write_and_inside_edit_session() {
    let t0 = Instant::now();
    let mut host = FakeCommitHost::new(t0);

    // Case A: password appears dynamically at poll time (native ES_PASSWORD / EM_GETPASSWORDCHAR).
    let _ = host.ctrl.on_toggle(1, false);
    host.field.blocked_or_password = true;
    let actions = host.ctrl.on_poll_tick(host.field, false, t0);
    assert!(actions.contains(&VoiceClientAction::SendCancel));
    assert!(!host.ctrl.is_active());

    // Case B: password scope appears on the SAME context right before DoEditSession runs.
    host.field = FieldSnapshot::same(2);
    let _ = host.ctrl.on_toggle(2, false);
    let actions = host.ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(finished_view(3, "绝密口令")),
        host.field,
        false,
        t0,
    );
    host.run_actions(actions);
    assert!(host.queued_write.is_some());

    host.password_in_session = true;
    host.run_queued_edit_session();
    assert!(host.written_texts.is_empty());
    assert!(!host.ctrl.is_written(1, 3));
    assert!(!host.ctrl.is_active());
}

// ── 6. Refusal at the 10 s open-composition rule (Amendment 1 rule 1) ────────

#[test]
fn refusal_at_10s_open_composition_rule_preserves_composition_and_retries_voice_10s() {
    let t0 = Instant::now();
    let mut host = FakeCommitHost::new(t0);
    host.composing = true;
    let _ = host.ctrl.on_toggle(1, false);

    // Finished text arrives while composition is open.
    let actions = host.ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(finished_view(5, "等待的语音")),
        host.field,
        true,
        t0,
    );
    host.run_actions(actions);
    assert_eq!(host.composition_committed, 0);
    assert!(host.written_texts.is_empty());

    // At +10 s, Step 1a commits the COMPOSITION alone without touching voice text.
    host.now = t0 + VOICE_COMMIT_TIMEOUT;
    let actions = host.ctrl.on_poll_tick(host.field, true, host.now);
    assert!(actions.contains(&VoiceClientAction::CommitOpenComposition));
    assert!(!actions
        .iter()
        .any(|a| matches!(a, VoiceClientAction::CommitText { .. })));
    host.run_actions(actions);
    assert_eq!(host.composition_committed, 1);
    assert!(!host.composing);

    // Step 1b: composition has ended, FIRST try to write voice text is REFUSED by host!
    host.refuse_async_request = true;
    let t_first_write = host.now + Duration::from_millis(100);
    host.now = t_first_write;
    let actions = host.ctrl.on_composition_ended(host.field, host.now);
    host.run_actions(actions);
    // Voice text must NOT be dropped on first refusal (fresh 10 s window started at t_first_write).
    assert!(host.ctrl.has_pending_commit());
    assert_eq!(host.ctrl.pending_ack(), 0);

    // 5 seconds into Step 1b, host stops refusing -> voice text writes cleanly!
    host.refuse_async_request = false;
    host.now = t_first_write + Duration::from_secs(5);
    let actions = host.ctrl.on_poll_tick(host.field, false, host.now);
    host.run_actions(actions);
    host.run_queued_edit_session();
    assert_eq!(host.written_texts, vec!["等待的语音"]);
    assert_eq!(host.ctrl.pending_ack(), 5);
    assert!(host.ctrl.is_written(1, 5));
}

// ── 7. Server restart with dictation ids restarting from 1 ───────────────────

#[test]
fn server_restart_with_ids_from_1_writes_new_dictation_while_same_conn_dedups() {
    let t0 = Instant::now();
    let mut host = FakeCommitHost::new(t0);

    // Connection 1 delivers dictation id = 1 and writes it.
    let _ = host.ctrl.on_toggle(1, false);
    let actions = host.ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(finished_view(1, "第一次听写")),
        host.field,
        false,
        t0,
    );
    host.run_actions(actions);
    host.run_queued_edit_session();
    assert_eq!(host.written_texts, vec!["第一次听写"]);
    assert!(host.ctrl.is_written(1, 1));

    // Duplicate delivery on the SAME connection 1 is NOT written again.
    let dup_actions = host.ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(finished_view(1, "第一次听写")),
        host.field,
        false,
        t0 + Duration::from_millis(80),
    );
    assert!(dup_actions.contains(&VoiceClientAction::SendPoll { ack: 1 }));
    host.run_actions(dup_actions);
    host.run_queued_edit_session();
    assert_eq!(host.written_texts, vec!["第一次听写"]);

    // Idle completes connection 1.
    let _ = host.ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView::default()),
        host.field,
        false,
        t0 + Duration::from_millis(160),
    );

    // Server restarts (even with the same or unknown PID!) -> worker opens
    // connection 2 and server starts dictation ids from 1 again.
    let _ = host.ctrl.on_toggle(1, false);
    let actions = host.ctrl.on_rpc_result(
        2,
        VoiceRpcResult::View(finished_view(1, "重启后第一次")),
        host.field,
        false,
        t0 + Duration::from_secs(1),
    );
    host.run_actions(actions);
    host.run_queued_edit_session();
    assert_eq!(host.written_texts, vec!["第一次听写", "重启后第一次"]);
    assert!(host.ctrl.is_written(2, 1));
}
