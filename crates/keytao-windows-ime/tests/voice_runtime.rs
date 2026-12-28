//! Host-runnable (macOS/Linux) fake-seam tests exercising the real Windows voice
//! worker inbox, pipe-opening stop seam, state-driven window sync loop, and
//! commit-decision code that ships in `voice_runtime.rs` and `voice_state.rs`.

#[allow(dead_code)]
#[path = "../src/voice_state.rs"]
mod voice_state;

#[allow(dead_code)]
#[path = "../src/voice_runtime.rs"]
mod voice_runtime;

use std::{
    cell::RefCell,
    collections::VecDeque,
    rc::Rc,
    sync::{
        atomic::{AtomicBool, AtomicIsize, AtomicUsize, Ordering},
        Arc, Condvar, Mutex,
    },
    time::{Duration, Instant},
};

use keytao_ime_ipc::{Request, VoicePhase, VoiceView};
use voice_runtime::{
    execute_voice_commit_request, finish_voice_commit_session, on_edit_session_guard_exit_with,
    sync_voice_window_from_message_with, sync_voice_window_with, DetachedWindowSlot,
    ManagedVoiceTransport, PipeRequestError, PreWriteCheck, ReattachOutcome, SessionWriteOutcome,
    VoiceCommitHost, VoicePipeBackend, VoiceSyncHost, VoiceTransport, VoiceWindowDesired,
    VoiceWorker, MAX_VOICE_WINDOW_SYNC_CONTINUATIONS, MAX_VOICE_WINDOW_SYNC_PASSES,
};
use voice_state::{
    FieldMatch, FieldSnapshot, VoiceClientAction, VoiceController, VoiceRpcResult,
    VOICE_COMMIT_TIMEOUT, VOICE_REQUEST_TIMEOUT,
};

