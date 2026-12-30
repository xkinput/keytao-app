#[allow(dead_code)]
#[path = "../src/voice_state.rs"]
mod voice_state;

use std::time::{Duration, Instant};

use keytao_ime_ipc::{VoicePhase, VoiceView};
use voice_state::{
    is_plain_esc, plan_menu_restore, voice_shortcut_enabled, FieldMatch, FieldSnapshot,
    FocusCallbackDecision, FocusReturnDecision, FocusReturnSnapshot, MenuCloseAction,
    MenuRestorePlan, VoiceClientAction, VoiceController, VoiceMenuFocusGuard, VoiceRpcResult,
    VOICE_COMMIT_TIMEOUT, VOICE_FIELD_UNKNOWN_TIMEOUT, VOICE_MENU_FOCUS_RETURN_TIMEOUT,
    VOICE_MENU_FOCUS_TICK_INTERVAL, VOICE_START_ESC_TIMEOUT,
};

fn view(
    dictation: u64,
    phase: VoicePhase,
    text: &str,
    finished: Option<&str>,
) -> VoiceView {
    VoiceView {
        epoch: dictation,
        dictation,
        phase,
        text: text.to_owned(),
        level: 0.4,
        finished_id: finished.map(|_| dictation),
        finished: finished.map(str::to_owned),
    }
}

#[test]
fn esc_is_swallowed_during_slow_helper_startup_while_phase_is_still_hidden() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let field = FieldSnapshot::same(1);

    let _ = ctrl.on_toggle(1, false, t0);
    assert!(ctrl.should_swallow_esc(false, t0));

    // Slow helper: VoiceToggle returns Hidden with nonzero present dictation.
    let _ = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView {
            epoch: 1,
            dictation: 1,
            phase: VoicePhase::Hidden,
            text: String::new(),
            level: 0.0,
            finished_id: None,
            finished: None,
        }),
        field,
        false,
        t0,
    );
    assert!(
        ctrl.should_swallow_esc(false, t0 + Duration::from_secs(5)),
        "Esc must still be swallowed once a dictation is known to run"
    );
    assert!(!ctrl.should_swallow_esc(true, t0));
}

#[test]
fn queued_finished_text_is_never_replaced_while_first_waits_or_is_dropped() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let field = FieldSnapshot::same(1);
    let _ = ctrl.on_toggle(1, false, t0);

    // First finished text arrives and is dispatched (in_flight = true).
    let actions = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView {
            epoch: 2,
            dictation: 2,
            phase: VoicePhase::Listening,
            text: "第二句".into(),
            level: 0.2,
            finished_id: Some(1),
            finished: Some("第一句".into()),
        }),
        field,
        false,
        t0,
    );
    assert!(actions.contains(&VoiceClientAction::CommitText {
        connection_id: 1,
        dictation_id: 1,
        text: "第一句".into(),
    }));

    // Even if a view carries finished_id = 2 while 1 is still waiting/refused,
    // client must NEVER replace 1 before 1 is written or given up!
    let _ = ctrl.on_commit_refused(1, 1, t0 + Duration::from_millis(100));
    let next = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView {
            epoch: 3,
            dictation: 0,
            phase: VoicePhase::Hidden,
            text: String::new(),
            level: 0.0,
            finished_id: Some(2),
            finished: Some("第二句".into()),
        }),
        field,
        false,
        t0 + Duration::from_millis(200),
    );
    assert!(
        next.contains(&VoiceClientAction::CommitText {
            connection_id: 1,
            dictation_id: 1,
            text: "第一句".into(),
        }),
        "pending commit 1 must not be replaced by 2: {next:?}"
    );
}

#[test]
fn start_text_finish_writes_once_and_acks_only_after_write() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let field = FieldSnapshot::same(1);

    assert!(!ctrl.is_active());
    assert!(!ctrl.should_swallow_esc(false, t0));

    let actions = ctrl.on_toggle(1, false, t0);
    assert_eq!(actions, vec![VoiceClientAction::SendToggle]);
    assert!(ctrl.wants_poll_timer());
    assert!(ctrl.should_swallow_esc(false, t0));

    let _actions = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::Listening, "你好", None)),
        field,
        false,
        t0,
    );
    assert_eq!(ctrl.visible_view(false).unwrap().text, "你好");
    assert_eq!(ctrl.pending_ack(), 0);

    // Finished text arrives: must commit first, NOT ack yet.
    let actions = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::Hidden, "", Some("你好世界"))),
        field,
        false,
        t0 + Duration::from_millis(200),
    );
    assert!(actions.contains(&VoiceClientAction::CommitText {
        connection_id: 1,
        dictation_id: 1,
        text: "你好世界".into(),
    }));
    assert_eq!(ctrl.pending_ack(), 0);
    assert!(!actions
        .iter()
        .any(|a| matches!(a, VoiceClientAction::SendPoll { ack: 1 })));

    // Duplicate poll answer before write completes must NOT emit a second CommitText.
    let dup = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::Hidden, "", Some("你好世界"))),
        field,
        false,
        t0 + Duration::from_millis(280),
    );
    assert!(!dup
        .iter()
        .any(|a| matches!(a, VoiceClientAction::CommitText { .. })));

    // Async edit session confirms text was written -> ack is sent!
    let ack_actions = ctrl.on_commit_succeeded(1, 1);
    assert_eq!(ack_actions, vec![VoiceClientAction::SendPoll { ack: 1 }]);
    assert!(ctrl.is_written(1, 1));

    // Lost ack reply on the SAME connection -> re-acks, NEVER writes twice!
    let replay = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::Hidden, "", Some("你好世界"))),
        field,
        false,
        t0 + Duration::from_millis(360),
    );
    assert!(!replay
        .iter()
        .any(|a| matches!(a, VoiceClientAction::CommitText { .. })));
    assert!(replay.contains(&VoiceClientAction::SendPoll { ack: 1 }));

    // Server confirms ack (idle view) -> controller becomes idle and no longer wants poll timer.
    let done = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView::default()),
        field,
        false,
        t0 + Duration::from_millis(440),
    );
    assert!(done.contains(&VoiceClientAction::CloseIdle));
    assert!(!ctrl.wants_poll_timer());
    assert!(!ctrl.is_active());
}

