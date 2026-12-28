use std::io::{self, BufReader, BufWriter, Write};
use std::path::Path;
use std::thread;
use std::time::{Duration, Instant};

use keytao_voice::protocol::FRAME_READY;
use keytao_voice::{
    ClientMessage, Dictation, ErrorCode, HelperMessage, HelperSpec, MAX_FRAME_LEN, Phase,
    read_client_frame, write_helper_frame,
};

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.get(1).map(String::as_str) == Some("--fake-helper") {
        let mode = args.get(2).map(String::as_str).unwrap_or("normal");
        fake_helper_main(mode);
        return;
    }

    let filter = args
        .iter()
        .skip(1)
        .find(|a| !a.starts_with('-'))
        .map(String::as_str);
    let tests: &[(&str, fn())] = &[
        ("normal_mic_and_push_audio", test_normal_mic_and_push_audio),
        ("helper_auto_converting_and_no_speech", test_helper_auto_converting_and_no_speech),
        ("cancel_at_each_phase", test_cancel_at_each_phase),
        ("toggle_while_converting", test_toggle_while_converting),
        ("error_codes_and_4s_auto_hide", test_error_codes_and_4s_auto_hide),
        ("helper_crashes_at_each_phase", test_helper_crashes_at_each_phase),
        ("helper_hangs_at_each_phase", test_helper_hangs_at_each_phase),
        ("broken_and_huge_frames", test_broken_and_huge_frames),
        ("old_id_ignored", test_old_id_ignored),
        ("leaves_while_idle", test_leaves_while_idle),
        ("toggle_50_times_quickly", test_toggle_50_times_quickly),
        ("no_thread_and_no_process_left_afterwards", test_no_thread_and_no_process_left),
        ("drop_returns_under_5ms_for_bad_helpers", test_drop_returns_under_5ms_for_bad_helpers),
        ("control_frames_kill_wedged_helper", test_control_frames_kill_wedged_helper),
        ("no_two_helpers_coexist_on_restart", test_no_two_helpers_coexist_on_restart),
        ("completed_text_survives_toggle_and_cleared_by_cancel", test_completed_text_survives_toggle_and_cleared_by_cancel),
        ("relative_helper_path_rejected", test_relative_helper_path_rejected),
    ];

    let mut ran = 0usize;
    for &(name, func) in tests {
        if let Some(f) = filter
            && !name.contains(f)
        {
            continue;
        }
        print!("test {name} ... ");
        let _ = io::stdout().flush();
        func();
        println!("ok");
        ran += 1;
    }
    println!("\ntest result: ok. {ran} passed; 0 failed");
}

fn fake_spec(mode: &str, mic: bool) -> HelperSpec {
    HelperSpec {
        program: std::env::current_exe().expect("current_exe"),
        args: vec!["--fake-helper".into(), mode.into()],
        mic,
    }
}

fn wait_until<F>(timeout: Duration, mut pred: F) -> bool
where
    F: FnMut() -> bool,
{
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if pred() {
            return true;
        }
        thread::sleep(Duration::from_millis(5));
    }
    pred()
}

#[cfg(unix)]
fn process_exists(pid: u32) -> bool {
    // SAFETY: kill(pid, 0) only probes process existence without sending a signal.
    let rc = unsafe { libc::kill(pid as libc::pid_t, 0) };
    if rc == 0 {
        return true;
    }
    std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
}

#[cfg(not(unix))]
fn process_exists(_pid: u32) -> bool {
    false
}

#[cfg(target_os = "macos")]
fn current_thread_count() -> Option<usize> {
    let out = std::process::Command::new("ps")
        .args(["-M", "-p", &std::process::id().to_string()])
        .output()
        .ok()?;
    let text = String::from_utf8_lossy(&out.stdout);
    Some(text.lines().count().saturating_sub(1))
}

#[cfg(not(target_os = "macos"))]
fn current_thread_count() -> Option<usize> {
    None
}