fn finished_view(finished_id: u64, text: &str) -> VoiceView {
    VoiceView {
        epoch: finished_id + 1,
        dictation: 0,
        phase: VoicePhase::Hidden,
        text: String::new(),
        level: 0.0,
        finished_id: Some(finished_id),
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

// ── 1. State-driven window sync + reentrancy during EACH window call ─────────

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum WindowCall {
    EnsureWindow,
    SetPollTimer,
    KillPollTimer,
    UploadAndShow,
    Hide,
    ClearBackdrop,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ReentrantEvent {
    FocusChange,
    Cancel,
    DpiChange,
    RpcResult,
}

#[derive(Default)]
struct FakeVoiceWindow {
    created: bool,
    visible: bool,
    poll_timer_active: bool,
    anim_timer_active: bool,
    displayed_view: Option<VoiceView>,
    displayed_dpi_gen: usize,
    render_count: usize,
    backdrop_clears: usize,
    destroyed: bool,
}

type OneShotSyncHook = Box<dyn FnOnce(&Rc<RefCell<FakeSyncState>>)>;
type RepeatingSyncHook = Box<dyn FnMut(&Rc<RefCell<FakeSyncState>>)>;

struct FakeSyncState {
    ctrl: VoiceController,
    slot: DetachedWindowSlot<FakeVoiceWindow>,
    composing: bool,
    dpi_gen: usize,
    in_edit_session: bool,
    edit_session_depth: usize,
    post_sync_count: usize,
    queued_sync_messages: usize,
    destroyed_windows: usize,
    mailbox: VecDeque<(u64, VoiceRpcResult)>,
    worker_cancels: usize,
    worker_toggles: usize,
    window_calls: Vec<WindowCall>,
    hook: Option<(WindowCall, OneShotSyncHook)>,
    repeating_hook: Option<(WindowCall, RepeatingSyncHook)>,
}

impl Default for FakeSyncState {
    fn default() -> Self {
        Self {
            ctrl: VoiceController::default(),
            slot: DetachedWindowSlot::default(),
            composing: false,
            dpi_gen: 1,
            in_edit_session: false,
            edit_session_depth: 0,
            post_sync_count: 0,
            queued_sync_messages: 0,
            destroyed_windows: 0,
            mailbox: VecDeque::new(),
            worker_cancels: 0,
            worker_toggles: 0,
            window_calls: Vec::new(),
            hook: None,
            repeating_hook: None,
        }
    }
}

struct FakeSyncHost {
    state: Rc<RefCell<FakeSyncState>>,
}

impl FakeSyncHost {
    fn new() -> Self {
        Self {
            state: Rc::new(RefCell::new(FakeSyncState::default())),
        }
    }

    fn fire_hook(&self, call: WindowCall) {
        self.state.borrow_mut().window_calls.push(call);
        let one_shot = {
            let mut st = self.state.borrow_mut();
            if st.hook.as_ref().is_some_and(|(target, _)| *target == call) {
                st.hook.take().map(|(_, cb)| cb)
            } else {
                None
            }
        };
        if let Some(cb) = one_shot {
            cb(&self.state);
        }
        let repeating = {
            let mut st = self.state.borrow_mut();
            if st
                .repeating_hook
                .as_ref()
                .is_some_and(|(target, _)| *target == call)
            {
                st.repeating_hook.take()
            } else {
                None
            }
        };
        if let Some((target, mut cb)) = repeating {
            cb(&self.state);
            let mut st = self.state.borrow_mut();
            if st.repeating_hook.is_none() {
                st.repeating_hook = Some((target, cb));
            }
        }
    }

    fn run_actions(&self, actions: Vec<VoiceClientAction>, sync_now: bool) {
        {
            let mut st = self.state.borrow_mut();
            for action in actions {
                match action {
                    VoiceClientAction::SendToggle => st.worker_toggles += 1,
                    VoiceClientAction::SendCancel => st.worker_cancels += 1,
                    _ => {}
                }
            }
            st.slot.mark_dirty();
        }
        if sync_now {
            sync_voice_window_with(self);
        }
    }

    fn cancel_voice(&self) {
        let actions = self.state.borrow_mut().ctrl.on_cancel();
        if !actions.is_empty() {
            self.run_actions(actions, true);
        }
    }

    fn enter_edit_session(&self) {
        let mut st = self.state.borrow_mut();
        st.edit_session_depth += 1;
        st.in_edit_session = true;
    }

    fn exit_edit_session(&self) {
        {
            let mut st = self.state.borrow_mut();
            st.edit_session_depth = st.edit_session_depth.saturating_sub(1);
            st.in_edit_session = st.edit_session_depth > 0;
        }
        on_edit_session_guard_exit_with(self);
    }

    fn pump_one_sync_message(&self) -> bool {
        {
            let mut st = self.state.borrow_mut();
            if st.queued_sync_messages == 0 {
                return false;
            }
            st.queued_sync_messages -= 1;
            st.slot.on_sync_message_received();
        }
        sync_voice_window_from_message_with(self);
        true
    }

    fn drain_mailbox(&self, sync_now: bool) {
        let items: Vec<(u64, VoiceRpcResult)> = {
            let mut st = self.state.borrow_mut();
            if !st.slot.begin_result_drain() {
                return;
            }
            st.mailbox.drain(..).collect()
        };
        for (conn_id, result) in items {
            let actions = {
                let mut st = self.state.borrow_mut();
                let composing = st.composing;
                st.ctrl.on_rpc_result(
                    conn_id,
                    result,
                    FieldSnapshot::same(1),
                    composing,
                    Instant::now(),
                )
            };
            self.run_actions(actions, sync_now);
        }
    }
}

impl VoiceSyncHost for FakeSyncHost {
    type Window = FakeVoiceWindow;
    type Caret = (i32, i32);

    fn in_edit_session(&self) -> bool {
        self.state.borrow().in_edit_session
    }

    fn begin_sync_pass(&self) -> Option<(u64, FakeVoiceWindow, VoiceWindowDesired<(i32, i32)>)> {
        let mut st = self.state.borrow_mut();
        if st.slot.is_detached() {
            st.slot.mark_dirty();
            return None;
        }
        let (display_or_dpi_changed, anim_tick) = st.slot.take_sync_flags();
        let composing = st.composing;
        let desired = VoiceWindowDesired {
            view: st.ctrl.visible_view(composing).cloned(),
            caret: None,
            poll_timer_wanted: st.ctrl.wants_poll_timer(),
            hide_immediately: st.ctrl.should_hide_immediately(composing),
            display_or_dpi_changed,
            anim_tick,
        };
        let create = desired.needs_window();
        let (epoch, win) = st.slot.detach(create, FakeVoiceWindow::default)?;
        Some((epoch, win, desired))
    }

    fn sync_window(&self, win: &mut FakeVoiceWindow, desired: VoiceWindowDesired<(i32, i32)>) {
        if desired.poll_timer_wanted {
            if !win.created {
                self.fire_hook(WindowCall::EnsureWindow);
                win.created = true;
            }
            if !win.poll_timer_active {
                self.fire_hook(WindowCall::SetPollTimer);
                win.poll_timer_active = true;
            }
        } else if win.poll_timer_active {
            self.fire_hook(WindowCall::KillPollTimer);
            win.poll_timer_active = false;
        }

        if desired.display_or_dpi_changed && win.created {
            self.fire_hook(WindowCall::ClearBackdrop);
            win.backdrop_clears += 1;
        }

        match desired.view {
            Some(view) => {
                if !win.created {
                    self.fire_hook(WindowCall::EnsureWindow);
                    win.created = true;
                }
                let need_redraw = !win.visible
                    || win.displayed_view.as_ref() != Some(&view)
                    || desired.display_or_dpi_changed
                    || desired.anim_tick;
                if need_redraw {
                    self.fire_hook(WindowCall::UploadAndShow);
                    win.visible = true;
                    win.render_count += 1;
                    win.displayed_dpi_gen = self.state.borrow().dpi_gen;
                    let animated = matches!(
                        view.phase,
                        VoicePhase::Listening | VoicePhase::Converting
                    );
                    win.displayed_view = Some(view);
                    win.anim_timer_active = animated;
                }
            }
            None => {
                win.displayed_view = None;
                if win.visible {
                    self.fire_hook(WindowCall::Hide);
                    win.visible = false;
                }
                win.anim_timer_active = false;
            }
        }
    }

    fn finish_sync_pass(&self, epoch: u64, win: FakeVoiceWindow) -> ReattachOutcome<FakeVoiceWindow> {
        self.state.borrow_mut().slot.reattach(epoch, win)
    }

    fn destroy_window(&self, mut win: FakeVoiceWindow) {
        win.destroyed = true;
        self.state.borrow_mut().destroyed_windows += 1;
    }

    fn drain_results(&self) {
        self.drain_mailbox(false);
    }

    fn needs_another_pass(&self) -> bool {
        self.state.borrow().slot.is_dirty()
    }

    fn mark_sync_needed_in_edit_session(&self) {
        self.state
            .borrow_mut()
            .slot
            .mark_sync_needed_in_edit_session();
    }

    fn take_sync_needed_after_edit(&self) -> bool {
        self.state.borrow_mut().slot.take_sync_needed_after_edit()
    }

    fn reset_sync_continuations(&self) {
        self.state.borrow_mut().slot.reset_sync_continuations();
    }

    fn consume_sync_continuation(&self) -> bool {
        self.state.borrow_mut().slot.consume_sync_continuation()
    }

    fn post_sync_message_once(&self) {
        let mut st = self.state.borrow_mut();
        if st.in_edit_session {
            st.slot.mark_sync_needed_in_edit_session();
            return;
        }
        if !st.slot.try_mark_sync_message_posted() {
            return;
        }
        st.post_sync_count += 1;
        st.queued_sync_messages += 1;
        assert!(
            st.queued_sync_messages <= 1,
            "at most one VOICE_SYNC_WINDOW_MESSAGE may be in the queue"
        );
    }
}

#[test]
fn reentrant_deactivate_while_detached_destroys_window_instead_of_orphaning() {
    let host = FakeSyncHost::new();
    let actions = host.state.borrow_mut().ctrl.on_toggle(1, false, Instant::now());
    host.state.borrow_mut().hook = Some((
        WindowCall::EnsureWindow,
        Box::new(|state| {
            let mut st = state.borrow_mut();
            let _ = st.ctrl.on_cancel();
            assert!(st.slot.deactivate().is_none());
        }),
    ));
    host.run_actions(actions, true);

    let st = host.state.borrow();
    assert_eq!(st.destroyed_windows, 1);
    assert!(st.slot.as_ref().is_none());
}

#[test]
fn reentrant_focus_cancel_dpi_and_result_are_reconciled_during_each_window_call() {
    let all_calls = [
        WindowCall::EnsureWindow,
        WindowCall::SetPollTimer,
        WindowCall::UploadAndShow,
        WindowCall::KillPollTimer,
        WindowCall::Hide,
        WindowCall::ClearBackdrop,
    ];
    let all_events = [
        ReentrantEvent::FocusChange,
        ReentrantEvent::Cancel,
        ReentrantEvent::DpiChange,
        ReentrantEvent::RpcResult,
    ];

    for call in all_calls {
        for event in all_events {
            let host = FakeSyncHost::new();
            let t0 = Instant::now();

            // Drive into the exact state right before `call` will execute.
            match call {
                WindowCall::EnsureWindow | WindowCall::SetPollTimer => {
                    let actions = host.state.borrow_mut().ctrl.on_toggle(1, false, Instant::now());
                    // Put Converting view in state so UploadAndShow also runs after EnsureWindow/SetPollTimer.
                    let _ = host.state.borrow_mut().ctrl.on_rpc_result(
                        1,
                        VoiceRpcResult::View(VoiceView {
                            epoch: 2,
                            dictation: 1,
                            phase: VoicePhase::Converting,
                            text: "转换中".into(),
                            level: 0.0,
                            finished_id: None,
                            finished: None,
                        }),
                        FieldSnapshot::same(1),
                        false,
                        t0,
                    );
                    // Attach the reentrant hook BEFORE syncing.
                    attach_reentrant_hook(&host, call, event, t0);
                    host.run_actions(actions, true);
                }
                WindowCall::UploadAndShow => {
                    // Window & poll timer already exist; now show a static error view (NoModel)
                    // so DPI change during UploadAndShow must re-render even a static bar!
                    let actions = host.state.borrow_mut().ctrl.on_toggle(1, false, Instant::now());
                    host.run_actions(actions, true);
                    let view = if event == ReentrantEvent::DpiChange {
                        VoiceView {
                            epoch: 2,
                            dictation: 1,
                            phase: VoicePhase::NoModel,
                            text: String::new(),
                            level: 0.0,
                            finished_id: None,
                            finished: None,
                        }
                    } else {
                        VoiceView {
                            epoch: 2,
                            dictation: 1,
                            phase: VoicePhase::Converting,
                            text: "转换中".into(),
                            level: 0.0,
                            finished_id: None,
                            finished: None,
                        }
                    };
                    let actions = host.state.borrow_mut().ctrl.on_rpc_result(
                        1,
                        VoiceRpcResult::View(view),
                        FieldSnapshot::same(1),
                        false,
                        t0,
                    );
                    attach_reentrant_hook(&host, call, event, t0);
                    host.run_actions(actions, true);
                }
                WindowCall::KillPollTimer | WindowCall::Hide => {
                    // Start active & visible in Converting first.
                    let a1 = host.state.borrow_mut().ctrl.on_toggle(1, false, Instant::now());
                    host.run_actions(a1, true);
                    let a2 = host.state.borrow_mut().ctrl.on_rpc_result(
                        1,
                        VoiceRpcResult::View(VoiceView {
                            epoch: 2,
                            dictation: 1,
                            phase: VoicePhase::Converting,
                            text: "转换中".into(),
                            level: 0.0,
                            finished_id: None,
                            finished: None,
                        }),
                        FieldSnapshot::same(1),
                        false,
                        t0,
                    );
                    host.run_actions(a2, true);
                    // Now transition to idle (triggers KillPollTimer + Hide).
                    let a3 = host.state.borrow_mut().ctrl.on_rpc_result(
                        1,
                        VoiceRpcResult::View(VoiceView::default()),
                        FieldSnapshot::same(1),
                        false,
                        t0 + Duration::from_millis(80),
                    );
                    attach_reentrant_hook(&host, call, event, t0);
                    host.run_actions(a3, true);
                }
                WindowCall::ClearBackdrop => {
                    let a1 = host.state.borrow_mut().ctrl.on_toggle(1, false, Instant::now());
                    host.run_actions(a1, true);
                    let a2 = host.state.borrow_mut().ctrl.on_rpc_result(
                        1,
                        VoiceRpcResult::View(VoiceView {
                            epoch: 2,
                            dictation: 1,
                            phase: VoicePhase::Converting,
                            text: "转换中".into(),
                            level: 0.0,
                            finished_id: None,
                            finished: None,
                        }),
                        FieldSnapshot::same(1),
                        false,
                        t0,
                    );
                    host.run_actions(a2, true);
                    host.state.borrow_mut().slot.mark_display_dirty();
                    attach_reentrant_hook(&host, call, event, t0);
                    sync_voice_window_with(&host);
                }
            }

            let st = host.state.borrow();
            assert!(
                st.window_calls.contains(&call),
                "test setup failed to exercise {call:?} for {event:?}"
            );
            let win = st.slot.as_ref().expect("window should be reattached");
            match event {
                ReentrantEvent::FocusChange | ReentrantEvent::Cancel => {
                    assert!(
                        !win.visible,
                        "window stayed visible after {event:?} during {call:?}"
                    );
                    assert!(
                        !win.poll_timer_active,
                        "poll timer stayed active after {event:?} during {call:?}"
                    );
                    assert!(
                        !win.anim_timer_active,
                        "anim timer stayed active after {event:?} during {call:?}"
                    );
                    if matches!(
                        call,
                        WindowCall::EnsureWindow
                            | WindowCall::SetPollTimer
                            | WindowCall::UploadAndShow
                            | WindowCall::ClearBackdrop
                    ) {
                        assert!(
                            st.worker_cancels >= 1,
                            "SendCancel must reach worker even while detached during {call:?}"
                        );
                    }
                }
                ReentrantEvent::DpiChange => {
                    assert!(
                        win.backdrop_clears >= 1,
                        "DPI change during {call:?} must clear backdrop on next pass"
                    );
                    if win.visible {
                        assert_eq!(
                            win.displayed_dpi_gen, 2,
                            "DPI change during {call:?} must re-render at the new DPI"
                        );
                    }
                }
                ReentrantEvent::RpcResult => {
                    assert!(
                        st.mailbox.is_empty(),
                        "mailbox item arriving during {call:?} must be drained on reattach"
                    );
                    if matches!(
                        call,
                        WindowCall::EnsureWindow
                            | WindowCall::SetPollTimer
                            | WindowCall::UploadAndShow
                            | WindowCall::ClearBackdrop
                    ) {
                        assert_eq!(
                            win.displayed_view.as_ref().map(|v| v.text.as_str()),
                            Some("重入结果"),
                            "reentrant RPC result during {call:?} must be shown after reattach"
                        );
                    }
                }
            }
        }
    }
}

fn attach_reentrant_hook(
    host: &FakeSyncHost,
    call: WindowCall,
    event: ReentrantEvent,
    _t0: Instant,
) {
    host.state.borrow_mut().hook = Some((
        call,
        Box::new(move |state| {
            let reentrant_host = FakeSyncHost {
                state: Rc::clone(state),
            };
            match event {
                ReentrantEvent::FocusChange => {
                    // Simulate OnSetFocus -> cancel_voice while window is detached!
                    reentrant_host.cancel_voice();
                }
                ReentrantEvent::Cancel => {
                    reentrant_host.cancel_voice();
                }
                ReentrantEvent::DpiChange => {
                    {
                        let mut st = state.borrow_mut();
                        st.dpi_gen = 2;
                        st.slot.mark_display_dirty();
                    }
                    sync_voice_window_with(&reentrant_host);
                }
                ReentrantEvent::RpcResult => {
                    state.borrow_mut().mailbox.push_back((
                        1,
                        VoiceRpcResult::View(VoiceView {
                            epoch: 9,
                            dictation: 1,
                            phase: VoicePhase::Listening,
                            text: "重入结果".into(),
                            level: 0.4,
                            finished_id: None,
                            finished: None,
                        }),
                    ));
                    // Simulate VOICE_RPC_RESULT_MESSAGE arriving while detached.
                    reentrant_host.drain_mailbox(true);
                }
            }
        }),
    ));
}

#[test]
fn sync_loop_hits_pass_limit_and_continues_via_posted_message() {
    let host = FakeSyncHost::new();
    let t0 = Instant::now();
    let actions = host.state.borrow_mut().ctrl.on_toggle(1, false, Instant::now());
    let _ = host.state.borrow_mut().ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView {
            epoch: 2,
            dictation: 1,
            phase: VoicePhase::Listening,
            text: "循环保护".into(),
            level: 0.2,
            finished_id: None,
            finished: None,
        }),
        FieldSnapshot::same(1),
        false,
        t0,
    );
    // Every UploadAndShow marks display dirty again -> must stop at MAX_VOICE_WINDOW_SYNC_PASSES
    // and post a continuation message instead of looping forever.
    host.state.borrow_mut().repeating_hook = Some((
        WindowCall::UploadAndShow,
        Box::new(|state| {
            state.borrow_mut().slot.mark_display_dirty();
        }),
    ));
    host.run_actions(actions, true);

    let st = host.state.borrow();
    let win = st.slot.as_ref().unwrap();
    assert_eq!(win.render_count, MAX_VOICE_WINDOW_SYNC_PASSES);
    assert_eq!(st.post_sync_count, 1);
    assert!(st.slot.is_dirty());
}

#[test]
fn anim_tick_reads_state_and_stops_when_nothing_is_to_be_shown() {
    let host = FakeSyncHost::new();
    let t0 = Instant::now();
    let a1 = host.state.borrow_mut().ctrl.on_toggle(1, false, Instant::now());
    host.run_actions(a1, true);
    let a2 = host.state.borrow_mut().ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView {
            epoch: 2,
            dictation: 1,
            phase: VoicePhase::Converting,
            text: "动画中".into(),
            level: 0.0,
            finished_id: None,
            finished: None,
        }),
        FieldSnapshot::same(1),
        false,
        t0,
    );
    host.run_actions(a2, true);
    assert!(host.state.borrow().slot.as_ref().unwrap().anim_timer_active);

    // State transitions to Hidden without syncing yet; anim timer fires ->
    // must draw from state (Hidden), hide window, and stop itself!
    {
        let mut st = host.state.borrow_mut();
        let _ = st.ctrl.on_cancel();
        st.slot.mark_anim_tick();
    }
    sync_voice_window_with(&host);
    let st = host.state.borrow();
    let win = st.slot.as_ref().unwrap();
    assert!(!win.visible);
    assert!(!win.anim_timer_active);
    assert!(!win.poll_timer_active);
}

