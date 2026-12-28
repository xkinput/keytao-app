use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use keytao_voice::protocol::FRAME_START;
use keytao_voice::{Dictation, HelperSpec, MAX_FRAME_LEN, Phase};

fn helper_bin() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_keytao-voice"))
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
        thread::sleep(Duration::from_millis(10));
    }
    pred()
}

#[cfg(unix)]
fn process_exists(pid: u32) -> bool {
    let out = Command::new("ps")
        .args(["-p", &pid.to_string(), "-o", "pid="])
        .output();
    match out {
        Ok(o) => !String::from_utf8_lossy(&o.stdout).trim().is_empty(),
        Err(_) => false,
    }
}

#[cfg(unix)]
fn process_rss_kb(pid: u32) -> Option<u64> {
    let out = Command::new("ps")
        .args(["-p", &pid.to_string(), "-o", "rss="])
        .output()
        .ok()?;
    String::from_utf8_lossy(&out.stdout).trim().parse::<u64>().ok()
}

fn read_wav_pcm16(path: &Path) -> Vec<i16> {
    let bytes = fs::read(path).expect("read wav");
    assert!(bytes.len() > 44 && &bytes[0..4] == b"RIFF");
    let mut pos = 12usize;
    while pos + 8 <= bytes.len() {
        let tag = &bytes[pos..pos + 4];
        let size = u32::from_le_bytes(bytes[pos + 4..pos + 8].try_into().unwrap()) as usize;
        pos += 8;
        if tag == b"data" {
            let end = (pos + size).min(bytes.len());
            return bytes[pos..end]
                .as_chunks::<2>()
                .0
                .iter()
                .map(|&c| i16::from_le_bytes(c))
                .collect();
        }
        pos = pos.saturating_add(size + (size & 1));
    }
    panic!("wav missing data chunk");
}

#[test]
fn wav_flag_rejected_without_test_env() {
    let status = Command::new(helper_bin())
        .args(["--wav", "/tmp/does-not-matter.wav"])
        .env_remove("KEYTAO_VOICE_TEST")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .expect("spawn helper");
    assert!(!status.success(), "--wav must be rejected without KEYTAO_VOICE_TEST=1");
}

#[test]
fn helper_rejects_missing_and_corrupt_model_with_no_model() {
    let mut d = Dictation::new(HelperSpec {
        program: helper_bin(),
        args: vec![],
        mic: false,
    });
    d.toggle(Some(Path::new("/nonexistent/sensevoice-missing.gguf")));
    assert!(wait_until(Duration::from_secs(3), || {
        d.view().phase == Phase::NoModel
    }));

    // Corrupt model file.
    let tmp = std::env::temp_dir().join(format!("keytao-voice-bad-{}.gguf", std::process::id()));
    fs::write(&tmp, b"not a gguf file").unwrap();
    d.toggle(Some(&tmp));
    assert!(wait_until(Duration::from_secs(3), || {
        d.view().phase == Phase::NoModel
    }));
    let _ = fs::remove_file(&tmp);
}

