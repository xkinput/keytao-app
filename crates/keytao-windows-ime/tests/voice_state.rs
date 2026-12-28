#[allow(dead_code)]
#[path = "../src/voice_state.rs"]
mod voice_state;

use std::time::{Duration, Instant};

use keytao_ime_ipc::{VoicePhase, VoiceView};
use voice_state::{
    VoiceClientAction, VoiceController, VoiceRpcResult, VOICE_COMMIT_TIMEOUT,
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
        finished: finished.map(str::to_owned),
    }
}

#[test]
fn start_text_finish_writes_once_and_acks_only_after_write() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();

    assert!(!ctrl.is_active());
    assert!(!ctrl.should_swallow_esc(false));

    let actions = ctrl.on_toggle(1, Some(0x100), Some(0x200), false);
    assert_eq!(
        actions,
        vec![VoiceClientAction::SendToggle, VoiceClientAction::StartPollTimer]
    );
    assert!(ctrl.should_swallow_esc(false));

    // Helper becomes Listening with partial text.
    let actions = ctrl.on_rpc_result(
        VoiceRpcResult::View(view(1, VoicePhase::Listening, "你好", None)),
        false,
        t0,
    );
    assert!(actions.contains(&VoiceClientAction::UpdateBar));
    assert_eq!(ctrl.visible_view(false).unwrap().text, "你好");
    assert_eq!(ctrl.pending_ack(), 0);

    // Finished text arrives: must commit first, NOT ack yet.
    let actions = ctrl.on_rpc_result(
        VoiceRpcResult::View(view(1, VoicePhase::Hidden, "", Some("你好世界"))),
        false,
        t0 + Duration::from_millis(200),
    );
    assert!(actions.contains(&VoiceClientAction::CommitText {
        dictation_id: 1,
        text: "你好世界".into(),
    }));
    assert_eq!(ctrl.pending_ack(), 0);
    assert!(!actions.iter().any(|a| matches!(a, VoiceClientAction::SendPoll { ack: 1 })));

    // Before write completes, a duplicate poll answer with the same finished id must NOT write again.
    let dup = ctrl.on_rpc_result(
        VoiceRpcResult::View(view(1, VoicePhase::Hidden, "", Some("你好世界"))),
        false,
        t0 + Duration::from_millis(280),
    );
    assert!(!dup.iter().any(|a| matches!(a, VoiceClientAction::CommitText { .. })));

    // Now the async edit session confirms the text was written -> ack is sent!
    let ack_actions = ctrl.on_commit_succeeded(1);
    assert_eq!(ack_actions, vec![VoiceClientAction::SendPoll { ack: 1 }]);
    assert!(ctrl.is_written(1));

    // Even if the ack reply is lost or the client reconnects to the SAME server
    // and receives id=1 again, it MUST NEVER be written a second time!
    ctrl.set_server_key(0); // same server reconnect
    let replay = ctrl.on_rpc_result(
        VoiceRpcResult::View(view(1, VoicePhase::Hidden, "", Some("你好世界"))),
        false,
        t0 + Duration::from_millis(360),
    );
    assert!(!replay.iter().any(|a| matches!(a, VoiceClientAction::CommitText { .. })));
    assert!(replay.contains(&VoiceClientAction::SendPoll { ack: 1 }));

    // Server confirms ack (idle view) -> timer stops cleanly.
    let done = ctrl.on_rpc_result(
        VoiceRpcResult::View(VoiceView::default()),
        false,
        t0 + Duration::from_millis(440),
    );
    assert!(done.contains(&VoiceClientAction::StopPollTimer));
    assert!(!ctrl.is_active());
}

#[test]
fn password_field_blocks_toggle() {
    let mut ctrl = VoiceController::default();
    let actions = ctrl.on_toggle(1, Some(0x100), Some(0x200), true);
    assert!(actions.is_empty());
    assert!(!ctrl.is_active());
}

#[test]
fn esc_swallowed_only_during_listening_or_converting_and_not_composing() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    assert!(!ctrl.should_swallow_esc(false));

    let _ = ctrl.on_toggle(1, None, None, false);
    assert!(ctrl.should_swallow_esc(false));
    assert!(!ctrl.should_swallow_esc(true));

    let _ = ctrl.on_rpc_result(
        VoiceRpcResult::View(view(1, VoicePhase::Listening, "测试", None)),
        false,
        t0,
    );
    assert!(ctrl.should_swallow_esc(false));
    assert!(!ctrl.should_swallow_esc(true));

    let _ = ctrl.on_rpc_result(
        VoiceRpcResult::View(view(1, VoicePhase::Converting, "测试", None)),
        false,
        t0,
    );
    assert!(ctrl.should_swallow_esc(false));

    // Error phase does NOT swallow Esc (it dismisses on next key without swallowing).
    let _ = ctrl.on_rpc_result(
        VoiceRpcResult::View(view(1, VoicePhase::NoModel, "", None)),
        false,
        t0,
    );
    assert!(!ctrl.should_swallow_esc(false));
    assert!(ctrl.is_showing_error());

    let _ = ctrl.on_cancel();
    assert!(!ctrl.should_swallow_esc(false));
}