#[test]
fn edit_session_defers_all_window_calls_to_posted_message() {
    let host = FakeSyncHost::new();
    let t0 = Instant::now();
    host.enter_edit_session();
    {
        let mut st = host.state.borrow_mut();
        let _ = st.ctrl.on_toggle(1, false, Instant::now());
        let _ = st.ctrl.on_rpc_result(
            1,
            VoiceRpcResult::View(VoiceView {
                epoch: 2,
                dictation: 1,
                phase: VoicePhase::Listening,
                text: "锁内不碰窗口".into(),
                level: 0.5,
                finished_id: None,
                finished: None,
            }),
            FieldSnapshot::same(1),
            false,
            t0,
        );
    }
    sync_voice_window_with(&host);
    {
        let st = host.state.borrow();
        assert!(
            st.window_calls.is_empty(),
            "must perform ZERO window calls while inside DoEditSession: {:?}",
            st.window_calls
        );
        assert_eq!(st.post_sync_count, 0);
        assert_eq!(st.queued_sync_messages, 0);
        assert!(st.slot.is_dirty());
    }

    // Last guard exits -> posts VOICE_SYNC_WINDOW_MESSAGE once.
    host.exit_edit_session();
    assert_eq!(host.state.borrow().post_sync_count, 1);
    assert_eq!(host.state.borrow().queued_sync_messages, 1);

    // Pumped VOICE_SYNC_WINDOW_MESSAGE runs sync_voice_window outside the lock.
    assert!(host.pump_one_sync_message());
    let st = host.state.borrow();
    let win = st.slot.as_ref().unwrap();
    assert!(win.visible);
    assert!(win.poll_timer_active);
    assert_eq!(
        win.displayed_view.as_ref().map(|v| v.text.as_str()),
        Some("锁内不碰窗口")
    );
}

