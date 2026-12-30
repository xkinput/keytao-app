#[allow(dead_code)]
#[path = "../src/voice_state.rs"]
mod voice_state;

use std::time::{Duration, Instant};

use keytao_ime_ipc::{VoicePhase, VoiceView};
use voice_state::{
    is_plain_esc, is_taskbar_window_class, voice_allowed_for_process_identity,
    voice_menu_click_action, voice_menu_had_voice_at_open, voice_shortcut_enabled, FieldMatch,
    FieldSnapshot, PendingVoiceMenuStart, VoiceClientAction, VoiceController,
    VoiceMenuClickAction, VoiceMenuStartTick, VoiceRpcResult, SECURITY_MANDATORY_MEDIUM_RID,
    VOICE_COMMIT_TIMEOUT, VOICE_FIELD_UNKNOWN_TIMEOUT, VOICE_MENU_FOCUS_CANCEL_WINDOW,
    VOICE_MENU_START_TIMEOUT, VOICE_START_ESC_TIMEOUT,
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

    // M4: Process identity matches server's voice_allowed_for_connection rule:
    // Medium or higher non-AppContainer is allowed; AppContainer, low IL, or
    // unreadable token fails closed.
    assert!(voice_allowed_for_process_identity(
        Some(false),
        Some(SECURITY_MANDATORY_MEDIUM_RID),
    ));
    assert!(voice_allowed_for_process_identity(Some(false), Some(0x2100)));
    assert!(voice_allowed_for_process_identity(Some(false), Some(0x3000)));
    assert!(!voice_allowed_for_process_identity(
        Some(false),
        Some(SECURITY_MANDATORY_MEDIUM_RID - 1),
    ));
    assert!(!voice_allowed_for_process_identity(Some(false), Some(0x1000)));
    assert!(!voice_allowed_for_process_identity(Some(false), None));
    assert!(!voice_allowed_for_process_identity(
        Some(true),
        Some(SECURITY_MANDATORY_MEDIUM_RID),
    ));
    assert!(!voice_allowed_for_process_identity(
        None,
        Some(SECURITY_MANDATORY_MEDIUM_RID),
    ));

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
fn old_server_unsupported_disables_voice_and_shows_start_failed_bar_for_four_seconds() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let field = FieldSnapshot::same(1);
    let _ = ctrl.on_toggle(1, false, t0);
    let actions = ctrl.on_rpc_result(1, VoiceRpcResult::Unsupported, field, false, t0);
    assert!(actions.contains(&VoiceClientAction::CloseIdle));
    assert!(actions.contains(&VoiceClientAction::DisableVoiceForSession));
    assert!(ctrl.is_unsupported());
    let bar = ctrl
        .visible_view(false)
        .expect("unsupported refusal must show start-failed bar");
    assert_eq!(bar.phase, VoicePhase::Failed);
    assert_eq!(bar.text, "语音输入没有启动");
    assert!(ctrl.on_toggle(1, false, t0).is_empty());
    // Auto-hides after 4 s without polling server.
    let mid = ctrl.on_poll_tick(field, false, t0 + Duration::from_secs(2));
    assert!(mid.is_empty());
    let end = ctrl.on_poll_tick(field, false, t0 + Duration::from_secs(4));
    assert!(end.contains(&VoiceClientAction::CloseIdle));
    assert!(!ctrl.wants_poll_timer());
    assert!(ctrl.visible_view(false).is_none());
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

    // 1. Hung server without any answer yet: Esc is swallowed for the full
    // start-bar request timeout (2 s), including at 1.2 s, and no redundant
    // SendPoll { ack: 0 } is queued while VoiceToggle is in flight.
    let actions = ctrl.on_toggle(1, false, t0);
    assert_eq!(actions, vec![VoiceClientAction::SendToggle]);
    assert!(ctrl.should_swallow_esc(false, t0));
    assert!(ctrl.should_swallow_esc(false, t0 + Duration::from_millis(1200)));
    assert!(ctrl.should_swallow_esc(
        false,
        t0 + VOICE_START_ESC_TIMEOUT - Duration::from_millis(1)
    ));
    assert!(
        !ctrl.should_swallow_esc(false, t0 + VOICE_START_ESC_TIMEOUT),
        "Esc must not be swallowed after start request timeout without any answer"
    );
    assert!(
        !ctrl
            .on_poll_tick(field, false, t0 + Duration::from_millis(80))
            .iter()
            .any(|a| matches!(a, VoiceClientAction::SendPoll { .. })),
        "must not queue a poll loop while initial VoiceToggle has not answered"
    );

    // 2. First failed VoiceToggle ends the start at once, shows "语音输入没有启动"
    // for 4 s without polling the server, and emits CloseIdle.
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
    assert!(!ctrl.is_active());
    assert!(ctrl.is_showing_error());
    assert_eq!(
        ctrl.visible_view(false).map(|v| v.text.as_str()),
        Some("语音输入没有启动")
    );
    assert!(
        ctrl.on_poll_tick(field, false, t0 + Duration::from_secs(1))
            .is_empty(),
        "local error countdown must not send server RPC polls"
    );
    assert!(fail_actions.contains(&VoiceClientAction::CloseIdle));
    let expired = ctrl.on_poll_tick(field, false, t0 + Duration::from_millis(4_200));
    assert!(expired.contains(&VoiceClientAction::CloseIdle));
    assert!(!ctrl.wants_poll_timer());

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
fn is_dictating_covers_starting_listening_converting_but_not_errors_or_pending_text() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let field = FieldSnapshot::same(1);
    assert!(!ctrl.is_dictating());

    // Starting (awaiting_start before first view).
    let _ = ctrl.on_toggle(1, false, t0);
    assert!(ctrl.is_dictating());

    // Slow helper: nonzero dictation while phase is still Hidden and no finished text.
    let _ = ctrl.on_rpc_result(1, VoiceRpcResult::View(view(1, VoicePhase::Hidden, "", None)), field, false, t0);
    assert!(ctrl.is_dictating());

    // Listening and Converting.
    let _ = ctrl.on_rpc_result(1, VoiceRpcResult::View(view(1, VoicePhase::Listening, "你", None)), field, false, t0);
    assert!(ctrl.is_dictating());
    let _ = ctrl.on_rpc_result(1, VoiceRpcResult::View(view(1, VoicePhase::Converting, "你好", None)), field, false, t0);
    assert!(ctrl.is_dictating());

    // Finished text waiting behind an open composition is active, NOT dictating.
    let _ = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView {
            epoch: 2,
            dictation: 0,
            phase: VoicePhase::Hidden,
            text: String::new(),
            level: 0.0,
            finished_id: Some(1),
            finished: Some("你好".into()),
        }),
        field,
        true,
        t0,
    );
    assert!(ctrl.is_active());
    assert!(!ctrl.is_dictating());

    // Legacy view without finished_id whose own text is finished is NOT dictating.
    let _ = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView {
            epoch: 2,
            dictation: 1,
            phase: VoicePhase::Hidden,
            text: String::new(),
            level: 0.0,
            finished_id: None,
            finished: Some("你好".into()),
        }),
        field,
        true,
        t0,
    );
    assert!(!ctrl.is_dictating());

    // M3: Dictation #2 starting behind unacked finished text of Dictation #1 IS dictating.
    let _ = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::View(VoiceView {
            epoch: 3,
            dictation: 2,
            phase: VoicePhase::Hidden,
            text: String::new(),
            level: 0.0,
            finished_id: Some(1),
            finished: Some("你好".into()),
        }),
        field,
        true,
        t0,
    );
    assert!(ctrl.is_dictating());

    // Error phases are never dictating, but starting from an error bar sets
    // awaiting_start so is_dictating() is true while SendToggle is in flight,
    // and a timeout/TransientError ends cleanly without leaving a stuck error bar.
    for phase in [
        VoicePhase::NoPermission,
        VoicePhase::NoMicrophone,
        VoicePhase::NoModel,
        VoicePhase::Failed,
    ] {
        let mut err_ctrl = VoiceController::default();
        let _ = err_ctrl.on_toggle(1, false, t0);
        let _ = err_ctrl.on_rpc_result(1, VoiceRpcResult::View(view(1, phase, "", None)), field, false, t0);
        assert!(err_ctrl.is_showing_error());
        assert!(!err_ctrl.is_dictating(), "error phase {phase:?} must not count as dictating");

        let retry = err_ctrl.on_toggle(1, false, t0 + Duration::from_millis(50));
        assert_eq!(retry, vec![VoiceClientAction::SendToggle]);
        assert!(err_ctrl.is_dictating(), "starting from {phase:?} must count as dictating while in flight");
        assert!(!err_ctrl.is_showing_error());
        assert!(err_ctrl.should_swallow_esc(false, t0 + Duration::from_millis(50)));
        assert!(!err_ctrl.should_swallow_esc(
            false,
            t0 + Duration::from_millis(50) + VOICE_START_ESC_TIMEOUT
        ));

        let timeout = err_ctrl.on_rpc_result(
            1,
            VoiceRpcResult::TransientError,
            field,
            false,
            t0 + Duration::from_secs(2),
        );
        assert!(timeout.contains(&VoiceClientAction::CloseIdle));
        assert!(!err_ctrl.is_active());
        assert!(!err_ctrl.is_dictating());
        assert!(err_ctrl.is_showing_error());
        assert_eq!(
            err_ctrl.visible_view(false).map(|v| v.text.as_str()),
            Some("语音输入没有启动")
        );
        let expired = err_ctrl.on_poll_tick(field, false, t0 + Duration::from_secs(6));
        assert!(expired.contains(&VoiceClientAction::CloseIdle));
        assert!(!err_ctrl.is_showing_error());
        assert!(err_ctrl.visible_view(false).is_none());
    }
}