#[test]
fn focus_or_window_change_cancels_and_drops_pending_text() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let _ = ctrl.on_toggle(10, Some(0x111), Some(0x222), false);
    let _ = ctrl.on_rpc_result(
        VoiceRpcResult::View(view(1, VoicePhase::Listening, "旧窗口", None)),
        false,
        t0,
    );

    // Different HWND on poll tick -> cancels!
    let actions = ctrl.on_poll_tick(10, Some(0x111), Some(0x999), false, t0);
    assert!(actions.contains(&VoiceClientAction::SendCancel));
    assert!(actions.contains(&VoiceClientAction::StopPollTimer));
    assert!(!ctrl.is_active());
}

#[test]
fn composition_opened_while_listening_hides_bar_and_waits_then_commits_after_10s() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let _ = ctrl.on_toggle(1, Some(0x10), Some(0x20), false);
    let _ = ctrl.on_rpc_result(
        VoiceRpcResult::View(view(1, VoicePhase::Listening, "说话中", None)),
        true, // composition is open!
        t0,
    );
    // Bar is hidden while composition is open.
    assert!(ctrl.visible_view(true).is_none());
    assert!(ctrl.visible_view(false).is_some());

    // Finished text arrives while composing -> must WAIT, not commit yet!
    let actions = ctrl.on_rpc_result(
        VoiceRpcResult::View(view(1, VoicePhase::Hidden, "", Some("语音结果"))),
        true,
        t0 + Duration::from_secs(1),
    );
    assert!(!actions.iter().any(|a| matches!(
        a,
        VoiceClientAction::CommitText { .. } | VoiceClientAction::CommitOpenCompositionThenWrite { .. }
    )));

    // Still composing at 9 s -> still waits.
    let actions = ctrl.on_poll_tick(
        1,
        Some(0x10),
        Some(0x20),
        true,
        t0 + Duration::from_secs(10),
    );
    assert!(!actions.iter().any(|a| matches!(
        a,
        VoiceClientAction::CommitOpenCompositionThenWrite { .. }
    )));

    // Past 10 s while still composing -> commits open composition then writes voice text!
    let actions = ctrl.on_poll_tick(
        1,
        Some(0x10),
        Some(0x20),
        true,
        t0 + Duration::from_secs(1) + VOICE_COMMIT_TIMEOUT,
    );
    assert!(actions.contains(&VoiceClientAction::CommitOpenCompositionThenWrite {
        dictation_id: 1,
        text: "语音结果".into(),
    }));
}

#[test]
fn composition_ending_flushes_waiting_voice_text_immediately() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let _ = ctrl.on_toggle(1, Some(0x10), Some(0x20), false);
    let _ = ctrl.on_rpc_result(
        VoiceRpcResult::View(view(1, VoicePhase::Hidden, "", Some("等待写入"))),
        true,
        t0,
    );
    // Composition ends at +1 s -> commits immediately!
    let actions = ctrl.on_composition_ended(t0 + Duration::from_secs(1));
    assert!(actions.contains(&VoiceClientAction::CommitText {
        dictation_id: 1,
        text: "等待写入".into(),
    }));
}

#[test]
fn refused_commit_retries_until_10s_then_drops() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let _ = ctrl.on_toggle(1, Some(0x10), Some(0x20), false);
    let actions = ctrl.on_rpc_result(
        VoiceRpcResult::View(view(1, VoicePhase::Hidden, "", Some("重试文本"))),
        false,
        t0,
    );
    assert!(actions.contains(&VoiceClientAction::CommitText {
        dictation_id: 1,
        text: "重试文本".into(),
    }));

    // Refused at +1 s -> kept and retried on next tick.
    let refused = ctrl.on_commit_refused(1, t0 + Duration::from_secs(1));
    assert!(refused.is_empty());
    let retry = ctrl.on_poll_tick(1, Some(0x10), Some(0x20), false, t0 + Duration::from_secs(2));
    assert!(retry.contains(&VoiceClientAction::CommitText {
        dictation_id: 1,
        text: "重试文本".into(),
    }));

    // Refused at +10 s -> dropped and acked so it never loops forever.
    let dropped = ctrl.on_commit_refused(1, t0 + VOICE_COMMIT_TIMEOUT);
    assert!(dropped.contains(&VoiceClientAction::SendPoll { ack: 1 }));
    let later = ctrl.on_poll_tick(
        1,
        Some(0x10),
        Some(0x20),
        false,
        t0 + VOICE_COMMIT_TIMEOUT + Duration::from_secs(1),
    );
    assert!(!later.iter().any(|a| matches!(a, VoiceClientAction::CommitText { .. })));
}

#[test]
fn old_server_unsupported_disables_voice_silently_without_bar_or_error() {
    let mut ctrl = VoiceController::default();
    let t0 = Instant::now();
    let _ = ctrl.on_toggle(1, Some(0x10), Some(0x20), false);
    let actions = ctrl.on_rpc_result(VoiceRpcResult::Unsupported, false, t0);
    assert!(actions.contains(&VoiceClientAction::StopPollTimer));
    assert!(actions.contains(&VoiceClientAction::DisableVoiceForSession));
    assert!(ctrl.is_unsupported());
    assert!(ctrl.visible_view(false).is_none());
    // Next toggle does nothing (key goes to the program).
    assert!(ctrl.on_toggle(1, Some(0x10), Some(0x20), false).is_empty());
}