#[test]
fn voice_sync_never_posts_in_edit_session_and_caps_continuations_at_4() {
    let host = FakeSyncHost::new();
    let t0 = Instant::now();
    // 1. Pre-queued VOICE_SYNC_WINDOW_MESSAGE pumped inside a nested COM modal
    // loop during nested edit sessions must NEVER re-post while any guard is set,
    // and must post ONCE only when the outermost guard ends.
    host.post_sync_message_once();
    // Second request while one is already queued keeps at most 1 in the queue.
    host.post_sync_message_once();
    assert_eq!(host.state.borrow().queued_sync_messages, 1);
    assert_eq!(host.state.borrow().post_sync_count, 1);

    host.enter_edit_session();
    host.enter_edit_session();
    {
        let mut st = host.state.borrow_mut();
        let _ = st.ctrl.on_toggle(1, false, Instant::now());
        let _ = st.ctrl.on_rpc_result(
            1,
            VoiceRpcResult::View(VoiceView {
                epoch: 2,
                dictation: 1,
                phase: VoicePhase::Listening,
                text: "嵌套消息泵".into(),
                level: 0.5,
                finished_id: None,
                finished: None,
            }),
            FieldSnapshot::same(1),
            false,
            t0,
        );
    }
    // Nested COM pump dispatches the pre-queued message during DoEditSession:
    // must NOT re-post (queue drains to 0, no 100% CPU spin loop).
    assert!(host.pump_one_sync_message());
    assert_eq!(host.state.borrow().queued_sync_messages, 0);
    assert_eq!(host.state.borrow().post_sync_count, 1);
    // Additional sync requests during DoEditSession still post nothing.
    sync_voice_window_with(&host);
    host.post_sync_message_once();
    assert_eq!(host.state.borrow().queued_sync_messages, 0);
    assert_eq!(host.state.borrow().post_sync_count, 1);

    // Inner guard exits: outer guard is still active -> still 0 posts!
    host.exit_edit_session();
    assert_eq!(host.state.borrow().queued_sync_messages, 0);
    assert_eq!(host.state.borrow().post_sync_count, 1);

    // Last guard exits: posts ONCE!
    host.exit_edit_session();
    assert_eq!(host.state.borrow().queued_sync_messages, 1);
    assert_eq!(host.state.borrow().post_sync_count, 2);

    // 2. Persistent reentrant dirty-marker: after 8 passes, at most 4 posted
    // continuations run, then syncing stops until the next real event / timer tick.
    host.state.borrow_mut().post_sync_count = 0;
    host.state.borrow_mut().repeating_hook = Some((
        WindowCall::UploadAndShow,
        Box::new(|state| {
            state.borrow_mut().slot.mark_display_dirty();
        }),
    ));
    // Initial real event runs 8 passes and posts continuation #1.
    assert!(host.pump_one_sync_message());
    // Clear the first message, now drive a fresh real event from continuation count 0.
    host.state.borrow_mut().queued_sync_messages = 0;
    host.state.borrow_mut().slot.on_sync_message_received();
    host.state.borrow_mut().post_sync_count = 0;
    host.state.borrow_mut().slot.as_ref().unwrap();
    let renders_before = host.state.borrow().slot.as_ref().unwrap().render_count;

    sync_voice_window_with(&host);
    let mut pumped = 0usize;
    while host.pump_one_sync_message() {
        pumped += 1;
        assert!(pumped <= 10, "continuation loop must terminate");
    }
    assert_eq!(pumped, usize::from(MAX_VOICE_WINDOW_SYNC_CONTINUATIONS));
    assert_eq!(
        host.state.borrow().post_sync_count,
        usize::from(MAX_VOICE_WINDOW_SYNC_CONTINUATIONS)
    );
    assert_eq!(host.state.borrow().queued_sync_messages, 0);
    assert_eq!(
        host.state.borrow().slot.as_ref().unwrap().render_count - renders_before,
        MAX_VOICE_WINDOW_SYNC_PASSES * (1 + usize::from(MAX_VOICE_WINDOW_SYNC_CONTINUATIONS))
    );

    // Next real event / timer tick resets the continuation budget and runs again.
    host.state.borrow_mut().repeating_hook = None;
    host.state.borrow_mut().slot.mark_anim_tick();
    sync_voice_window_with(&host);
    assert!(!host.state.borrow().slot.is_dirty());
}