#[test]
fn password_field_blocks_toggle() {
    let mut ctrl = VoiceController::default();
    let actions = ctrl.on_toggle(1, true, Instant::now());
    assert!(actions.is_empty());
    assert!(!ctrl.is_active());
}

#[test]
fn esc_swallowed_only_during_listening_or_converting_without_modifiers() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let field = FieldSnapshot::same(1);
    assert!(!ctrl.should_swallow_esc(false, t0));

    // Plain Esc only; Shift+Esc / Ctrl+Esc / Alt+Esc / Win+Esc are never plain Esc.
    const VK_ESC: u16 = 0x1B;
    const SHIFT: u32 = 1 << 0;
    const CTRL: u32 = 1 << 2;
    const ALT: u32 = 1 << 3;
    const SUPER: u32 = 1 << 6;
    const CAPS: u32 = 1 << 1;
    assert!(is_plain_esc(VK_ESC, 0, VK_ESC, SHIFT, CTRL, ALT, SUPER));
    assert!(is_plain_esc(VK_ESC, CAPS, VK_ESC, SHIFT, CTRL, ALT, SUPER));
    assert!(!is_plain_esc(VK_ESC, SHIFT, VK_ESC, SHIFT, CTRL, ALT, SUPER));
    assert!(!is_plain_esc(VK_ESC, CTRL, VK_ESC, SHIFT, CTRL, ALT, SUPER));
    assert!(!is_plain_esc(VK_ESC, ALT, VK_ESC, SHIFT, CTRL, ALT, SUPER));
    assert!(!is_plain_esc(VK_ESC, SUPER, VK_ESC, SHIFT, CTRL, ALT, SUPER));

    // No pipe server -> shortcut disabled so it passes through to the program.
    assert!(!voice_shortcut_enabled(false, false));
    assert!(!voice_shortcut_enabled(true, true));
    assert!(voice_shortcut_enabled(true, false));

    let _ = ctrl.on_toggle(1, false, t0);
    assert!(ctrl.should_swallow_esc(false, t0));
    assert!(!ctrl.should_swallow_esc(true, t0));

    let _ = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::Listening, "测试", None)),
        field,
        false,
        t0,
    );
    assert!(ctrl.should_swallow_esc(false, t0));
    assert!(!ctrl.should_swallow_esc(true, t0));

    let _ = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::Converting, "测试", None)),
        field,
        false,
        t0,
    );
    assert!(ctrl.should_swallow_esc(false, t0));

    let _ = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::NoModel, "", None)),
        field,
        false,
        t0,
    );
    assert!(!ctrl.should_swallow_esc(false, t0));
    assert!(ctrl.is_showing_error());

    let _ = ctrl.on_cancel();
    assert!(!ctrl.should_swallow_esc(false, t0));
}

#[test]
fn focus_or_window_change_cancels_on_poll_and_on_rpc_result_and_unknown_waits_300ms() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let _ = ctrl.on_toggle(10, false, t0);
    let _ = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::Listening, "旧窗口", None)),
        FieldSnapshot::same(10),
        false,
        t0,
    );

    // Temporarily unknown field does NOT write finished text and does NOT cancel before 300 ms.
    let unknown = FieldSnapshot {
        generation: 10,
        context: FieldMatch::Unknown,
        hwnd: FieldMatch::Same,
        blocked_or_password: false,
        menu_focus_suspended: false,
    };
    let actions = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::Hidden, "", Some("等待焦点确认"))),
        unknown,
        false,
        t0 + Duration::from_millis(100),
    );
    assert!(!actions
        .iter()
        .any(|a| matches!(a, VoiceClientAction::CommitText { .. } | VoiceClientAction::SendCancel)));
    assert!(ctrl.is_active());

    // Staying unknown for 300 ms cancels without writing!
    let actions = ctrl.on_poll_tick(
        unknown,
        false,
        t0 + Duration::from_millis(100) + VOICE_FIELD_UNKNOWN_TIMEOUT,
    );
    assert!(actions.contains(&VoiceClientAction::SendCancel));
    assert!(!ctrl.wants_poll_timer());
    assert!(!ctrl.is_active());

    // Focus moving BEFORE an RPC result arrives cancels immediately without committing.
    let _ = ctrl.on_toggle(11, false, t0);
    let moved = FieldSnapshot {
        generation: 11,
        context: FieldMatch::Different,
        hwnd: FieldMatch::Same,
        blocked_or_password: false,
        menu_focus_suspended: false,
    };
    let actions = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(2, VoicePhase::Hidden, "", Some("误写文本"))),
        moved,
        false,
        t0 + Duration::from_secs(1),
    );
    assert!(actions.contains(&VoiceClientAction::SendCancel));
    assert!(!actions
        .iter()
        .any(|a| matches!(a, VoiceClientAction::CommitText { .. })));
}

#[test]
fn open_composition_uses_two_separate_steps_and_fresh_10s_write_refusal_window() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let field = FieldSnapshot::same(1);
    let _ = ctrl.on_toggle(1, false, t0);
    let _ = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::Listening, "说话中", None)),
        field,
        true,
        t0,
    );
    assert!(ctrl.visible_view(true).is_none());
    assert!(ctrl.visible_view(false).is_some());

    // Finished text arrives while composing -> waits, does NOT commit.
    let t_arrived = t0 + Duration::from_secs(1);
    let actions = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::Hidden, "", Some("语音结果"))),
        field,
        true,
        t_arrived,
    );
    assert!(!actions.iter().any(|a| matches!(
        a,
        VoiceClientAction::CommitText { .. } | VoiceClientAction::CommitOpenComposition
    )));

    // Past 10 s while still composing -> Step 1a: commit the COMPOSITION alone!
    let t_comp_commit = t_arrived + VOICE_COMMIT_TIMEOUT;
    let actions = ctrl.on_poll_tick(field, true, t_comp_commit);
    assert!(actions.contains(&VoiceClientAction::CommitOpenComposition));
    assert!(!actions
        .iter()
        .any(|a| matches!(a, VoiceClientAction::CommitText { .. })));
    assert!(ctrl.has_pending_commit());

    // Composition ends 200 ms later -> Step 1b: FIRST try of writing voice text!
    let t_first_write = t_comp_commit + Duration::from_millis(200);
    let actions = ctrl.on_composition_ended(field, t_first_write);
    assert!(actions.contains(&VoiceClientAction::CommitText {
        connection_id: 1,
        dictation_id: 1,
        text: "语音结果".into(),
    }));

    // Refusal right after Step 1a MUST NOT drop voice text (fresh 10 s timer from t_first_write!).
    let refused_early = ctrl.on_commit_refused(1, 1, t_first_write + Duration::from_secs(5));
    assert!(refused_early.is_empty());
    assert!(ctrl.has_pending_commit());

    // Retried on next poll tick!
    let retry = ctrl.on_poll_tick(field, false, t_first_write + Duration::from_secs(6));
    assert!(retry.contains(&VoiceClientAction::CommitText {
        connection_id: 1,
        dictation_id: 1,
        text: "语音结果".into(),
    }));

    // Only after 10 s from t_first_write is ONLY the voice text dropped and acked.
    let dropped = ctrl.on_commit_refused(1, 1, t_first_write + VOICE_COMMIT_TIMEOUT);
    assert!(dropped.contains(&VoiceClientAction::SendPoll { ack: 1 }));
    assert!(!ctrl.has_pending_commit());
}