fn test_normal_mic_and_push_audio() {
    let model = Path::new("/fake/model.gguf");

    // 1. Mic mode: toggle -> ready -> update -> toggle -> converting -> done; take_text once.
    let mut d = Dictation::new(fake_spec("normal", true));
    assert_eq!(d.view().phase, Phase::Hidden);
    assert!(!d.is_active());

    let t0 = Instant::now();
    d.toggle(Some(model));
    assert!(t0.elapsed() < Duration::from_millis(50), "toggle must not block");
    assert!(d.is_active());

    assert!(wait_until(Duration::from_secs(2), || {
        let v = d.view();
        v.phase == Phase::Listening && v.text == "你好世界"
    }));
    let v_listen = d.view();
    assert_eq!(v_listen.dictation, 1);
    assert!((v_listen.level - 0.5).abs() < 1e-5);
    let pid1 = d.helper_pid().expect("helper pid");

    // Push audio in mic:true mode is a no-op.
    d.push_audio(&[100, 200, 300]);

    // Toggle finishes -> Converting -> Done.
    let ep_before_finish = v_listen.epoch;
    d.toggle(Some(model));
    assert!(d.view().epoch > ep_before_finish);
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Hidden && !d.is_active()
    }));
    assert_eq!(d.take_text().as_deref(), Some("你好世界。"));
    assert_eq!(d.take_text(), None, "take_text must hand out text exactly once");

    // 2. Second dictation reuses the same helper process.
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Listening && d.view().dictation == 2
    }));
    assert_eq!(d.helper_pid(), Some(pid1), "alive helper must be reused");
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Hidden && !d.is_active()
    }));
    assert_eq!(d.take_text().as_deref(), Some("你好世界。"));
    assert_eq!(d.take_text(), None);
    drop(d);
    assert!(wait_until(Duration::from_secs(2), || !process_exists(pid1)));

    // 3. push_audio mode (mic: false): helper counts received samples and returns count.
    let mut d2 = Dictation::new(fake_spec("echo_audio_count", false));
    d2.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d2.view().phase == Phase::Listening
    }));
    d2.push_audio(&[10, -20, 30, -40]);
    d2.push_audio(&vec![42i16; 1000]);
    d2.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d2.view().phase == Phase::Hidden && !d2.is_active()
    }));
    assert_eq!(d2.take_text().as_deref(), Some("samples:1004"));
    assert_eq!(d2.take_text(), None);
}

fn test_helper_auto_converting_and_no_speech() {
    let model = Path::new("/fake/model.gguf");

    // Helper triggers 2 s silence converting -> done by itself.
    let mut d = Dictation::new(fake_spec("auto_pause", true));
    d.toggle(Some(model));
    let mut saw_converting = false;
    assert!(wait_until(Duration::from_secs(2), || {
        let v = d.view();
        if v.phase == Phase::Converting {
            saw_converting = true;
        }
        v.phase == Phase::Hidden && !d.is_active()
    }));
    assert!(saw_converting, "expected Converting phase before Done");
    assert_eq!(d.take_text().as_deref(), Some("自动结束"));
    assert_eq!(d.take_text(), None);

    // Helper triggers 6 s no-speech -> done with empty text directly from Listening.
    let mut d2 = Dictation::new(fake_spec("no_speech", true));
    d2.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d2.view().phase == Phase::Hidden && !d2.is_active()
    }));
    assert_eq!(d2.take_text(), None);
}

fn test_cancel_at_each_phase() {
    let model = Path::new("/fake/model.gguf");

    // Cancel during Starting.
    let mut d = Dictation::new(fake_spec("slow_ready", true));
    d.toggle(Some(model));
    assert!(d.is_active());
    d.cancel();
    assert_eq!(d.view().phase, Phase::Hidden);
    assert!(!d.is_active());
    assert_eq!(d.take_text(), None);

    // Cancel during Listening; helper stays alive and serves next dictation.
    let mut d2 = Dictation::new(fake_spec("normal", true));
    d2.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d2.view().phase == Phase::Listening
    }));
    let pid = d2.helper_pid().unwrap();
    d2.cancel();
    assert_eq!(d2.view().phase, Phase::Hidden);
    assert!(!d2.is_active());
    assert_eq!(d2.take_text(), None);

    // Reuse after cancel.
    d2.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d2.view().phase == Phase::Listening && d2.view().dictation == 2
    }));
    assert_eq!(d2.helper_pid(), Some(pid));

    // Cancel during Converting (slow_done): late done must be discarded.
    let mut d3 = Dictation::new(fake_spec("slow_done", true));
    d3.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d3.view().phase == Phase::Listening
    }));
    d3.toggle(Some(model));
    assert_eq!(d3.view().phase, Phase::Converting);
    d3.cancel();
    assert_eq!(d3.view().phase, Phase::Hidden);
    thread::sleep(Duration::from_millis(120));
    assert_eq!(d3.view().phase, Phase::Hidden);
    assert_eq!(d3.take_text(), None);
}