// ── 2. Stop at EACH step of opening + connection_id increment on reconnect ───

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum OpenStep {
    OpenPipe,
    VerifyServer,
    SendHello,
    BeforeRequest,
}

#[test]
fn stop_at_each_step_of_opening_aborts_cleanly_and_cancels_hello_io() {
    for step in [
        OpenStep::OpenPipe,
        OpenStep::VerifyServer,
        OpenStep::SendHello,
        OpenStep::BeforeRequest,
    ] {
        #[derive(Clone)]
        struct FakePipe {
            id: usize,
            cancelled: Arc<(Mutex<bool>, Condvar)>,
            cancel_calls: Arc<AtomicUsize>,
        }

        struct StepBackend {
            pause_at: OpenStep,
            entered: Arc<AtomicBool>,
            release: Arc<(Mutex<bool>, Condvar)>,
            saw_verify: Arc<AtomicBool>,
            saw_hello: Arc<AtomicBool>,
            saw_request: Arc<AtomicBool>,
            closed_pipes: Arc<AtomicUsize>,
            cancel_calls: Arc<AtomicUsize>,
            next_id: usize,
        }

        impl StepBackend {
            fn pause_here(&self) {
                self.entered.store(true, Ordering::Release);
                let (lock, cv) = &*self.release;
                let mut g = lock.lock().unwrap();
                let deadline = Instant::now() + Duration::from_secs(2);
                while !*g {
                    let rem = deadline.saturating_duration_since(Instant::now());
                    if rem.is_zero() {
                        break;
                    }
                    let (ng, _) = cv.wait_timeout(g, rem).unwrap();
                    g = ng;
                }
            }
        }

        impl VoicePipeBackend for StepBackend {
            type Pipe = FakePipe;

            fn open_pipe(&mut self) -> Result<Self::Pipe, VoiceRpcResult> {
                self.next_id += 1;
                if self.pause_at == OpenStep::OpenPipe {
                    self.pause_here();
                }
                Ok(FakePipe {
                    id: self.next_id,
                    cancelled: Arc::new((Mutex::new(false), Condvar::new())),
                    cancel_calls: Arc::clone(&self.cancel_calls),
                })
            }

            fn verify_server(&mut self, _pipe: &Self::Pipe) -> Result<(), VoiceRpcResult> {
                self.saw_verify.store(true, Ordering::Release);
                if self.pause_at == OpenStep::VerifyServer {
                    self.pause_here();
                }
                Ok(())
            }

            fn send_hello(
                &mut self,
                pipe: &Self::Pipe,
                stop: &AtomicBool,
                _deadline: Instant,
            ) -> Result<(), VoiceRpcResult> {
                self.saw_hello.store(true, Ordering::Release);
                if self.pause_at == OpenStep::SendHello {
                    // Block on the PIPE'S OWN cancel_io handle (not an external gate)
                    // to prove `active_pipe` was registered BEFORE Hello!
                    self.entered.store(true, Ordering::Release);
                    let (lock, cv) = &*pipe.cancelled;
                    let mut g = lock.lock().unwrap();
                    let deadline = Instant::now() + Duration::from_secs(2);
                    while !*g && !stop.load(Ordering::Acquire) {
                        let rem = deadline.saturating_duration_since(Instant::now());
                        if rem.is_zero() {
                            break;
                        }
                        let (ng, _) = cv.wait_timeout(g, rem).unwrap();
                        g = ng;
                    }
                    return Err(VoiceRpcResult::TransientError);
                }
                if self.pause_at == OpenStep::BeforeRequest {
                    self.pause_here();
                }
                Ok(())
            }

            fn send_request(
                &mut self,
                _pipe: &Self::Pipe,
                _request: Request,
                _stop: &AtomicBool,
                _deadline: Instant,
            ) -> Result<VoiceRpcResult, PipeRequestError> {
                self.saw_request.store(true, Ordering::Release);
                Ok(VoiceRpcResult::View(VoiceView::default()))
            }

            fn send_cancel_best_effort(&mut self, _pipe: &Self::Pipe, _stop: &AtomicBool) {}

            fn cancel_io(pipe: &Self::Pipe) {
                let _ = pipe.id;
                pipe.cancel_calls.fetch_add(1, Ordering::SeqCst);
                let (lock, cv) = &*pipe.cancelled;
                *lock.lock().unwrap() = true;
                cv.notify_all();
            }

            fn close_pipe(&mut self, _pipe: Self::Pipe) {
                self.closed_pipes.fetch_add(1, Ordering::SeqCst);
            }
        }

        let entered = Arc::new(AtomicBool::new(false));
        let release = Arc::new((Mutex::new(false), Condvar::new()));
        let saw_verify = Arc::new(AtomicBool::new(false));
        let saw_hello = Arc::new(AtomicBool::new(false));
        let saw_request = Arc::new(AtomicBool::new(false));
        let closed_pipes = Arc::new(AtomicUsize::new(0));
        let cancel_calls = Arc::new(AtomicUsize::new(0));

        let transport = ManagedVoiceTransport::new(StepBackend {
            pause_at: step,
            entered: Arc::clone(&entered),
            release: Arc::clone(&release),
            saw_verify: Arc::clone(&saw_verify),
            saw_hello: Arc::clone(&saw_hello),
            saw_request: Arc::clone(&saw_request),
            closed_pipes: Arc::clone(&closed_pipes),
            cancel_calls: Arc::clone(&cancel_calls),
            next_id: 0,
        });
        let cancel_io = transport.cancel_handle();
        let mailbox = Arc::new(Mutex::new(VecDeque::new()));
        let worker = VoiceWorker::spawn(
            Arc::new(AtomicIsize::new(0x4001)),
            Arc::clone(&mailbox),
            transport,
            cancel_io,
            |_| {},
            (),
        )
        .unwrap();

        worker.send_toggle();
        assert!(
            wait_until(Duration::from_secs(1), || entered.load(Ordering::Acquire)),
            "worker did not reach {step:?}"
        );

        let t0 = Instant::now();
        worker.stop();
        let elapsed = t0.elapsed();
        assert!(
            elapsed < Duration::from_millis(20),
            "stop() during {step:?} blocked for {elapsed:?}"
        );

        // Release non-Hello pause gate after stop() has already been signaled.
        {
            let (lock, cv) = &*release;
            *lock.lock().unwrap() = true;
            cv.notify_all();
        }

        assert!(
            wait_until(Duration::from_secs(1), || {
                closed_pipes.load(Ordering::SeqCst) >= 1
            }),
            "pipe was not closed after stop during {step:?}"
        );
        assert!(
            !saw_request.load(Ordering::Acquire),
            "send_request must NEVER run after stop during {step:?}"
        );
        match step {
            OpenStep::OpenPipe => {
                assert!(!saw_verify.load(Ordering::Acquire));
                assert!(!saw_hello.load(Ordering::Acquire));
            }
            OpenStep::VerifyServer => {
                assert!(saw_verify.load(Ordering::Acquire));
                assert!(!saw_hello.load(Ordering::Acquire));
                assert!(
                    cancel_calls.load(Ordering::SeqCst) >= 1,
                    "active_pipe must be registered for CancelIoEx before verify/Hello"
                );
            }
            OpenStep::SendHello => {
                assert!(saw_hello.load(Ordering::Acquire));
                assert!(
                    cancel_calls.load(Ordering::SeqCst) >= 1,
                    "CancelIoEx must interrupt Hello via registered active_pipe"
                );
            }
            OpenStep::BeforeRequest => {
                assert!(saw_hello.load(Ordering::Acquire));
            }
        }
        assert!(mailbox.lock().unwrap().is_empty());
    }
}