#[test]
fn old_server_unsupported_disables_voice_silently_without_bar_or_error() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let _ = ctrl.on_toggle(1, false, t0);
    let actions = ctrl.on_rpc_result(1, VoiceRpcResult::Unsupported, FieldSnapshot::same(1), false, t0);
    assert!(actions.contains(&VoiceClientAction::CloseIdle));
    assert!(actions.contains(&VoiceClientAction::DisableVoiceForSession));
    assert!(!ctrl.wants_poll_timer());
    assert!(ctrl.is_unsupported());
    assert!(ctrl.visible_view(false).is_none());
    assert!(ctrl.on_toggle(1, false, t0).is_empty());
}

#[test]
fn dropped_first_text_is_not_requeued_on_late_replay_and_second_text_proceeds() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let field = FieldSnapshot::same(1);
    let _ = ctrl.on_toggle(1, false, t0);

    // Text 1 arrives and is refused for 10 s -> dropped and acked.
    let actions = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView {
            epoch: 2,
            dictation: 0,
            phase: VoicePhase::Hidden,
            text: String::new(),
            level: 0.0,
            finished_id: Some(1),
            finished: Some("第一句".into()),
        }),
        field,
        false,
        t0,
    );
    assert!(actions.contains(&VoiceClientAction::CommitText {
        connection_id: 1,
        dictation_id: 1,
        text: "第一句".into(),
    }));
    let dropped = ctrl.on_commit_refused(1, 1, t0 + VOICE_COMMIT_TIMEOUT);
    assert_eq!(dropped, vec![VoiceClientAction::SendPoll { ack: 1 }]);
    assert!(!ctrl.is_written(1, 1));
    assert!(!ctrl.has_pending_commit());

    // A stale in-flight poll response still carrying text 1 MUST NOT re-queue it;
    // it only re-sends ack=1.
    let replay = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView {
            epoch: 2,
            dictation: 0,
            phase: VoicePhase::Hidden,
            text: String::new(),
            level: 0.0,
            finished_id: Some(1),
            finished: Some("第一句".into()),
        }),
        field,
        false,
        t0 + VOICE_COMMIT_TIMEOUT + Duration::from_millis(50),
    );
    assert!(!replay
        .iter()
        .any(|a| matches!(a, VoiceClientAction::CommitText { .. })));
    assert!(replay.contains(&VoiceClientAction::SendPoll { ack: 1 }));

    // Server processes ack=1 and returns text 2 -> client takes text 2 and commits it!
    let next = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView {
            epoch: 3,
            dictation: 0,
            phase: VoicePhase::Hidden,
            text: String::new(),
            level: 0.0,
            finished_id: Some(2),
            finished: Some("第二句".into()),
        }),
        field,
        false,
        t0 + VOICE_COMMIT_TIMEOUT + Duration::from_millis(100),
    );
    assert!(next.contains(&VoiceClientAction::CommitText {
        connection_id: 1,
        dictation_id: 2,
        text: "第二句".into(),
    }));
}

#[test]
fn toggle_in_different_field_cancels_previous_waiting_text_before_starting_new() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let field1 = FieldSnapshot::same(1);
    let _ = ctrl.on_toggle(1, false, t0);
    let _ = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView {
            epoch: 2,
            dictation: 0,
            phase: VoicePhase::Hidden,
            text: String::new(),
            level: 0.0,
            finished_id: Some(1),
            finished: Some("字段一文本".into()),
        }),
        field1,
        false,
        t0,
    );
    assert!(ctrl.has_pending_commit());

    // User toggles in field 2 (generation 2): field 1's waiting text must be
    // canceled first, then a fresh dictation starts for field 2.
    let actions = ctrl.on_toggle(2, false, t0);
    assert_eq!(
        actions,
        vec![VoiceClientAction::SendCancel, VoiceClientAction::SendToggle]
    );
    assert!(!ctrl.has_pending_commit());
    assert!(ctrl.should_swallow_esc(false, t0));
}