#[test]
fn voice_menu_click_meaning_depends_on_state_at_open_including_finished_and_taskbar() {
    let t0 = Instant::now();
    let mut cancelled_at = None;

    // Idle at open -> Start.
    let voice_at_open = voice_menu_had_voice_at_open(false, cancelled_at, t0);
    assert!(!voice_at_open);
    assert_eq!(
        voice_menu_click_action(voice_at_open, false, &mut cancelled_at),
        VoiceMenuClickAction::Start
    );

    // Running at open & still running at click -> StopRunning.
    let voice_at_open = voice_menu_had_voice_at_open(true, cancelled_at, t0);
    assert!(voice_at_open);
    assert_eq!(
        voice_menu_click_action(voice_at_open, true, &mut cancelled_at),
        VoiceMenuClickAction::StopRunning
    );

    // Running at open & finished while menu was open -> DoNothing (never starts a second one).
    assert_eq!(
        voice_menu_click_action(voice_at_open, false, &mut cancelled_at),
        VoiceMenuClickAction::DoNothing
    );

    // Taskbar case (S1): focus change cancelled a running dictation < 1 s before menu opened ->
    // first click is DoNothing AND clears focus_cancelled_at so an immediate second click starts.
    cancelled_at = Some(t0);
    let recent = voice_menu_had_voice_at_open(
        false,
        cancelled_at,
        t0 + VOICE_MENU_FOCUS_CANCEL_WINDOW - Duration::from_millis(1),
    );
    assert!(recent);
    assert_eq!(
        voice_menu_click_action(recent, false, &mut cancelled_at),
        VoiceMenuClickAction::DoNothing
    );
    assert_eq!(cancelled_at, None);
    let second_open = voice_menu_had_voice_at_open(
        false,
        cancelled_at,
        t0 + Duration::from_millis(500),
    );
    assert!(!second_open);
    assert_eq!(
        voice_menu_click_action(second_open, false, &mut cancelled_at),
        VoiceMenuClickAction::Start
    );

    // Cancelled >= 1 s before menu opened -> normal Start.
    cancelled_at = Some(t0);
    let old = voice_menu_had_voice_at_open(false, cancelled_at, t0 + VOICE_MENU_FOCUS_CANCEL_WINDOW);
    assert!(!old);
    assert_eq!(
        voice_menu_click_action(old, false, &mut cancelled_at),
        VoiceMenuClickAction::Start
    );

    // Taskbar window class allowlist rejects foreign app windows.
    for cls in [
        "Shell_TrayWnd",
        "Shell_SecondaryTrayWnd",
        "NotifyIconOverflowWindow",
        "TopLevelWindowForOverflowXamlIsland",
    ] {
        assert!(is_taskbar_window_class(cls));
    }
    assert!(!is_taskbar_window_class("Notepad"));
}