#[test]
fn managed_transport_increments_connection_id_on_reconnect() {
    struct ReconnectBackend {
        fail_next_request: bool,
        hello_deadlines: Arc<Mutex<Vec<Instant>>>,
        request_deadlines: Arc<Mutex<Vec<Instant>>>,
    }
    impl VoicePipeBackend for ReconnectBackend {
        type Pipe = usize;
        fn open_pipe(&mut self) -> Result<usize, VoiceRpcResult> {
            Ok(1)
        }
        fn verify_server(&mut self, _pipe: &usize) -> Result<(), VoiceRpcResult> {
            Ok(())
        }
        fn send_hello(
            &mut self,
            _pipe: &usize,
            _stop: &AtomicBool,
            deadline: Instant,
        ) -> Result<(), VoiceRpcResult> {
            self.hello_deadlines.lock().unwrap().push(deadline);
            Ok(())
        }
        fn send_request(
            &mut self,
            _pipe: &usize,
            _request: Request,
            _stop: &AtomicBool,
            deadline: Instant,
        ) -> Result<VoiceRpcResult, PipeRequestError> {
            self.request_deadlines.lock().unwrap().push(deadline);
            if self.fail_next_request {
                self.fail_next_request = false;
                Err(PipeRequestError::ClosePipe)
            } else {
                Ok(VoiceRpcResult::View(VoiceView::default()))
            }
        }
        fn send_cancel_best_effort(&mut self, _pipe: &usize, _stop: &AtomicBool) {}
        fn cancel_io(_pipe: &usize) {}
        fn close_pipe(&mut self, _pipe: usize) {}
    }

    let stop = AtomicBool::new(false);
    let hello_deadlines = Arc::new(Mutex::new(Vec::new()));
    let request_deadlines = Arc::new(Mutex::new(Vec::new()));
    let mut transport = ManagedVoiceTransport::new(ReconnectBackend {
        fail_next_request: false,
        hello_deadlines: Arc::clone(&hello_deadlines),
        request_deadlines: Arc::clone(&request_deadlines),
    });
    let before_cold = Instant::now();
    let (conn1, _) = transport.send(Request::VoiceToggle, &stop);
    assert_eq!(conn1, 1);
    // Cold send shares one single 2 s deadline across Hello and the first request.
    {
        let hd = hello_deadlines.lock().unwrap();
        let rd = request_deadlines.lock().unwrap();
        assert_eq!(hd.len(), 1);
        assert_eq!(rd.len(), 1);
        assert_eq!(hd[0], rd[0], "cold send must share one deadline between Hello and request");
        assert!(rd[0].saturating_duration_since(before_cold) <= VOICE_REQUEST_TIMEOUT + Duration::from_millis(50));
    }
    let (conn1_again, _) = transport.send(Request::VoicePoll { ack: 0 }, &stop);
    assert_eq!(conn1_again, 1);

    transport.close();
    let (conn2, _) = transport.send(Request::VoiceToggle, &stop);
    assert_eq!(conn2, 2);
}

// ── 3. Slow server at Deactivate + cancel clears toggle + slow poll ──────────