#[test]
fn failed_voice_toggle_ends_start_immediately_without_poll_loop_and_keeps_waiting_texts() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let field = FieldSnapshot::same(1);

    // 1. Hung server without any answer yet: Esc is swallowed for at most 1 s,
    // and no redundant SendPoll { ack: 0 } is queued while VoiceToggle is in flight.
    let actions = ctrl.on_toggle(1, false, t0);
    assert_eq!(actions, vec![VoiceClientAction::SendToggle]);
    assert!(ctrl.should_swallow_esc(false, t0));
    assert!(ctrl.should_swallow_esc(
        false,
        t0 + VOICE_START_ESC_TIMEOUT - Duration::from_millis(1)
    ));
    assert!(
        !ctrl.should_swallow_esc(false, t0 + VOICE_START_ESC_TIMEOUT),
        "Esc must not be swallowed after 1 s without any answer"
    );
    assert!(
        !ctrl
            .on_poll_tick(field, false, t0 + Duration::from_millis(80))
            .iter()
            .any(|a| matches!(a, VoiceClientAction::SendPoll { .. })),
        "must not queue a poll loop while initial VoiceToggle has not answered"
    );

    // 2. First failed VoiceToggle ends the start at once: awaiting_start false,
    // no poll loop, CloseIdle emitted.
    let fail_actions = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::TransientError,
        field,
        false,
        t0 + Duration::from_millis(100),
    );
    assert!(
        !ctrl.should_swallow_esc(false, t0 + Duration::from_millis(100)),
        "first failed VoiceToggle must immediately stop swallowing Esc"
    );
    assert!(
        !ctrl.wants_poll_timer(),
        "first failed VoiceToggle must not keep a poll loop running"
    );
    assert!(!ctrl.is_active());
    assert!(fail_actions.contains(&VoiceClientAction::CloseIdle));

    // 3. When a finished text is already waiting, a failed subsequent VoiceToggle
    // ends the new start immediately while keeping the waiting text intact!
    let t1 = t0 + Duration::from_secs(5);
    let _ = ctrl.on_toggle(1, false, t1);
    let _ = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView {
            epoch: 2,
            dictation: 0,
            phase: VoicePhase::Hidden,
            text: String::new(),
            level: 0.0,
            finished_id: Some(1),
            finished: Some("等待的文本".into()),
        }),
        field,
        true,
        t1,
    );
    assert!(ctrl.has_pending_commit());
    assert!(!ctrl.should_swallow_esc(false, t1));

    // User presses Ctrl+Alt+R while that text waits, and VoiceToggle fails.
    let t2 = t1 + Duration::from_millis(200);
    let _ = ctrl.on_toggle(1, false, t2);
    assert!(ctrl.should_swallow_esc(false, t2));
    let _ = ctrl.on_rpc_result(1, VoiceRpcResult::TransientError, field, true, t2);
    assert!(!ctrl.should_swallow_esc(false, t2));
    assert!(
        ctrl.has_pending_commit(),
        "waiting text must stay intact when a new VoiceToggle fails"
    );
    // Composition closes -> waiting text still commits normally!
    let commit_actions = ctrl.on_composition_ended(field, t2 + Duration::from_millis(50));
    assert!(commit_actions.contains(&VoiceClientAction::CommitText {
        connection_id: 1,
        dictation_id: 1,
        text: "等待的文本".into(),
    }));
}

#[test]
fn language_bar_menu_focus_does_not_cancel_running_dictation() {
    let mut ctrl = VoiceController::default();
    let mut guard = VoiceMenuFocusGuard::default();
    let t0 = Instant::now();
    let editor_hwnd = 0x1001_isize;
    let edit_ctrl_hwnd = 0x1010_isize;
    let menu_hwnd = 0x2002_isize;
    let ctx_id = 0xCAFE_usize;
    let field = FieldSnapshot::same(1);

    let _ = ctrl.on_toggle(1, false, t0);
    let _ = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::Listening, "正在听写", None)),
        field,
        false,
        t0,
    );

    // 1. Opening the hidden menu window suspends focus cancellation while dictating.
    guard.begin_menu(menu_hwnd, ctrl.is_active());
    assert!(guard.suppresses_focus_callbacks());
    assert_eq!(
        guard.on_focus_callback(Some(menu_hwnd), true, None, true),
        FocusCallbackDecision::SuppressReset
    );
    assert!(guard.is_focus_suspended(Some(menu_hwnd), t0 + Duration::from_secs(2)));

    // 2. Poll ticks well past the 300 ms unknown-field timeout do not cancel.
    let during_menu = FieldSnapshot {
        generation: 1,
        context: FieldMatch::Unknown,
        hwnd: FieldMatch::Different,
        blocked_or_password: false,
        menu_focus_suspended: guard.is_focus_suspended(Some(menu_hwnd), t0 + Duration::from_secs(2)),
    };
    let poll = ctrl.on_poll_tick(during_menu, false, t0 + Duration::from_secs(2));
    assert!(!poll.contains(&VoiceClientAction::SendCancel));
    assert!(ctrl.is_active());

    // 3. User clicks the voice menu entry -> menu restores foreground.
    let t_click = t0 + Duration::from_secs(2);
    let plan = plan_menu_restore(true, Some(editor_hwnd), true, None);
    assert_eq!(
        plan,
        MenuRestorePlan {
            restore_hwnd: Some(editor_hwnd),
            voice_target_hwnd: Some(editor_hwnd),
        }
    );
    assert_eq!(
        guard.finish_menu_before_restore(true, false, true, plan.voice_target_hwnd, None, t_click),
        MenuCloseAction::WaitForRestore
    );
    // Synchronous OnSetFocus inside SetForegroundWindow(editor_hwnd) is suppressed
    // and must not trigger toggle before MenuOwner finishes restoring.
    assert_eq!(
        guard.on_focus_callback(Some(editor_hwnd), true, Some(true), false),
        FocusCallbackDecision::SuppressReset
    );
    let restored_snapshot = FocusReturnSnapshot {
        foreground_hwnd: Some(editor_hwnd),
        foreground_is_ours: true,
        focus_hwnd: Some(edit_ctrl_hwnd),
        focused_context_id: Some(ctx_id),
        input_generation: 1,
        thread_has_focus: true,
        voice_field_match: FieldMatch::Same,
        voice_still_active: ctrl.is_active(),
    };
    assert_eq!(
        guard.evaluate_focus_return(restored_snapshot, t_click),
        FocusReturnDecision::Idle
    );

    // 4. After MenuOwner finishes, the single 25 ms timer path requires two
    //    equal ticks before running toggle_voice and writing finished text.
    guard.mark_menu_restore_finished();
    let t_tick1 = t_click + VOICE_MENU_FOCUS_TICK_INTERVAL;
    let t_tick2 = t_tick1 + VOICE_MENU_FOCUS_TICK_INTERVAL;
    assert_eq!(
        guard.evaluate_focus_return(restored_snapshot, t_tick1),
        FocusReturnDecision::Wait
    );
    assert_eq!(
        guard.evaluate_focus_return(restored_snapshot, t_tick2),
        FocusReturnDecision::ExecuteToggle
    );
    assert!(guard.is_idle());
    let stop_actions = ctrl.on_toggle(1, false, t_tick2);
    assert_eq!(stop_actions, vec![VoiceClientAction::SendToggle]);
    let finish_actions = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::Hidden, "", Some("你好世界"))),
        field,
        false,
        t_tick2 + Duration::from_millis(80),
    );
    assert!(finish_actions.contains(&VoiceClientAction::CommitText {
        connection_id: 1,
        dictation_id: 1,
        text: "你好世界".into(),
    }));
}