fn test_toggle_while_converting() {
    let model = Path::new("/fake/model.gguf");
    let mut d = Dictation::new(fake_spec("slow_done", true));
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Listening
    }));
    d.toggle(Some(model));
    let v_conv = d.view();
    assert_eq!(v_conv.phase, Phase::Converting);

    // Toggle during Converting must be a complete no-op.
    d.toggle(Some(model));
    d.toggle(Some(model));
    let v_after = d.view();
    assert_eq!(v_after.phase, Phase::Converting);
    assert_eq!(v_after.epoch, v_conv.epoch);
    assert_eq!(v_after.dictation, v_conv.dictation);

    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Hidden && !d.is_active()
    }));
    assert_eq!(d.take_text().as_deref(), Some("slow done"));
    assert_eq!(d.take_text(), None);
}

fn test_error_codes_and_4s_auto_hide() {
    // 1. None model -> immediate NoModel without spawning helper.
    let mut d = Dictation::new(fake_spec("normal", true));
    let t0 = Instant::now();
    d.toggle_at(t0, None);
    assert_eq!(d.view_at(t0).phase, Phase::NoModel);
    assert_eq!(d.helper_pid(), None);
    assert_eq!(d.view_at(t0 + Duration::from_secs(3)).phase, Phase::NoModel);
    assert_eq!(d.view_at(t0 + Duration::from_secs(4)).phase, Phase::Hidden);

    // dismiss_error hides immediately.
    d.toggle_at(t0 + Duration::from_secs(5), None);
    assert_eq!(d.view_at(t0 + Duration::from_secs(5)).phase, Phase::NoModel);
    d.dismiss_error();
    assert_eq!(d.view_at(t0 + Duration::from_secs(5)).phase, Phase::Hidden);

    // 2. Helper error codes map accurately and auto-hide after 4 s.
    let cases = [
        ("err_no_model", Phase::NoModel),
        ("err_no_microphone", Phase::NoMicrophone),
        ("err_no_permission", Phase::NoPermission),
        ("err_failed", Phase::Failed),
    ];
    let model = Path::new("/fake/model.gguf");
    for (mode, expected) in cases {
        let mut dh = Dictation::new(fake_spec(mode, true));
        dh.toggle(Some(model));
        assert!(
            wait_until(Duration::from_secs(2), || dh.view().phase == expected),
            "mode {mode} expected {expected:?}, got {:?}",
            dh.view().phase
        );
        let later = Instant::now() + Duration::from_secs(4) + Duration::from_millis(50);
        assert_eq!(dh.view_at(later).phase, Phase::Hidden);
    }
}

fn test_helper_crashes_at_each_phase() {
    let model = Path::new("/fake/model.gguf");

    // Missing executable -> Failed.
    let mut missing = Dictation::new(HelperSpec {
        program: "/nonexistent/keytao-voice-does-not-exist".into(),
        args: vec![],
        mic: true,
    });
    missing.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        missing.view().phase == Phase::Failed
    }));

    // Crash during Starting.
    let mut d1 = Dictation::new(fake_spec("crash_starting", true));
    d1.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d1.view().phase == Phase::Failed
    }));

    // Crash during Listening.
    let mut d2 = Dictation::new(fake_spec("crash_listening", true));
    d2.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d2.view().phase == Phase::Failed
    }));

    // Crash during Converting.
    let mut d3 = Dictation::new(fake_spec("crash_converting", true));
    d3.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d3.view().phase == Phase::Listening
    }));
    d3.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d3.view().phase == Phase::Failed
    }));
}