#[test]
fn slow_server_at_deactivate_returns_under_20ms_and_interrupts_io() {
    struct BlockingTransport {
        entered_send: Arc<AtomicBool>,
        cancelled: Arc<(Mutex<bool>, Condvar)>,
        closed: Arc<AtomicBool>,
    }

    impl VoiceTransport for BlockingTransport {
        fn send(&mut self, _request: Request, stop: &AtomicBool) -> (u64, VoiceRpcResult) {
            self.entered_send.store(true, Ordering::Release);
            let (lock, cv) = &*self.cancelled;
            let mut guard = lock.lock().unwrap();
            let deadline = Instant::now() + Duration::from_secs(2);
            while !*guard && !stop.load(Ordering::Acquire) {
                let rem = deadline.saturating_duration_since(Instant::now());
                if rem.is_zero() {
                    break;
                }
                let (g, _) = cv.wait_timeout(guard, rem).unwrap();
                guard = g;
            }
            (1, VoiceRpcResult::TransientError)
        }
        fn cancel_if_connected(&mut self, _stop: &AtomicBool) {}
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
    assert!(mailbox.lock().unwrap().is_empty());
}

#[test]
fn cancel_clears_waiting_toggle_never_opens_pipe_and_recreated_hwnd_receives_results() {
    struct InspectTransport {
        connected: Arc<AtomicBool>,
        opened_count: Arc<AtomicUsize>,
        sent: Arc<Mutex<Vec<Request>>>,
        conn_id: u64,
    }
    impl VoiceTransport for InspectTransport {
        fn send(&mut self, request: Request, _stop: &AtomicBool) -> (u64, VoiceRpcResult) {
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
                    finished_id: None,
                    finished: None,
                }),
            )
        }
        fn cancel_if_connected(&mut self, _stop: &AtomicBool) {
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

    worker.send_cancel();
    std::thread::sleep(Duration::from_millis(30));
    assert_eq!(opened_count.load(Ordering::SeqCst), 0);
    assert!(sent.lock().unwrap().is_empty());

    result_hwnd.store(0x2222, Ordering::Release);
    worker.send_toggle();
    assert!(wait_until(Duration::from_secs(1), || {
        !notified_hwnds.lock().unwrap().is_empty()
    }));
    assert_eq!(*notified_hwnds.lock().unwrap(), vec![0x2222]);
    worker.stop();

    struct GateTransport {
        entered_poll: Arc<AtomicBool>,
        release_poll: Arc<(Mutex<bool>, Condvar)>,
        saw_toggle: Arc<AtomicBool>,
        saw_cancel: Arc<AtomicBool>,
    }
    impl VoiceTransport for GateTransport {
        fn send(&mut self, request: Request, _stop: &AtomicBool) -> (u64, VoiceRpcResult) {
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
        fn cancel_if_connected(&mut self, _stop: &AtomicBool) {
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
    assert!(
        !saw_toggle.load(Ordering::Acquire),
        "cancel must clear waiting toggle"
    );
    w2.stop();
}

#[test]
fn slow_poll_keeps_pipe_open_and_delivers_finished_text() {
    struct SlowPollTransport {
        connected: bool,
        conn_id: u64,
        closes: Arc<AtomicUsize>,
    }
    impl VoiceTransport for SlowPollTransport {
        fn send(&mut self, request: Request, _stop: &AtomicBool) -> (u64, VoiceRpcResult) {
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
                        finished_id: None,
                        finished: None,
                    }),
                ),
                Request::VoicePoll { ack: 0 } => {
                    let delay = Duration::from_millis(140);
                    std::thread::sleep(delay);
                    if delay > voice_state::VOICE_REQUEST_TIMEOUT {
                        self.close();
                        return (self.conn_id, VoiceRpcResult::TransientError);
                    }
                    (
                        self.conn_id,
                        VoiceRpcResult::View(finished_view(1, "慢速回答保留文本")),
                    )
                }
                Request::VoicePoll { ack: 1 } => {
                    (self.conn_id, VoiceRpcResult::View(VoiceView::default()))
                }
                _ => (self.conn_id, VoiceRpcResult::View(VoiceView::default())),
            }
        }
        fn cancel_if_connected(&mut self, _stop: &AtomicBool) {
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
    let _ = ctrl.on_toggle(1, false, Instant::now());
    worker.send_toggle();
    assert!(wait_until(Duration::from_secs(1), || {
        !mailbox.lock().unwrap().is_empty()
    }));
    let (conn1, res1) = mailbox.lock().unwrap().pop_front().unwrap();
    let _ = ctrl.on_rpc_result(conn1, res1, field, false, t0);

    worker.send_poll(0);
    assert!(wait_until(Duration::from_secs(1), || {
        !mailbox.lock().unwrap().is_empty()
    }));
    let (conn2, res2) = mailbox.lock().unwrap().pop_front().unwrap();
    assert_eq!(conn2, conn1);
    assert_eq!(closes.load(Ordering::SeqCst), 0);
    let actions = ctrl.on_rpc_result(conn2, res2, field, false, t0 + Duration::from_millis(150));
    assert!(actions.contains(&VoiceClientAction::CommitText {
        connection_id: conn1,
        dictation_id: 1,
        text: "慢速回答保留文本".into(),
    }));
    worker.stop();
}

// ── 4. Commit seam: focus, password, 10 s rule, server restart, 2-text queue ─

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
    sent_acks: Vec<u64>,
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
            sent_acks: Vec::new(),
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
                VoiceClientAction::SendPoll { ack } if ack != 0 => {
                    self.sent_acks.push(ack);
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
        let actions = self.ctrl.on_commit_refused(connection_id, dictation_id, self.now);
        self.run_actions(actions);
    }
}

#[test]
fn two_queued_texts_first_refused_then_acked_late_delivers_both_once_in_order() {
    let t0 = Instant::now();
    let mut host = FakeCommitHost::new(t0);
    let mut server_queue: VecDeque<(u64, String)> =
        VecDeque::from([(1, "第一句".into()), (2, "第二句".into())]);
    let poll_server = |queue: &mut VecDeque<(u64, String)>, ack: u64| -> VoiceView {
        if ack != 0 && queue.front().is_some_and(|(id, _)| *id == ack) {
            queue.pop_front();
        }
        match queue.front() {
            Some((id, text)) => finished_view(*id, text),
            None => VoiceView::default(),
        }
    };

    let _ = host.ctrl.on_toggle(1, false, Instant::now());
    // 1. Host initially refuses text 1 while text 2 is already waiting in server queue.
    host.refuse_async_request = true;
    let v1 = poll_server(&mut server_queue, 0);
    let actions = host
        .ctrl
        .on_rpc_result(1, VoiceRpcResult::View(v1.clone()), host.field, false, t0);
    host.run_actions(actions);
    assert!(host.written_texts.is_empty());
    assert!(host.ctrl.has_pending_commit());
    assert_eq!(host.ctrl.pending_ack(), 0);

    // 2. Host stops refusing -> text 1 writes and queues ack=1.
    host.refuse_async_request = false;
    host.now = t0 + Duration::from_secs(2);
    let actions = host.ctrl.on_poll_tick(host.field, false, host.now);
    host.run_actions(actions);
    host.run_queued_edit_session();
    assert_eq!(host.written_texts, vec!["第一句"]);
    assert_eq!(host.ctrl.pending_ack(), 1);

    // 3. Late ack: an older in-flight poll response still carries text 1!
    // Client MUST NOT write text 1 again; it re-acks 1.
    host.now = t0 + Duration::from_secs(2) + Duration::from_millis(80);
    let actions = host
        .ctrl
        .on_rpc_result(1, VoiceRpcResult::View(v1), host.field, false, host.now);
    host.run_actions(actions);
    host.run_queued_edit_session();
    assert_eq!(host.written_texts, vec!["第一句"]);
    assert_eq!(host.ctrl.pending_ack(), 1);

    // 4. Ack=1 reaches server -> server pops 1 and delivers oldest remaining (2).
    let v2 = poll_server(&mut server_queue, 1);
    assert_eq!(v2.finished_id, Some(2));
    host.now = t0 + Duration::from_secs(2) + Duration::from_millis(160);
    let actions = host
        .ctrl
        .on_rpc_result(1, VoiceRpcResult::View(v2), host.field, false, host.now);
    host.run_actions(actions);
    host.run_queued_edit_session();
    assert_eq!(host.written_texts, vec!["第一句", "第二句"]);
    assert_eq!(host.ctrl.pending_ack(), 2);

    // 5. Ack=2 reaches server -> idle.
    let v_done = poll_server(&mut server_queue, 2);
    assert_eq!(v_done, VoiceView::default());
    let _ = host
        .ctrl
        .on_rpc_result(1, VoiceRpcResult::View(v_done), host.field, false, host.now);
    assert!(!host.ctrl.is_active());
}