#[test]
fn language_bar_menu_switching_to_another_program_cancels_running_dictation() {
    let mut guard = VoiceMenuFocusGuard::default();
    let t0 = Instant::now();
    let editor_hwnd = 0x1001_isize;
    let menu_hwnd = 0x2002_isize;
    let other_app_hwnd = 0x9999_isize;

    guard.begin_menu(menu_hwnd, true);
    assert!(guard.is_focus_suspended(Some(menu_hwnd), t0));
    assert!(!guard.is_focus_suspended(Some(other_app_hwnd), t0));

    // User clicks into another app -> focus callback immediately resets.
    assert_eq!(
        guard.on_focus_callback(Some(other_app_hwnd), false, None, true),
        FocusCallbackDecision::NormalReset
    );
    assert!(guard.is_idle());

    // Even if TrackPopupMenuEx ends without an earlier focus callback,
    // menu_still_foreground=false triggers a deferred reset.
    guard.begin_menu(menu_hwnd, true);
    assert_eq!(
        guard.finish_menu_before_restore(false, true, false, Some(editor_hwnd), None, t0),
        MenuCloseAction::RunDeferredReset
    );
    assert!(guard.is_idle());
}

#[test]
fn language_bar_menu_dismissed_resumes_running_dictation_and_writes_held_text() {
    let mut ctrl = VoiceController::default();
    let mut guard = VoiceMenuFocusGuard::default();
    let t0 = Instant::now();
    let editor_hwnd = 0x1001_isize;
    let edit_ctrl_hwnd = 0x1010_isize;
    let menu_hwnd = 0x2002_isize;
    let ctx_id = 0xCAFE_usize;

    let _ = ctrl.on_toggle(1, false, t0);
    let _ = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::Listening, "说话中", None)),
        FieldSnapshot::same(1),
        false,
        t0,
    );

    guard.begin_menu(menu_hwnd, true);
    // Finished text arrives while menu owns foreground: must be held, not written or cancelled.
    let while_open = FieldSnapshot {
        generation: 1,
        context: FieldMatch::Unknown,
        hwnd: FieldMatch::Different,
        blocked_or_password: false,
        menu_focus_suspended: guard.is_focus_suspended(Some(menu_hwnd), t0 + Duration::from_secs(1)),
    };
    let during_actions = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(view(1, VoicePhase::Hidden, "", Some("菜单期间完成"))),
        while_open,
        false,
        t0 + Duration::from_secs(1),
    );
    assert!(
        !during_actions
            .iter()
            .any(|a| matches!(a, VoiceClientAction::CommitText { .. } | VoiceClientAction::SendCancel)),
        "must not write or cancel while menu owns foreground"
    );
    assert!(ctrl.has_pending_commit());

    // User presses Esc to dismiss the menu -> focus returns to same field ->
    // two stable ticks emit ResumeActiveVoice.
    let t1 = t0 + Duration::from_secs(1);
    assert_eq!(
        guard.finish_menu_before_restore(false, true, true, Some(editor_hwnd), None, t1),
        MenuCloseAction::WaitForRestore
    );
    guard.mark_menu_restore_finished();
    let ready = FocusReturnSnapshot {
        foreground_hwnd: Some(editor_hwnd),
        foreground_is_ours: true,
        focus_hwnd: Some(edit_ctrl_hwnd),
        focused_context_id: Some(ctx_id),
        input_generation: 1,
        thread_has_focus: true,
        voice_field_match: FieldMatch::Same,
        voice_still_active: ctrl.is_active(),
    };
    assert_eq!(
        guard.evaluate_focus_return(ready, t1 + VOICE_MENU_FOCUS_TICK_INTERVAL),
        FocusReturnDecision::Wait
    );
    assert_eq!(
        guard.evaluate_focus_return(ready, t1 + VOICE_MENU_FOCUS_TICK_INTERVAL * 2),
        FocusReturnDecision::ResumeActiveVoice
    );
    // Once resumed, the held text writes into the original field immediately.
    let after = ctrl.on_poll_tick(
        FieldSnapshot::same(1),
        false,
        t1 + VOICE_MENU_FOCUS_TICK_INTERVAL * 2 + Duration::from_millis(10),
    );
    assert!(after.contains(&VoiceClientAction::CommitText {
        connection_id: 1,
        dictation_id: 1,
        text: "菜单期间完成".into(),
    }));
}

#[test]
fn no_dictation_running_leaves_every_focus_callback_on_normal_reset() {
    let mut guard = VoiceMenuFocusGuard::default();
    let t0 = Instant::now();
    let editor_hwnd = 0x1001_isize;
    let menu_hwnd = 0x2002_isize;

    // Opening the menu with no dictation running keeps the guard Idle and never
    // suppresses focus callbacks (Redeploy / Open App / AI / dismissed / Voice).
    guard.begin_menu(menu_hwnd, false);
    assert!(guard.is_idle());
    assert!(!guard.suppresses_focus_callbacks());
    assert!(!guard.is_focus_suspended(Some(menu_hwnd), t0));
    assert_eq!(
        guard.on_focus_callback(Some(menu_hwnd), true, None, true),
        FocusCallbackDecision::NormalReset
    );
    assert_eq!(
        guard.on_focus_callback(Some(menu_hwnd), true, None, false),
        FocusCallbackDecision::NormalReset
    );

    // Non-voice menu choices and dismiss leave the guard Idle with no deferred reset.
    assert_eq!(
        guard.finish_menu_before_restore(false, false, true, Some(editor_hwnd), None, t0),
        MenuCloseAction::None
    );
    assert!(guard.is_idle());
    assert_eq!(
        guard.finish_menu_before_restore(false, true, true, Some(editor_hwnd), None, t0),
        MenuCloseAction::None
    );
    assert!(guard.is_idle());

    // Even after selecting Voice and waiting for focus return, every focus callback
    // still runs NormalReset (never SuppressReset) while the guard keeps waiting.
    guard.begin_menu(menu_hwnd, false);
    assert_eq!(
        guard.finish_menu_before_restore(true, false, true, Some(editor_hwnd), None, t0),
        MenuCloseAction::WaitForRestore
    );
    assert!(!guard.suppresses_focus_callbacks());
    assert!(!guard.is_focus_suspended(Some(editor_hwnd), t0));
    assert_eq!(
        guard.on_focus_callback(Some(editor_hwnd), true, Some(true), true),
        FocusCallbackDecision::NormalReset
    );
    assert_eq!(
        guard.on_focus_callback(Some(editor_hwnd), true, Some(true), false),
        FocusCallbackDecision::NormalReset
    );
    assert_eq!(
        guard.on_focus_callback(Some(editor_hwnd), true, None, false),
        FocusCallbackDecision::NormalReset
    );
    assert!(
        guard.is_awaiting_focus_return(),
        "normal resets without dictation must not cancel the pending voice start"
    );
}