fn test_helper_hangs_at_each_phase() {
    let model = Path::new("/fake/model.gguf");

    // 1. Hang during Starting (10 s timeout).
    let mut d1 = Dictation::new(fake_spec("hang_starting", true));
    d1.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || d1.helper_pid().is_some()));
    let pid1 = d1.helper_pid().unwrap();
    let v = d1.view_at(Instant::now() + Duration::from_secs(11));
    assert_eq!(v.phase, Phase::Failed);
    assert!(wait_until(Duration::from_secs(2), || !process_exists(pid1)));

    // 2. Hang during Listening (5 s frame timeout).
    let mut d2 = Dictation::new(fake_spec("hang_listening", true));
    d2.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d2.view().phase == Phase::Listening
    }));
    let pid2 = d2.helper_pid().unwrap();
    let v2 = d2.view_at(Instant::now() + Duration::from_secs(6));
    assert_eq!(v2.phase, Phase::Failed);
    assert!(wait_until(Duration::from_secs(2), || !process_exists(pid2)));

    // 3. Hang during Converting (15 s timeout).
    let mut d3 = Dictation::new(fake_spec("hang_converting", true));
    d3.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d3.view().phase == Phase::Listening
    }));
    let pid3 = d3.helper_pid().unwrap();
    d3.toggle(Some(model));
    assert_eq!(d3.view().phase, Phase::Converting);
    let v3 = d3.view_at(Instant::now() + Duration::from_secs(16));
    assert_eq!(v3.phase, Phase::Failed);
    assert!(wait_until(Duration::from_secs(2), || !process_exists(pid3)));
}

fn test_broken_and_huge_frames() {
    let model = Path::new("/fake/model.gguf");
    for mode in ["bad_type", "bad_json", "huge_frame", "truncated_frame"] {
        let mut d = Dictation::new(fake_spec(mode, true));
        d.toggle(Some(model));
        assert!(
            wait_until(Duration::from_secs(2), || d.view().phase == Phase::Failed),
            "mode {mode} should fail"
        );
        if let Some(pid) = d.helper_pid() {
            assert!(wait_until(Duration::from_secs(2), || !process_exists(pid)));
        }
    }
}

fn test_old_id_ignored() {
    let model = Path::new("/fake/model.gguf");
    let mut d = Dictation::new(fake_spec("stale_id", true));

    // Dictation 1 finishes normally.
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Listening
    }));
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Hidden && !d.is_active()
    }));
    assert_eq!(d.take_text().as_deref(), Some("real-1"));

    // Dictation 2: helper sends stale frames with id=1 (Update, Error, Done) before real id=2.
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Listening && d.view().text == "fresh-2"
    }));
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Hidden && !d.is_active()
    }));
    assert_eq!(d.take_text().as_deref(), Some("real-2"));
}

fn test_leaves_while_idle() {
    let model = Path::new("/fake/model.gguf");
    let mut d = Dictation::new(fake_spec("exit_after_one", true));

    // First dictation completes; helper immediately exits while idle (simulating 60 s idle).
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Listening
    }));
    let pid1 = d.helper_pid().unwrap();
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Hidden && !d.is_active()
    }));
    assert_eq!(d.take_text().as_deref(), Some("first"));

    // Wait for helper 1 to exit cleanly while idle.
    assert!(wait_until(Duration::from_secs(2), || !process_exists(pid1)));
    assert_eq!(d.view().phase, Phase::Hidden, "idle exit must show no error");

    // Second dictation starts a fresh helper cleanly without any error shown.
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Listening
    }));
    let pid2 = d.helper_pid().unwrap();
    assert_ne!(pid1, pid2);
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Hidden && !d.is_active()
    }));
    assert_eq!(d.take_text().as_deref(), Some("first"));
}

fn test_toggle_50_times_quickly() {
    let model = Path::new("/fake/model.gguf");
    let mut d = Dictation::new(fake_spec("normal", true));
    let start = Instant::now();
    for _ in 0..50 {
        let t = Instant::now();
        d.toggle(Some(model));
        assert!(
            t.elapsed() < Duration::from_millis(20),
            "toggle blocked for {:?}",
            t.elapsed()
        );
    }
    assert!(
        start.elapsed() < Duration::from_millis(250),
        "50 toggles took {:?}",
        start.elapsed()
    );
    d.cancel();
    assert_eq!(d.view().phase, Phase::Hidden);

    // Must still work cleanly afterwards.
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Listening
    }));
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Hidden && !d.is_active()
    }));
    assert_eq!(d.take_text().as_deref(), Some("你好世界。"));
}