#[test]
fn pending_voice_menu_start_requires_two_equal_ticks_and_drops_on_other_context_or_deadline() {
    let t0 = Instant::now();
    let ctx_a = 0x1001;
    let ctx_b = 0x2002;

    // Known pre-menu focus window: must see that exact window and context twice in a row.
    let mut pending = PendingVoiceMenuStart::new(ctx_a, Some(10), t0);
    assert_eq!(pending.poll(None, Some(ctx_a), t0 + Duration::from_millis(25)), VoiceMenuStartTick::Wait);
    assert_eq!(pending.poll(Some(99), Some(ctx_a), t0 + Duration::from_millis(50)), VoiceMenuStartTick::Wait);
    assert_eq!(pending.poll(Some(10), Some(ctx_a), t0 + Duration::from_millis(75)), VoiceMenuStartTick::Wait);
    // Transient null breaks the streak.
    assert_eq!(pending.poll(None, Some(ctx_a), t0 + Duration::from_millis(100)), VoiceMenuStartTick::Wait);
    assert_eq!(pending.poll(Some(10), Some(ctx_a), t0 + Duration::from_millis(125)), VoiceMenuStartTick::Wait);
    assert_eq!(pending.poll(Some(10), Some(ctx_a), t0 + Duration::from_millis(150)), VoiceMenuStartTick::Start);

    // Taskbar case (pre-menu GetFocus() was null): accepts any non-null focus HWND stable across 2 ticks.
    let mut taskbar = PendingVoiceMenuStart::new(ctx_a, None, t0);
    assert_eq!(taskbar.poll(Some(20), Some(ctx_a), t0 + Duration::from_millis(25)), VoiceMenuStartTick::Wait);
    assert_eq!(taskbar.poll(Some(21), Some(ctx_a), t0 + Duration::from_millis(50)), VoiceMenuStartTick::Wait);
    assert_eq!(taskbar.poll(Some(21), Some(ctx_a), t0 + Duration::from_millis(75)), VoiceMenuStartTick::Start);

    // M2: While the thread does not have Win32 keyboard focus yet (focus_hwnd == None),
    // a transient non-matching context waits instead of dropping early, resets any prior
    // match streak, and still starts once the originating context + focus return for 2 ticks.
    let mut transient = PendingVoiceMenuStart::new(ctx_a, Some(10), t0);
    assert_eq!(transient.poll(Some(10), Some(ctx_a), t0 + Duration::from_millis(25)), VoiceMenuStartTick::Wait);
    assert_eq!(transient.poll(None, Some(ctx_b), t0 + Duration::from_millis(50)), VoiceMenuStartTick::Wait);
    assert_eq!(transient.poll(Some(10), Some(ctx_a), t0 + Duration::from_millis(75)), VoiceMenuStartTick::Wait);
    assert_eq!(transient.poll(Some(10), Some(ctx_a), t0 + Duration::from_millis(100)), VoiceMenuStartTick::Start);

    // Waiting without focus still drops once the 500 ms deadline expires.
    let mut transient_timeout = PendingVoiceMenuStart::new(ctx_a, Some(10), t0);
    assert_eq!(transient_timeout.poll(None, Some(ctx_b), t0 + Duration::from_millis(475)), VoiceMenuStartTick::Wait);
    assert_eq!(transient_timeout.poll(None, Some(ctx_b), t0 + VOICE_MENU_START_TIMEOUT), VoiceMenuStartTick::Drop);

    // Different focused context while the thread has focus drops immediately and never starts.
    let mut switched = PendingVoiceMenuStart::new(ctx_a, Some(10), t0);
    assert_eq!(switched.poll(Some(10), Some(ctx_b), t0 + Duration::from_millis(25)), VoiceMenuStartTick::Drop);
    let mut switched_taskbar = PendingVoiceMenuStart::new(ctx_a, None, t0);
    assert_eq!(switched_taskbar.poll(Some(20), Some(ctx_b), t0 + Duration::from_millis(25)), VoiceMenuStartTick::Drop);

    // Deadline drops even if focus and context match on that tick.
    let mut expired = PendingVoiceMenuStart::new(ctx_a, Some(10), t0);
    assert_eq!(expired.poll(Some(10), Some(ctx_a), t0 + Duration::from_millis(475)), VoiceMenuStartTick::Wait);
    assert_eq!(expired.poll(Some(10), Some(ctx_a), t0 + VOICE_MENU_START_TIMEOUT), VoiceMenuStartTick::Drop);
}