#[test]
fn two_queued_texts_first_dropped_after_10s_then_second_writes_with_fresh_window() {
    let t0 = Instant::now();
    let mut host = FakeCommitHost::new(t0);
    let mut server_queue: VecDeque<(u64, String)> =
        VecDeque::from([(1, "超时丢弃的第一句".into()), (2, "随后写入的第二句".into())]);
    let poll_server = |queue: &mut VecDeque<(u64, String)>, ack: u64| -> VoiceView {
        if ack != 0 && queue.front().is_some_and(|(id, _)| *id == ack) {
            queue.pop_front();
        }
        match queue.front() {
            Some((id, text)) => finished_view(*id, text),
            None => VoiceView::default(),
        }
    };

    let _ = host.ctrl.on_toggle(1, false, Instant::now());
    host.refuse_async_request = true;

    let v1 = poll_server(&mut server_queue, 0);
    let actions = host
        .ctrl
        .on_rpc_result(1, VoiceRpcResult::View(v1.clone()), host.field, false, t0);
    host.run_actions(actions);
    assert!(host.ctrl.has_pending_commit());

    // Keep refusing until 10 s elapses -> text 1 is dropped and ack=1 is emitted.
    host.now = t0 + VOICE_COMMIT_TIMEOUT;
    let actions = host.ctrl.on_poll_tick(host.field, false, host.now);
    host.run_actions(actions);
    assert!(host.written_texts.is_empty());
    assert!(!host.ctrl.is_written(1, 1));
    assert_eq!(host.ctrl.pending_ack(), 1);
    assert!(host.sent_acks.contains(&1));

    // Stale replay of text 1 must NOT re-queue it even if host stops refusing now!
    host.refuse_async_request = false;
    host.now += Duration::from_millis(50);
    let actions = host
        .ctrl
        .on_rpc_result(1, VoiceRpcResult::View(v1), host.field, false, host.now);
    host.run_actions(actions);
    host.run_queued_edit_session();
    assert!(host.written_texts.is_empty());

    // Ack=1 reaches server -> server returns text 2 -> text 2 gets its own fresh
    // window and writes cleanly!
    let v2 = poll_server(&mut server_queue, 1);
    assert_eq!(v2.finished_id, Some(2));
    host.now += Duration::from_millis(50);
    let actions = host
        .ctrl
        .on_rpc_result(1, VoiceRpcResult::View(v2), host.field, false, host.now);
    host.run_actions(actions);
    host.run_queued_edit_session();
    assert_eq!(host.written_texts, vec!["随后写入的第二句"]);
    assert_eq!(host.ctrl.pending_ack(), 2);
}

#[test]
fn focus_moves_between_answer_and_write_drops_text_without_writing() {
    let t0 = Instant::now();
    let mut host = FakeCommitHost::new(t0);
    let _ = host.ctrl.on_toggle(1, false, Instant::now());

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

    host.field = FieldSnapshot::same(2);
    let _ = host.ctrl.on_toggle(2, false, Instant::now());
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

    let _ = host.ctrl.on_toggle(1, false, Instant::now());
    host.field.blocked_or_password = true;
    let actions = host.ctrl.on_poll_tick(host.field, false, t0);
    assert!(actions.contains(&VoiceClientAction::SendCancel));
    assert!(!host.ctrl.is_active());

    host.field = FieldSnapshot::same(2);
    let _ = host.ctrl.on_toggle(2, false, Instant::now());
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

#[test]
fn refusal_at_10s_open_composition_rule_preserves_composition_and_retries_voice_10s() {
    let t0 = Instant::now();
    let mut host = FakeCommitHost::new(t0);
    host.composing = true;
    let _ = host.ctrl.on_toggle(1, false, Instant::now());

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

    host.now = t0 + VOICE_COMMIT_TIMEOUT;
    let actions = host.ctrl.on_poll_tick(host.field, true, host.now);
    assert!(actions.contains(&VoiceClientAction::CommitOpenComposition));
    assert!(!actions
        .iter()
        .any(|a| matches!(a, VoiceClientAction::CommitText { .. })));
    host.run_actions(actions);
    assert_eq!(host.composition_committed, 1);
    assert!(!host.composing);

    host.refuse_async_request = true;
    let t_first_write = host.now + Duration::from_millis(100);
    host.now = t_first_write;
    let actions = host.ctrl.on_composition_ended(host.field, host.now);
    host.run_actions(actions);
    assert!(host.ctrl.has_pending_commit());
    assert_eq!(host.ctrl.pending_ack(), 0);

    host.refuse_async_request = false;
    host.now = t_first_write + Duration::from_secs(5);
    let actions = host.ctrl.on_poll_tick(host.field, false, host.now);
    host.run_actions(actions);
    host.run_queued_edit_session();
    assert_eq!(host.written_texts, vec!["等待的语音"]);
    assert_eq!(host.ctrl.pending_ack(), 5);
    assert!(host.ctrl.is_written(1, 5));
}

#[test]
fn server_restart_with_ids_from_1_writes_new_dictation_while_same_conn_dedups() {
    let t0 = Instant::now();
    let mut host = FakeCommitHost::new(t0);

    let _ = host.ctrl.on_toggle(1, false, Instant::now());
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

    let _ = host.ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView::default()),
        host.field,
        false,
        t0 + Duration::from_millis(160),
    );

    let _ = host.ctrl.on_toggle(1, false, Instant::now());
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