fn test_no_thread_and_no_process_left() {
    let baseline_threads = current_thread_count();
    let model = Path::new("/fake/model.gguf");
    let mut pids = Vec::new();

    {
        let mut d1 = Dictation::new(fake_spec("normal", true));
        d1.toggle(Some(model));
        assert!(wait_until(Duration::from_secs(2), || {
            d1.view().phase == Phase::Listening
        }));
        pids.push(d1.helper_pid().unwrap());

        let mut d2 = Dictation::new(fake_spec("hang_listening", true));
        d2.toggle(Some(model));
        assert!(wait_until(Duration::from_secs(2), || {
            d2.view().phase == Phase::Listening
        }));
        pids.push(d2.helper_pid().unwrap());
    }

    for pid in pids {
        assert!(
            wait_until(Duration::from_secs(2), || !process_exists(pid)),
            "helper pid {pid} still exists or is a zombie"
        );
    }

    if let Some(base) = baseline_threads {
        assert!(
            wait_until(Duration::from_secs(2), || {
                current_thread_count().unwrap_or(base) <= base
            }),
            "threads leaked: baseline={base}, now={:?}",
            current_thread_count()
        );
    }
}

fn test_drop_returns_under_5ms_for_bad_helpers() {
    let model = Path::new("/fake/model.gguf");
    for mode in ["hang_starting", "hang_listening", "hang_converting", "flood_stdout"] {
        let mut d = Dictation::new(fake_spec(mode, true));
        d.toggle(Some(model));
        assert!(wait_until(Duration::from_secs(2), || d.helper_pid().is_some()));
        if mode == "hang_listening" || mode == "hang_converting" {
            assert!(wait_until(Duration::from_secs(2), || {
                d.view().phase == Phase::Listening
            }));
        }
        if mode == "hang_converting" {
            d.toggle(Some(model));
            assert_eq!(d.view().phase, Phase::Converting);
        }
        let pid = d.helper_pid().unwrap();
        let t0 = Instant::now();
        drop(d);
        let elapsed = t0.elapsed();
        assert!(
            elapsed < Duration::from_millis(5),
            "Dictation::drop blocked for {elapsed:?} in mode {mode}"
        );
        assert!(
            wait_until(Duration::from_secs(2), || !process_exists(pid)),
            "helper pid {pid} survived drop in mode {mode}"
        );
    }
}

fn test_control_frames_kill_wedged_helper() {
    let model = Path::new("/fake/model.gguf");
    let chunk = vec![7i16; 16_000]; // 32 KiB per audio frame

    // 1. Cancel when writer_tx (cap 64) is full must kill the wedged helper.
    let mut d_cancel = Dictation::new(fake_spec("wedged_stdin", false));
    d_cancel.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d_cancel.view().phase == Phase::Listening
    }));
    let pid_c = d_cancel.helper_pid().unwrap();
    // Fill kernel pipe + block writer_loop in write_all, then fill 32 audio slots of writer_tx.
    for _ in 0..40 {
        d_cancel.push_audio(&chunk);
    }
    thread::sleep(Duration::from_millis(60));
    // Fill remaining 32 control slots with 16 cancel+toggle pairs (ending on Start 17 in slot 64).
    for _ in 0..16 {
        d_cancel.cancel();
        d_cancel.toggle(Some(model));
        thread::sleep(Duration::from_millis(2));
    }
    thread::sleep(Duration::from_millis(20));
    assert_eq!(d_cancel.helper_pid(), Some(pid_c), "same wedged child should still be active");
    // Final cancel overflows slot 65 -> must kill the wedged helper.
    d_cancel.cancel();
    assert_eq!(d_cancel.view().phase, Phase::Hidden);
    assert!(
        wait_until(Duration::from_secs(2), || !process_exists(pid_c)),
        "wedged helper pid {pid_c} stayed alive after Cancel overflow"
    );

    // 2. Finish when writer_tx (cap 64) is full must kill helper and transition to Phase::Failed.
    let mut d_fin = Dictation::new(fake_spec("wedged_stdin_multi_ready", false));
    d_fin.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d_fin.view().phase == Phase::Listening
    }));
    let pid_f = d_fin.helper_pid().unwrap();
    for _ in 0..40 {
        d_fin.push_audio(&chunk);
    }
    thread::sleep(Duration::from_millis(60));
    for _ in 0..16 {
        d_fin.cancel();
        d_fin.toggle(Some(model));
        thread::sleep(Duration::from_millis(2));
    }
    // Fake helper emits Ready for id=17 without reading stdin; wait for Listening.
    assert!(wait_until(Duration::from_secs(2), || {
        d_fin.view().phase == Phase::Listening
    }));
    assert_eq!(d_fin.helper_pid(), Some(pid_f), "same wedged child should still be active");
    // Press toggle (Finish) while writer_tx is full -> child killed -> Phase::Failed.
    d_fin.toggle(Some(model));
    assert!(
        wait_until(Duration::from_secs(2), || d_fin.view().phase == Phase::Failed),
        "Finish on full writer queue must enter Phase::Failed, got {:?}",
        d_fin.view().phase
    );
    assert!(
        wait_until(Duration::from_secs(2), || !process_exists(pid_f)),
        "wedged helper pid {pid_f} stayed alive after Finish overflow"
    );
}