#[test]
fn late_focus_return_with_three_callbacks_toggles_once_after_last_and_dictation_lives() {
    let mut ctrl = VoiceController::default();
    let mut guard = VoiceMenuFocusGuard::default();
    let t0 = Instant::now();
    let editor_hwnd = 0x1001_isize;
    let edit_ctrl_hwnd = 0x1010_isize;
    let menu_hwnd = 0x2002_isize;
    let ctx_id = 0xCAFE_usize;

    // Open menu with no dictation running, click Voice, menu closes, focus returns late.
    guard.begin_menu(menu_hwnd, false);
    assert_eq!(
        guard.finish_menu_before_restore(true, false, true, Some(editor_hwnd), None, t0),
        MenuCloseAction::WaitForRestore
    );
    guard.mark_menu_restore_finished();
    assert!(guard.is_ready_for_timer());

    let t_return = t0 + Duration::from_millis(60);
    let mut generation = 1u64;
    let mut toggles = 0usize;

    // Simulate the three callbacks Windows sends back-to-back on late focus return:
    // 1) OnSetThreadFocus, 2) ThreadMgrEventSink::OnSetFocus, 3) KeyEventSink::OnSetFocus(TRUE).
    // Callbacks never toggle; without an active dictation they run their normal resets
    // and only clear stability / ensure the timer is armed.
    guard.note_focus_callback(); // 1) OnSetThreadFocus

    // 2) ThreadMgrEventSink::OnSetFocus
    assert_eq!(
        guard.on_focus_callback(Some(editor_hwnd), true, Some(true), false),
        FocusCallbackDecision::NormalReset
    );
    generation += 1;
    let _ = ctrl.on_cancel();
    guard.note_focus_callback();

    // 3) KeyEventSink::OnSetFocus(TRUE)
    assert_eq!(
        guard.on_focus_callback(Some(editor_hwnd), true, Some(true), false),
        FocusCallbackDecision::NormalReset
    );
    generation += 1;
    let _ = ctrl.on_cancel();
    guard.note_focus_callback();

    assert_eq!(toggles, 0);
    assert!(!ctrl.is_active());

    let ready = FocusReturnSnapshot {
        foreground_hwnd: Some(editor_hwnd),
        foreground_is_ours: true,
        focus_hwnd: Some(edit_ctrl_hwnd),
        focused_context_id: Some(ctx_id),
        input_generation: generation,
        thread_has_focus: true,
        voice_field_match: FieldMatch::Same,
        voice_still_active: false,
    };

    // First timer tick records the settled state; second equal tick 25 ms later toggles once.
    let t_tick1 = t_return + VOICE_MENU_FOCUS_TICK_INTERVAL;
    let t_tick2 = t_tick1 + VOICE_MENU_FOCUS_TICK_INTERVAL;
    assert_eq!(
        guard.evaluate_focus_return(ready, t_tick1),
        FocusReturnDecision::Wait
    );
    assert_eq!(
        guard.evaluate_focus_return(ready, t_tick2),
        FocusReturnDecision::ExecuteToggle
    );
    let _ = ctrl.on_toggle(generation, false, t_tick2);
    toggles += 1;

    assert_eq!(toggles, 1);
    assert!(guard.is_idle());
    assert!(
        ctrl.is_active(),
        "new dictation must survive after all three focus callbacks"
    );

    // Also verify the straddling case: if a callback lands between Tick 1 and Tick 2,
    // stability resets so the toggle waits for two quiet ticks after the last callback.
    let mut ctrl2 = VoiceController::default();
    let mut guard2 = VoiceMenuFocusGuard::default();
    guard2.begin_menu(menu_hwnd, false);
    assert_eq!(
        guard2.finish_menu_before_restore(true, false, true, Some(editor_hwnd), None, t0),
        MenuCloseAction::WaitForRestore
    );
    guard2.mark_menu_restore_finished();
    let mut gen2 = 10u64;
    let snap = |g| FocusReturnSnapshot {
        foreground_hwnd: Some(editor_hwnd),
        foreground_is_ours: true,
        focus_hwnd: Some(edit_ctrl_hwnd),
        focused_context_id: Some(ctx_id),
        input_generation: g,
        thread_has_focus: true,
        voice_field_match: FieldMatch::Same,
        voice_still_active: false,
    };
    assert_eq!(
        guard2.evaluate_focus_return(snap(gen2), t0 + Duration::from_millis(25)),
        FocusReturnDecision::Wait
    );
    // Late KeyEventSink::OnSetFocus arrives at +35 ms before Tick 2.
    gen2 += 1;
    let _ = ctrl2.on_cancel();
    guard2.note_focus_callback();
    assert_eq!(
        guard2.evaluate_focus_return(snap(gen2), t0 + Duration::from_millis(50)),
        FocusReturnDecision::Wait,
        "callback between ticks must reset the two-tick stability count"
    );
    assert_eq!(
        guard2.evaluate_focus_return(snap(gen2), t0 + Duration::from_millis(75)),
        FocusReturnDecision::ExecuteToggle
    );
    let _ = ctrl2.on_toggle(gen2, false, t0 + Duration::from_millis(75));
    assert!(ctrl2.is_active());
}