#[test]
fn starting_bar_is_visible_immediately_on_toggle_and_non_shortcut_keys_behave_as_listening() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();

    let actions = ctrl.on_toggle(1, false, t0);
    assert_eq!(actions, vec![VoiceClientAction::SendToggle]);

    // Visible at once with loader icon (Converting) and no sentence.
    let shown = ctrl
        .visible_view(false)
        .expect("starting bar must be visible immediately on toggle");
    assert_eq!(shown.phase, VoicePhase::Converting);
    assert!(shown.text.is_empty());

    // While starting: not an error bar (typing keys do not dismiss it), Esc cancels,
    // and open composition temporarily hides the bar while dictation stays active.
    assert!(!ctrl.is_showing_error());
    assert!(ctrl.is_dictating());
    assert!(ctrl.should_swallow_esc(false, t0));
    assert!(ctrl.visible_view(true).is_none());
}

#[test]
fn start_timeout_and_unsupported_show_start_failed_bar_for_four_seconds_while_password_stays_silent() {
    let t0 = Instant::now();
    let field = FieldSnapshot::same(1);

    // 1. Password field stays completely silent.
    let mut pw = VoiceController::default();
    assert!(pw.on_toggle(1, true, t0).is_empty());
    assert!(pw.visible_view(false).is_none());
    assert!(!pw.is_showing_error());

    // 2. Request failed / timed out on initial VoiceToggle shows "语音输入没有启动" for 4 s.
    let mut ctrl = VoiceController::default();
    let _ = ctrl.on_toggle(1, false, t0);
    let actions = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::TransientError,
        field,
        false,
        t0 + Duration::from_millis(200),
    );
    assert!(actions.contains(&VoiceClientAction::CloseIdle));
    assert!(ctrl.is_showing_error());
    assert!(!ctrl.is_dictating());
    assert!(!ctrl.should_swallow_esc(false, t0 + Duration::from_millis(200)));
    let bar = ctrl
        .visible_view(false)
        .expect("start timeout must show error bar");
    assert_eq!(bar.phase, VoicePhase::Failed);
    assert_eq!(bar.text, "语音输入没有启动");

    // Local error keeps poll timer alive for the 4 s timeout without sending RPC polls.
    assert!(ctrl.wants_poll_timer());
    let mid_tick = ctrl.on_poll_tick(field, false, t0 + Duration::from_secs(2));
    assert!(
        !mid_tick
            .iter()
            .any(|a| matches!(a, VoiceClientAction::SendPoll { .. })),
        "local error bar must not poll server"
    );
    assert!(ctrl.visible_view(false).is_some());

    // After 4 s, bar hides and stops polling.
    let end_tick = ctrl.on_poll_tick(field, false, t0 + Duration::from_millis(4_300));
    assert!(end_tick.contains(&VoiceClientAction::CloseIdle));
    assert!(ctrl.visible_view(false).is_none());
    assert!(!ctrl.wants_poll_timer());

    // 3. Unsupported shows "语音输入没有启动" for 4 s while disabling voice for the session.
    let mut unsup = VoiceController::default();
    let _ = unsup.on_toggle(1, false, t0);
    let u_actions = unsup.on_rpc_result(
        1,
        VoiceRpcResult::Unsupported,
        field,
        false,
        t0 + Duration::from_millis(50),
    );
    assert!(u_actions.contains(&VoiceClientAction::DisableVoiceForSession));
    assert!(unsup.is_unsupported());
    let u_bar = unsup
        .visible_view(false)
        .expect("unsupported refusal must show error bar");
    assert_eq!(u_bar.phase, VoicePhase::Failed);
    assert_eq!(u_bar.text, "语音输入没有启动");
}