fn test_no_two_helpers_coexist_on_restart() {
    let model = Path::new("/fake/model.gguf");
    let mut d = Dictation::new(fake_spec("hang_listening", true));
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Listening
    }));
    let pid1 = d.helper_pid().unwrap();

    // Trigger listening timeout -> Failed + KillChild, immediately toggle to start helper 2.
    let t_expired = Instant::now() + Duration::from_secs(6);
    assert_eq!(d.view_at(t_expired).phase, Phase::Failed);
    d.toggle_at(t_expired, Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.helper_pid().is_some_and(|p| p != pid1)
    }));
    // Old helper MUST already be dead and reaped the instant the new helper PID appears.
    assert!(
        !process_exists(pid1),
        "old helper pid {pid1} still existed when new helper {:?} started",
        d.helper_pid()
    );
}

fn test_completed_text_survives_toggle_and_cleared_by_cancel() {
    let model = Path::new("/fake/model.gguf");
    let mut d = Dictation::new(fake_spec("numbered_done", true));

    // Dictation 1 finishes with "text-1"; do NOT call take_text() yet.
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Listening
    }));
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Hidden && !d.is_active()
    }));

    // Start dictation 2 BEFORE calling take_text() -> "text-1" must NOT be wiped!
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Listening && d.view().dictation == 2
    }));
    // Finish dictation 2 with "text-2".
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Hidden && !d.is_active()
    }));

    // Texts come out in FIFO order.
    assert_eq!(d.take_text().as_deref(), Some("text-1"));
    assert_eq!(d.take_text().as_deref(), Some("text-2"));
    assert_eq!(d.take_text(), None);

    // Dictation 3 finishes with "text-3", then cancel() throws away untaken text.
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Listening
    }));
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Hidden && !d.is_active()
    }));
    d.cancel();
    assert_eq!(d.take_text(), None, "cancel must discard untaken text");
}