#[test]
fn two_equal_ticks_25ms_apart_are_required_even_when_focused_immediately() {
    let mut guard = VoiceMenuFocusGuard::default();
    let t0 = Instant::now();
    let editor_hwnd = 0x1001_isize;
    let edit_a = 0x1010_isize;
    let edit_b = 0x1020_isize;
    let menu_hwnd = 0x2002_isize;

    guard.begin_menu(menu_hwnd, false);
    assert_eq!(
        guard.finish_menu_before_restore(true, false, true, Some(editor_hwnd), None, t0),
        MenuCloseAction::WaitForRestore
    );
    guard.mark_menu_restore_finished();

    let state_a = FocusReturnSnapshot {
        foreground_hwnd: Some(editor_hwnd),
        foreground_is_ours: true,
        focus_hwnd: Some(edit_a),
        focused_context_id: Some(0xAAA1),
        input_generation: 3,
        thread_has_focus: true,
        voice_field_match: FieldMatch::Same,
        voice_still_active: false,
    };
    let state_b = FocusReturnSnapshot {
        focus_hwnd: Some(edit_b),
        focused_context_id: Some(0xBBB2),
        ..state_a
    };

    // Tick 1 at +25 ms -> Wait.
    assert_eq!(
        guard.evaluate_focus_return(state_a, t0 + Duration::from_millis(25)),
        FocusReturnDecision::Wait
    );
    // Tick too early (+40 ms, only 15 ms after Tick 1) -> still Wait.
    assert_eq!(
        guard.evaluate_focus_return(state_a, t0 + Duration::from_millis(40)),
        FocusReturnDecision::Wait
    );
    // Field changes at +50 ms -> Wait (resets stability to state_b at +50 ms).
    assert_eq!(
        guard.evaluate_focus_return(state_b, t0 + Duration::from_millis(50)),
        FocusReturnDecision::Wait
    );
    // Same state_b 25 ms later (+75 ms) -> ExecuteToggle.
    assert_eq!(
        guard.evaluate_focus_return(state_b, t0 + Duration::from_millis(75)),
        FocusReturnDecision::ExecuteToggle
    );
    assert!(guard.is_idle());
}

#[test]
fn foreign_previous_foreground_restores_thread_field_root_for_voice_only() {
    let mut guard = VoiceMenuFocusGuard::default();
    let t0 = Instant::now();
    let taskbar_hwnd = 0x7A5B_isize;
    let editor_root_hwnd = 0x1001_isize;
    let edit_ctrl_hwnd = 0x1010_isize;
    let menu_hwnd = 0x2002_isize;
    let other_app_hwnd = 0x9999_isize;

    // 1. All non-voice entries keep previous_foreground (taskbar) unchanged.
    assert_eq!(
        plan_menu_restore(false, Some(taskbar_hwnd), false, Some(editor_root_hwnd)),
        MenuRestorePlan {
            restore_hwnd: Some(taskbar_hwnd),
            voice_target_hwnd: None,
        }
    );

    // 2. Voice entry with foreign previous_foreground and known own field root:
    //    restores editor_root_hwnd, waits while taskbar is transiently foreground,
    //    then toggles after two equal ticks on editor_root_hwnd.
    let plan = plan_menu_restore(true, Some(taskbar_hwnd), false, Some(editor_root_hwnd));
    assert_eq!(
        plan,
        MenuRestorePlan {
            restore_hwnd: Some(editor_root_hwnd),
            voice_target_hwnd: Some(editor_root_hwnd),
        }
    );
    guard.begin_menu(menu_hwnd, false);
    assert_eq!(
        guard.finish_menu_before_restore(
            true,
            false,
            true,
            plan.voice_target_hwnd,
            Some(taskbar_hwnd),
            t0,
        ),
        MenuCloseAction::WaitForRestore
    );
    guard.mark_menu_restore_finished();

    // Taskbar still briefly foreground while SetForegroundWindow(editor_root_hwnd) completes.
    assert_eq!(
        guard.evaluate_focus_return(
            FocusReturnSnapshot {
                foreground_hwnd: Some(taskbar_hwnd),
                foreground_is_ours: false,
                focus_hwnd: None,
                focused_context_id: None,
                input_generation: 1,
                thread_has_focus: false,
                voice_field_match: FieldMatch::Same,
                voice_still_active: false,
            },
            t0 + Duration::from_millis(25),
        ),
        FocusReturnDecision::Wait
    );

    // Foreground arrives on editor_root_hwnd -> two equal ticks -> ExecuteToggle.
    let editor_ready = FocusReturnSnapshot {
        foreground_hwnd: Some(editor_root_hwnd),
        foreground_is_ours: true,
        focus_hwnd: Some(edit_ctrl_hwnd),
        focused_context_id: Some(0xCAFE),
        input_generation: 2,
        thread_has_focus: true,
        voice_field_match: FieldMatch::Same,
        voice_still_active: false,
    };
    assert_eq!(
        guard.evaluate_focus_return(editor_ready, t0 + Duration::from_millis(50)),
        FocusReturnDecision::Wait
    );
    assert_eq!(
        guard.evaluate_focus_return(editor_ready, t0 + Duration::from_millis(75)),
        FocusReturnDecision::ExecuteToggle
    );
    assert!(guard.is_idle());

    // 3. Voice entry with foreign previous_foreground and NO known own field root:
    //    does nothing and stays Idle.
    let no_root_plan = plan_menu_restore(true, Some(taskbar_hwnd), false, None);
    assert_eq!(
        no_root_plan,
        MenuRestorePlan {
            restore_hwnd: Some(taskbar_hwnd),
            voice_target_hwnd: None,
        }
    );
    guard.begin_menu(menu_hwnd, false);
    assert_eq!(
        guard.finish_menu_before_restore(
            true,
            false,
            true,
            no_root_plan.voice_target_hwnd,
            Some(taskbar_hwnd),
            t0,
        ),
        MenuCloseAction::None
    );
    assert!(guard.is_idle());

    // 4. If a third foreign program takes foreground while waiting after taskbar restore,
    //    abort immediately and never start in another program.
    guard.begin_menu(menu_hwnd, false);
    assert_eq!(
        guard.finish_menu_before_restore(
            true,
            false,
            true,
            Some(editor_root_hwnd),
            Some(taskbar_hwnd),
            t0,
        ),
        MenuCloseAction::WaitForRestore
    );
    guard.mark_menu_restore_finished();
    assert_eq!(
        guard.evaluate_focus_return(
            FocusReturnSnapshot {
                foreground_hwnd: Some(other_app_hwnd),
                foreground_is_ours: false,
                focus_hwnd: None,
                focused_context_id: Some(0xCAFE),
                input_generation: 2,
                thread_has_focus: false,
                voice_field_match: FieldMatch::Same,
                voice_still_active: false,
            },
            t0 + Duration::from_millis(25),
        ),
        FocusReturnDecision::Abort {
            run_deferred_reset: false
        }
    );

    // 5. Direct OnMenuSelect route also refuses foreign foreground.
    assert!(!guard.begin_direct_menu_select(Some(other_app_hwnd), false, false, t0));
    assert!(guard.is_idle());

    // 6. Active dictation + taskbar right-click + Voice entry: restores editor_root_hwnd,
    //    suppresses transient taskbar callbacks, and toggles after two equal ticks.
    guard.begin_menu(menu_hwnd, true);
    assert_eq!(
        guard.finish_menu_before_restore(
            true,
            false,
            true,
            Some(editor_root_hwnd),
            Some(taskbar_hwnd),
            t0,
        ),
        MenuCloseAction::WaitForRestore
    );
    guard.mark_menu_restore_finished();
    assert_eq!(
        guard.on_focus_callback(Some(taskbar_hwnd), false, Some(true), false),
        FocusCallbackDecision::SuppressReset
    );
    let active_editor_ready = FocusReturnSnapshot {
        voice_still_active: true,
        ..editor_ready
    };
    assert_eq!(
        guard.evaluate_focus_return(active_editor_ready, t0 + Duration::from_millis(25)),
        FocusReturnDecision::Wait
    );
    assert_eq!(
        guard.evaluate_focus_return(active_editor_ready, t0 + Duration::from_millis(50)),
        FocusReturnDecision::ExecuteToggle
    );
    assert!(guard.is_idle());
}