#[test]
fn unsupported_rpc_after_focus_moves_to_password_field_must_not_show_start_failed_bar() {
    // Case A: User toggles in a normal field, then moves into a password field
    // before VoiceRpcResult::Unsupported arrives.
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let _ = ctrl.on_toggle(1, false, t0);

    let password_field = FieldSnapshot {
        generation: 2,
        context: FieldMatch::Different,
        hwnd: FieldMatch::Different,
        blocked_or_password: true,
    };
    let _ = ctrl.on_rpc_result(
        1,
        VoiceRpcResult::Unsupported,
        password_field,
        false,
        t0 + Duration::from_millis(50),
    );
    assert!(
        ctrl.visible_view(false).is_none() && !ctrl.is_showing_error(),
        "StartFailed bar must never appear when focus is in a password field"
    );

    // Case B: Focus change already cancelled voice (not active), then a late
    // VoiceRpcResult::Unsupported arrives while focus is in a password field.
    let mut ctrl2 = VoiceController::default();
    let _ = ctrl2.on_toggle(1, false, t0);
    let _ = ctrl2.on_cancel();
    let _ = ctrl2.on_rpc_result(
        1,
        VoiceRpcResult::Unsupported,
        password_field,
        false,
        t0 + Duration::from_millis(60),
    );
    assert!(
        ctrl2.visible_view(false).is_none() && !ctrl2.is_showing_error(),
        "late Unsupported after cancel must not show StartFailed over a password field"
    );

    // Case C: Focus moved to a different normal field before Unsupported arrived.
    let mut ctrl3 = VoiceController::default();
    let _ = ctrl3.on_toggle(1, false, t0);
    let other_field = FieldSnapshot {
        generation: 2,
        context: FieldMatch::Different,
        hwnd: FieldMatch::Different,
        blocked_or_password: false,
    };
    let _ = ctrl3.on_rpc_result(
        1,
        VoiceRpcResult::Unsupported,
        other_field,
        false,
        t0 + Duration::from_millis(70),
    );
    assert!(
        ctrl3.visible_view(false).is_none() && !ctrl3.is_showing_error(),
        "Unsupported after field change must not show StartFailed in the new field"
    );
}