fn test_relative_helper_path_rejected() {
    let model = Path::new("/fake/model.gguf");
    let marker = std::env::temp_dir().join(format!(
        "keytao-voice-rel-marker-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_file(&marker);
    let mut d = Dictation::new(HelperSpec {
        program: "sh".into(),
        args: vec![
            "-c".into(),
            format!("touch '{}'", marker.display()),
        ],
        mic: true,
    });
    d.toggle(Some(model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Failed
    }));
    thread::sleep(Duration::from_millis(50));
    assert!(
        !marker.exists(),
        "relative helper program 'sh' must never be executed"
    );
    let _ = std::fs::remove_file(&marker);
}

// ── Fake helper implementation ────────────────────────────────────────────────

fn fake_helper_main(mode: &str) {
    let stdin = io::stdin();
    let mut reader = BufReader::new(stdin.lock());
    let mut out = BufWriter::new(io::stdout());
    let mut audio_samples: usize = 0;

    while let Ok(Some(msg)) = read_client_frame(&mut reader) {
        match msg {
            ClientMessage::Start { id, .. } => {
                audio_samples = 0;
                match mode {
                    "normal" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                        let _ = write_helper_frame(
                            &mut out,
                            &HelperMessage::Update {
                                id,
                                fixed: "你好".into(),
                                open: "世界".into(),
                                level: 0.5,
                                heard: true,
                            },
                        );
                    }
                    "echo_audio_count" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                    }
                    "auto_pause" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                        let _ = write_helper_frame(
                            &mut out,
                            &HelperMessage::Update {
                                id,
                                fixed: "自动".into(),
                                open: "结束".into(),
                                level: 0.3,
                                heard: true,
                            },
                        );
                        thread::sleep(Duration::from_millis(30));
                        let _ = write_helper_frame(
                            &mut out,
                            &HelperMessage::Converting {
                                id,
                                text: "自动结束".into(),
                            },
                        );
                        thread::sleep(Duration::from_millis(30));
                        let _ = write_helper_frame(
                            &mut out,
                            &HelperMessage::Done {
                                id,
                                text: "自动结束".into(),
                            },
                        );
                    }
                    "no_speech" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                        thread::sleep(Duration::from_millis(20));
                        let _ = write_helper_frame(
                            &mut out,
                            &HelperMessage::Done {
                                id,
                                text: String::new(),
                            },
                        );
                    }
                    "slow_ready" => {
                        thread::sleep(Duration::from_millis(300));
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                    }
                    "slow_done" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                    }
                    "err_no_model" => {
                        let _ = write_helper_frame(
                            &mut out,
                            &HelperMessage::Error {
                                id,
                                code: ErrorCode::NoModel,
                            },
                        );
                    }
                    "err_no_microphone" => {
                        let _ = write_helper_frame(
                            &mut out,
                            &HelperMessage::Error {
                                id,
                                code: ErrorCode::NoMicrophone,
                            },
                        );
                    }
                    "err_no_permission" => {
                        let _ = write_helper_frame(
                            &mut out,
                            &HelperMessage::Error {
                                id,
                                code: ErrorCode::NoPermission,
                            },
                        );
                    }
                    "err_failed" => {
                        let _ = write_helper_frame(
                            &mut out,
                            &HelperMessage::Error {
                                id,
                                code: ErrorCode::Failed,
                            },
                        );
                    }
                    "crash_starting" => std::process::exit(1),
                    "crash_listening" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                        std::process::exit(1);
                    }
                    "crash_converting" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                    }
                    "hang_starting" => loop {
                        thread::sleep(Duration::from_secs(60));
                    },
                    "hang_listening" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                        loop {
                            thread::sleep(Duration::from_secs(60));
                        }
                    }
                    "hang_converting" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                    }
                    "bad_type" => {
                        let _ = out.write_all(&[0x99, 2, 0, 0, 0, b'{', b'}']);
                        let _ = out.flush();
                        thread::sleep(Duration::from_secs(5));
                    }
                    "bad_json" => {
                        let _ = out.write_all(&[FRAME_READY, 4, 0, 0, 0, b'{', b'b', b'a', b'd']);
                        let _ = out.flush();
                        thread::sleep(Duration::from_secs(5));
                    }
                    "huge_frame" => {
                        let len = (MAX_FRAME_LEN as u32) + 1;
                        let mut hdr = [0u8; 5];
                        hdr[0] = FRAME_READY;
                        hdr[1..5].copy_from_slice(&len.to_le_bytes());
                        let _ = out.write_all(&hdr);
                        let _ = out.flush();
                        thread::sleep(Duration::from_secs(5));
                    }
                    "truncated_frame" => {
                        let _ = out.write_all(&[FRAME_READY, 10, 0, 0, 0, b'{', b'}']);
                        let _ = out.flush();
                        return;
                    }
                    "stale_id" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                        if id > 1 {
                            let stale = id - 1;
                            let _ = write_helper_frame(
                                &mut out,
                                &HelperMessage::Update {
                                    id: stale,
                                    fixed: "STALE".into(),
                                    open: "".into(),
                                    level: 0.9,
                                    heard: true,
                                },
                            );
                            let _ = write_helper_frame(
                                &mut out,
                                &HelperMessage::Error {
                                    id: stale,
                                    code: ErrorCode::Failed,
                                },
                            );
                            let _ = write_helper_frame(
                                &mut out,
                                &HelperMessage::Done {
                                    id: stale,
                                    text: "STALE".into(),
                                },
                            );
                            let _ = write_helper_frame(
                                &mut out,
                                &HelperMessage::Update {
                                    id,
                                    fixed: "fresh-2".into(),
                                    open: "".into(),
                                    level: 0.4,
                                    heard: true,
                                },
                            );
                        }
                    }
                    "exit_after_one" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                    }
                    "flood_stdout" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                        loop {
                            let _ = write_helper_frame(
                                &mut out,
                                &HelperMessage::Update {
                                    id,
                                    fixed: "x".repeat(4096),
                                    open: String::new(),
                                    level: 0.5,
                                    heard: true,
                                },
                            );
                        }
                    }
                    "wedged_stdin" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                        // Stop reading stdin completely so the kernel pipe + writer_tx fill up.
                        loop {
                            thread::sleep(Duration::from_secs(60));
                        }
                    }
                    "wedged_stdin_multi_ready" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                        // Stop reading stdin, wait briefly for client to queue 16 toggle cycles,
                        // then emit Ready for id+16 so the client enters Listening while writer_tx is full.
                        thread::sleep(Duration::from_millis(220));
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id: id + 16 });
                        loop {
                            thread::sleep(Duration::from_secs(60));
                        }
                    }
                    "numbered_done" => {
                        let _ = write_helper_frame(&mut out, &HelperMessage::Ready { id });
                    }
                    _ => {}
                }
            }
            ClientMessage::Audio(samples) => {
                audio_samples += samples.len();
            }
            ClientMessage::Finish { id } => match mode {
                "normal" => {
                    let _ = write_helper_frame(
                        &mut out,
                        &HelperMessage::Converting {
                            id,
                            text: "你好世界".into(),
                        },
                    );
                    let _ = write_helper_frame(
                        &mut out,
                        &HelperMessage::Done {
                            id,
                            text: "你好世界。".into(),
                        },
                    );
                }
                "echo_audio_count" => {
                    let _ = write_helper_frame(
                        &mut out,
                        &HelperMessage::Done {
                            id,
                            text: format!("samples:{audio_samples}"),
                        },
                    );
                }
                "slow_done" => {
                    thread::sleep(Duration::from_millis(80));
                    let _ = write_helper_frame(
                        &mut out,
                        &HelperMessage::Done {
                            id,
                            text: "slow done".into(),
                        },
                    );
                }
                "crash_converting" => {
                    let _ = write_helper_frame(
                        &mut out,
                        &HelperMessage::Converting {
                            id,
                            text: "".into(),
                        },
                    );
                    std::process::exit(1);
                }
                "hang_converting" => {
                    let _ = write_helper_frame(
                        &mut out,
                        &HelperMessage::Converting {
                            id,
                            text: "".into(),
                        },
                    );
                    loop {
                        thread::sleep(Duration::from_secs(60));
                    }
                }
                "stale_id" => {
                    if id > 1 {
                        let _ = write_helper_frame(
                            &mut out,
                            &HelperMessage::Done {
                                id: id - 1,
                                text: "STALE-DONE".into(),
                            },
                        );
                    }
                    let _ = write_helper_frame(
                        &mut out,
                        &HelperMessage::Done {
                            id,
                            text: format!("real-{id}"),
                        },
                    );
                }
                "exit_after_one" => {
                    let _ = write_helper_frame(
                        &mut out,
                        &HelperMessage::Done {
                            id,
                            text: "first".into(),
                        },
                    );
                    return;
                }
                "numbered_done" => {
                    let _ = write_helper_frame(
                        &mut out,
                        &HelperMessage::Done {
                            id,
                            text: format!("text-{id}"),
                        },
                    );
                }
                _ => {}
            },
            ClientMessage::Cancel { .. } => {}
        }
    }
}