#[test]
fn helper_exits_on_huge_client_frame_and_stdin_eof() {
    // 1. Huge client frame -> helper exits immediately.
    let mut child = Command::new(helper_bin())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn helper");
    {
        let mut stdin = child.stdin.take().unwrap();
        let bad_len = (MAX_FRAME_LEN as u32) + 1;
        let mut hdr = [0u8; 5];
        hdr[0] = FRAME_START;
        hdr[1..5].copy_from_slice(&bad_len.to_le_bytes());
        let _ = stdin.write_all(&hdr);
        let _ = stdin.flush();
        // Keep stdin open briefly to confirm exit is due to frame limit, not EOF.
        assert!(wait_until(Duration::from_secs(3), || {
            matches!(child.try_wait(), Ok(Some(_)))
        }));
    }
    let _ = child.wait();

    // 2. Clean stdin EOF -> helper exits cleanly.
    let mut child2 = Command::new(helper_bin())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn helper");
    drop(child2.stdin.take());
    assert!(wait_until(Duration::from_secs(3), || {
        matches!(child2.try_wait(), Ok(Some(_)))
    }));
    let status = child2.wait().unwrap();
    assert!(status.success());
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL and sample zh.wav"]
fn real_model_zh_wav_and_push_audio_proof() {
    let model = PathBuf::from(
        std::env::var("KEYTAO_SPEECH_MODEL").expect("set KEYTAO_SPEECH_MODEL"),
    );
    let wav = model.parent().unwrap().join("zh.wav");
    assert!(wav.exists(), "missing {}", wav.display());

    // Ensure KEYTAO_VOICE_TEST=1 is set for the child `--wav` run.
    assert_eq!(
        std::env::var("KEYTAO_VOICE_TEST").as_deref(),
        Ok("1"),
        "set KEYTAO_VOICE_TEST=1 when running this proof test"
    );

    // 1. Real-time `--wav` path (tests mic-before-model, live updates, 2 s auto-pause -> converting -> done).
    let mut d_wav = Dictation::new(HelperSpec {
        program: helper_bin(),
        args: vec!["--wav".into(), wav.to_string_lossy().into_owned()],
        mic: true,
    });
    let t_toggle = Instant::now();
    d_wav.toggle(Some(&model));

    assert!(wait_until(Duration::from_secs(10), || {
        d_wav.view().phase == Phase::Listening
    }));
    let ready_ms = t_toggle.elapsed().as_millis();
    let wav_pid = d_wav.helper_pid().unwrap();

    let mut first_text_ms: Option<u128> = None;
    let mut converting_at: Option<Instant> = None;
    let mut peak_listening_rss_kb: u64 = 0;

    assert!(wait_until(Duration::from_secs(25), || {
        let v = d_wav.view();
        if v.phase == Phase::Listening {
            if first_text_ms.is_none() && !v.text.is_empty() {
                first_text_ms = Some(t_toggle.elapsed().as_millis());
            }
            #[cfg(unix)]
            if let Some(rss) = process_rss_kb(wav_pid) {
                peak_listening_rss_kb = peak_listening_rss_kb.max(rss);
            }
        }
        if v.phase == Phase::Converting && converting_at.is_none() {
            converting_at = Some(Instant::now());
        }
        v.phase == Phase::Hidden && !d_wav.is_active()
    }));
    let end_to_done_ms = converting_at
        .map(|t| t.elapsed().as_millis())
        .unwrap_or(0);
    let text_wav = d_wav.take_text().expect("expected recognized text from --wav");
    assert_eq!(d_wav.take_text(), None);
    assert!(!text_wav.is_empty());

    #[cfg(unix)]
    let idle_rss_kb = process_rss_kb(wav_pid).unwrap_or(0);
    #[cfg(unix)]
    let client_rss_kb = process_rss_kb(std::process::id()).unwrap_or(0);
    #[cfg(not(unix))]
    let (idle_rss_kb, client_rss_kb) = (0u64, 0u64);

    println!(
        "[PROOF --wav] ready={}ms first_text={:?}ms end_to_done={}ms text={:?} helper_listen_rss={}KB helper_idle_rss={}KB client_rss={}KB",
        ready_ms, first_text_ms, end_to_done_ms, text_wav, peak_listening_rss_kb, idle_rss_kb, client_rss_kb
    );
    drop(d_wav);

    // 2. Real-time `push_audio` path (`mic: false`, macOS flow).
    let pcm = read_wav_pcm16(&wav);
    let mut d_push = Dictation::new(HelperSpec {
        program: helper_bin(),
        args: vec![],
        mic: false,
    });
    let t_toggle2 = Instant::now();
    d_push.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(10), || {
        d_push.view().phase == Phase::Listening
    }));
    let ready2_ms = t_toggle2.elapsed().as_millis();

    let mut first_text2_ms: Option<u128> = None;
    let stream_start = Instant::now();
    for (idx, chunk) in pcm.chunks(320).enumerate() {
        d_push.push_audio(chunk);
        let v = d_push.view();
        if first_text2_ms.is_none() && !v.text.is_empty() {
            first_text2_ms = Some(t_toggle2.elapsed().as_millis());
        }
        let target = stream_start + Duration::from_millis((idx as u64 + 1) * 20);
        if let Some(rem) = target.checked_duration_since(Instant::now()) {
            thread::sleep(rem);
        }
    }

    // End by toggle (user presses shortcut again).
    let t_end = Instant::now();
    d_push.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(15), || {
        d_push.view().phase == Phase::Hidden && !d_push.is_active()
    }));
    let end_to_done2_ms = t_end.elapsed().as_millis();
    let text_push = d_push.take_text().expect("expected recognized text from push_audio");
    assert_eq!(d_push.take_text(), None);
    assert!(!text_push.is_empty());

    println!(
        "[PROOF push_audio] ready={}ms first_text={:?}ms end_to_done={}ms text={:?}",
        ready2_ms, first_text2_ms, end_to_done2_ms, text_push
    );

    // 3. Verify 60 s idle exit on real helper and clean restart with no error.
    let pid_before_idle = d_push.helper_pid().expect("helper alive while idle");
    #[cfg(unix)]
    {
        let rss_idle = process_rss_kb(pid_before_idle).unwrap_or(0);
        println!("[PROOF idle] waiting 60s for pid={pid_before_idle} (rss={rss_idle}KB) to exit...");
        assert!(
            wait_until(Duration::from_secs(66), || !process_exists(pid_before_idle)),
            "helper pid {pid_before_idle} did not exit after 60 s idle"
        );
        println!("[PROOF idle] pid={pid_before_idle} exited cleanly after 60s");
    }
    assert_eq!(d_push.view().phase, Phase::Hidden, "idle exit must show no error");

    // Start anew after idle exit without error.
    d_push.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(10), || {
        d_push.view().phase == Phase::Listening
    }));
    let pid_after_restart = d_push.helper_pid().expect("restarted helper pid");
    assert_ne!(pid_before_idle, pid_after_restart);
    d_push.cancel();
    drop(d_push);
    #[cfg(unix)]
    assert!(wait_until(Duration::from_secs(3), || !process_exists(pid_after_restart)));
}