#[test]
fn language_bar_menu_expiry_and_active_voice_field_checks() {
    let mut guard = VoiceMenuFocusGuard::default();
    let t0 = Instant::now();
    let editor_hwnd = 0x1001_isize;
    let edit_ctrl_hwnd = 0x1010_isize;
    let menu_hwnd = 0x2002_isize;
    let other_app_hwnd = 0x9999_isize;

    let not_ready = FocusReturnSnapshot {
        foreground_hwnd: Some(editor_hwnd),
        foreground_is_ours: true,
        focus_hwnd: Some(edit_ctrl_hwnd),
        focused_context_id: None,
        input_generation: 1,
        thread_has_focus: true,
        voice_field_match: FieldMatch::Same,
        voice_still_active: false,
    };

    // 1. Late focus return that never arrives expires at VOICE_MENU_FOCUS_RETURN_TIMEOUT.
    guard.begin_menu(menu_hwnd, false);
    assert_eq!(
        guard.finish_menu_before_restore(true, false, true, Some(editor_hwnd), None, t0),
        MenuCloseAction::WaitForRestore
    );
    guard.mark_menu_restore_finished();
    assert_eq!(
        guard.evaluate_focus_return(
            not_ready,
            t0 + VOICE_MENU_FOCUS_RETURN_TIMEOUT - Duration::from_millis(1),
        ),
        FocusReturnDecision::Wait
    );
    assert_eq!(
        guard.evaluate_focus_return(not_ready, t0 + VOICE_MENU_FOCUS_RETURN_TIMEOUT),
        FocusReturnDecision::Abort {
            run_deferred_reset: false
        }
    );
    assert!(guard.is_idle());

    // 2. Another program taking foreground aborts immediately.
    guard.begin_menu(menu_hwnd, false);
    let _ = guard.finish_menu_before_restore(true, false, true, Some(editor_hwnd), None, t0);
    guard.mark_menu_restore_finished();
    assert_eq!(
        guard.evaluate_focus_return(
            FocusReturnSnapshot {
                foreground_hwnd: Some(other_app_hwnd),
                foreground_is_ours: false,
                focus_hwnd: None,
                focused_context_id: Some(0xCAFE),
                input_generation: 1,
                thread_has_focus: false,
                voice_field_match: FieldMatch::Same,
                voice_still_active: false,
            },
            t0 + Duration::from_millis(10),
        ),
        FocusReturnDecision::Abort {
            run_deferred_reset: false
        }
    );

    // 3. Stopping an active dictation waits if child HWND is temporarily unknown,
    //    aborts if a different field took focus, and never starts a new dictation
    //    if the active one already ended before focus returned.
    guard.begin_menu(menu_hwnd, true);
    let _ = guard.finish_menu_before_restore(true, false, true, Some(editor_hwnd), None, t0);
    guard.mark_menu_restore_finished();
    assert_eq!(
        guard.evaluate_focus_return(
            FocusReturnSnapshot {
                foreground_hwnd: Some(editor_hwnd),
                foreground_is_ours: true,
                focus_hwnd: Some(edit_ctrl_hwnd),
                focused_context_id: Some(0xCAFE),
                input_generation: 1,
                thread_has_focus: true,
                voice_field_match: FieldMatch::Unknown,
                voice_still_active: true,
            },
            t0 + Duration::from_millis(40),
        ),
        FocusReturnDecision::Wait
    );
    assert_eq!(
        guard.evaluate_focus_return(
            FocusReturnSnapshot {
                foreground_hwnd: Some(editor_hwnd),
                foreground_is_ours: true,
                focus_hwnd: Some(edit_ctrl_hwnd),
                focused_context_id: Some(0xCAFE),
                input_generation: 1,
                thread_has_focus: true,
                voice_field_match: FieldMatch::Different,
                voice_still_active: true,
            },
            t0 + Duration::from_millis(60),
        ),
        FocusReturnDecision::Abort {
            run_deferred_reset: true
        }
    );

    guard.begin_menu(menu_hwnd, true);
    let _ = guard.finish_menu_before_restore(true, false, true, Some(editor_hwnd), None, t0);
    guard.mark_menu_restore_finished();
    assert_eq!(
        guard.evaluate_focus_return(
            FocusReturnSnapshot {
                foreground_hwnd: Some(editor_hwnd),
                foreground_is_ours: true,
                focus_hwnd: Some(edit_ctrl_hwnd),
                focused_context_id: Some(0xCAFE),
                input_generation: 1,
                thread_has_focus: true,
                voice_field_match: FieldMatch::Same,
                voice_still_active: false,
            },
            t0 + Duration::from_millis(20),
        ),
        FocusReturnDecision::Abort {
            run_deferred_reset: false
        }
    );
}
