use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};

static E2E_ENV_LOCK: Mutex<()> = Mutex::new(());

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

#[cfg(unix)]
fn write_minimal_valid_gguf(path: &Path) {
    fn push_str(buf: &mut Vec<u8>, s: &str) {
        buf.extend_from_slice(&(s.len() as u64).to_le_bytes());
        buf.extend_from_slice(s.as_bytes());
    }
    fn push_kv_u32(buf: &mut Vec<u8>, k: &str, v: u32) {
        push_str(buf, k);
        buf.extend_from_slice(&4u32.to_le_bytes()); // GGUF_TYPE_UINT32
        buf.extend_from_slice(&v.to_le_bytes());
    }
    fn push_kv_str(buf: &mut Vec<u8>, k: &str, v: &str) {
        push_str(buf, k);
        buf.extend_from_slice(&8u32.to_le_bytes()); // GGUF_TYPE_STRING
        push_str(buf, v);
    }
    fn push_tensor(buf: &mut Vec<u8>, name: &str, dims: &[u64]) {
        push_str(buf, name);
        buf.extend_from_slice(&(dims.len() as u32).to_le_bytes());
        for &d in dims {
            buf.extend_from_slice(&d.to_le_bytes());
        }
        buf.extend_from_slice(&0u32.to_le_bytes()); // GGML_TYPE_F32
        buf.extend_from_slice(&0u64.to_le_bytes()); // rel_offset = 0
    }

    let tensors: &[(&str, &[u64])] = &[
        ("encoder.encoders0.0.norm1.weight", &[560]),
        ("encoder.encoders0.0.norm1.bias", &[560]),
        ("encoder.encoders0.0.self_attn.linear_q_k_v.weight", &[560, 12]),
        ("encoder.encoders0.0.self_attn.linear_q_k_v.bias", &[12]),
        ("encoder.encoders0.0.self_attn.fsmn_block.weight", &[4, 1]),
        ("encoder.encoders0.0.self_attn.linear_out.weight", &[4, 4]),
        ("encoder.encoders0.0.self_attn.linear_out.bias", &[4]),
        ("encoder.encoders0.0.norm2.weight", &[4]),
        ("encoder.encoders0.0.norm2.bias", &[4]),
        ("encoder.encoders0.0.feed_forward.w_1.weight", &[4, 16]),
        ("encoder.encoders0.0.feed_forward.w_1.bias", &[16]),
        ("encoder.encoders0.0.feed_forward.w_2.weight", &[16, 4]),
        ("encoder.encoders0.0.feed_forward.w_2.bias", &[4]),
        ("encoder.after_norm.weight", &[4]),
        ("encoder.after_norm.bias", &[4]),
        ("encoder.tp_norm.weight", &[4]),
        ("encoder.tp_norm.bias", &[4]),
        ("ctc.ctc_lo.weight", &[4, 2]),
        ("ctc.ctc_lo.bias", &[2]),
        ("embed.weight", &[560, 1]),
    ];

    let mut buf = Vec::with_capacity(32 * 1024);
    buf.extend_from_slice(b"GGUF");
    buf.extend_from_slice(&3u32.to_le_bytes());
    buf.extend_from_slice(&(tensors.len() as u64).to_le_bytes());
    buf.extend_from_slice(&11u64.to_le_bytes()); // n_kv

    push_kv_str(&mut buf, "general.architecture", "sensevoice-small");
    push_kv_u32(&mut buf, "sv.input_size", 560);
    push_kv_u32(&mut buf, "sv.output_size", 4);
    push_kv_u32(&mut buf, "sv.attention_heads", 1);
    push_kv_u32(&mut buf, "sv.num_blocks", 1);
    push_kv_u32(&mut buf, "sv.tp_blocks", 0);
    push_kv_u32(&mut buf, "sv.kernel_size", 1);
    push_kv_u32(&mut buf, "sv.vocab_size", 2);
    push_kv_u32(&mut buf, "sv.blank_id", 0);
    // sv.query_tokens = [0i32]
    push_str(&mut buf, "sv.query_tokens");
    buf.extend_from_slice(&9u32.to_le_bytes()); // GGUF_TYPE_ARRAY
    buf.extend_from_slice(&5u32.to_le_bytes()); // GGUF_TYPE_INT32
    buf.extend_from_slice(&1u64.to_le_bytes());
    buf.extend_from_slice(&0i32.to_le_bytes());
    // sv.vocab = ["", "a"]
    push_str(&mut buf, "sv.vocab");
    buf.extend_from_slice(&9u32.to_le_bytes()); // GGUF_TYPE_ARRAY
    buf.extend_from_slice(&8u32.to_le_bytes()); // GGUF_TYPE_STRING
    buf.extend_from_slice(&2u64.to_le_bytes());
    push_str(&mut buf, "");
    push_str(&mut buf, "a");

    for &(name, dims) in tensors {
        push_tensor(&mut buf, name, dims);
    }

    while !buf.len().is_multiple_of(32) {
        buf.push(0);
    }
    // Largest tensor is [560, 12] F32 = 26_880 bytes (already 32-byte aligned).
    buf.resize(buf.len() + 560 * 12 * 4, 0);
    fs::write(path, buf).expect("write minimal gguf");
}

#[cfg(unix)]
#[test]
fn helper_exits_promptly_on_stdin_eof_while_capture_hung() {
    let model = std::env::temp_dir().join(format!(
        "keytao-voice-min-{}.gguf",
        std::process::id()
    ));
    write_minimal_valid_gguf(&model);
    let (c_path, lib_path) = build_e2e_fake_pulse("eof_ordinary");

    let mut child = Command::new(helper_bin())
        .env("KEYTAO_VOICE_TEST", "1")
        .env("KEYTAO_PULSE_SIMPLE", &lib_path)
        .env("KEYTAO_FAKE_PULSE_MODE", "hang_read")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn helper");

    let mut stdin = child.stdin.take().unwrap();
    let mut stdout = child.stdout.take().unwrap();
    keytao_voice::write_client_frame(
        &mut stdin,
        &keytao_voice::ClientMessage::Start {
            id: 1,
            model: model.to_string_lossy().into_owned(),
            mic: true,
        },
    )
    .expect("send start");
    let ready = keytao_voice::read_helper_frame(&mut stdout).expect("read ready");
    assert!(matches!(
        ready,
        Some(keytao_voice::HelperMessage::Ready { id: 1 })
    ));

    // Closing stdin must make spawn_stdin_reader terminate the helper after STDIN_EOF_GRACE (~60 ms)
    // instead of waiting the full 500 ms CLOSE_TIMEOUT on the hung capture thread.
    let t_eof = Instant::now();
    drop(stdin);
    let exited = wait_until(Duration::from_secs(2), || {
        matches!(child.try_wait(), Ok(Some(_)))
    });
    let elapsed = t_eof.elapsed();
    let status = if exited {
        child.wait().ok()
    } else {
        let _ = child.kill();
        let _ = child.wait();
        None
    };

    let _ = fs::remove_file(&model);
    let _ = fs::remove_file(&c_path);
    let _ = fs::remove_file(&lib_path);

    assert!(exited, "helper did not exit on stdin EOF while capture hung");
    assert!(status.is_some_and(|s| s.success()), "expected clean exit status 0, got {status:?}");
    assert!(
        elapsed < Duration::from_millis(350),
        "stdin reader must exit helper after STDIN_EOF_GRACE (~60 ms), not wait CLOSE_TIMEOUT (500 ms); took {elapsed:?}"
    );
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

    // Measure cancel -> next ready and drop timings on warm helper.
    d_push.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(5), || {
        d_push.view().phase == Phase::Listening
    }));
    let t_cancel = Instant::now();
    d_push.cancel();
    d_push.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(5), || {
        d_push.view().phase == Phase::Listening
    }));
    let cancel_to_next_ready_ms = t_cancel.elapsed().as_millis();
    d_push.cancel();
    println!("[PROOF timing] cancel_to_next_ready={}ms", cancel_to_next_ready_ms);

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

    // Start anew after idle exit without error, then measure Dictation::drop time.
    d_push.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(10), || {
        d_push.view().phase == Phase::Listening
    }));
    let pid_after_restart = d_push.helper_pid().expect("restarted helper pid");
    assert_ne!(pid_before_idle, pid_after_restart);
    let t_drop = Instant::now();
    drop(d_push);
    let drop_us = t_drop.elapsed().as_micros();
    println!("[PROOF timing] drop={}us", drop_us);
    assert!(drop_us < 5_000, "Dictation::drop took {drop_us}us");
    #[cfg(unix)]
    assert!(wait_until(Duration::from_secs(3), || !process_exists(pid_after_restart)));
}

fn write_wav_pcm16(path: &Path, samples: &[i16]) {
    let data_bytes = (samples.len() * 2) as u32;
    let riff_size = 36 + data_bytes;
    let mut out = Vec::with_capacity(44 + data_bytes as usize);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&riff_size.to_le_bytes());
    out.extend_from_slice(b"WAVE");
    out.extend_from_slice(b"fmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes()); // PCM
    out.extend_from_slice(&1u16.to_le_bytes()); // mono
    out.extend_from_slice(&16_000u32.to_le_bytes());
    out.extend_from_slice(&32_000u32.to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_bytes.to_le_bytes());
    for &s in samples {
        out.extend_from_slice(&s.to_le_bytes());
    }
    fs::write(path, out).expect("write wav");
}

#[cfg(unix)]
fn build_e2e_fake_pulse(tag: &str) -> (PathBuf, PathBuf) {
    const SRC: &str = r#"
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>
#include <time.h>

typedef struct {
    int mode;
    int16_t *pcm;
    size_t pcm_len;
    size_t offset;
    uint64_t latency_us;
    uint64_t start_us;
    size_t hang_after_samples;
} FakePa;

static uint64_t now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)(ts.tv_nsec / 1000ULL);
}

static int16_t *load_wav_pcm(const char *path, size_t *out_len) {
    *out_len = 0;
    if (!path || !path[0]) return NULL;
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (sz <= 44) { fclose(f); return NULL; }
    uint8_t *buf = (uint8_t *)malloc((size_t)sz);
    if (!buf) { fclose(f); return NULL; }
    if (fread(buf, 1, (size_t)sz, f) != (size_t)sz) { free(buf); fclose(f); return NULL; }
    fclose(f);
    size_t pos = 12;
    while (pos + 8 <= (size_t)sz) {
        uint32_t csz = (uint32_t)buf[pos+4] | ((uint32_t)buf[pos+5]<<8)
            | ((uint32_t)buf[pos+6]<<16) | ((uint32_t)buf[pos+7]<<24);
        pos += 8;
        if (memcmp(buf + pos - 8, "data", 4) == 0) {
            size_t avail = ((size_t)sz - pos);
            if (csz < avail) avail = csz;
            size_t n = avail / 2;
            int16_t *pcm = (int16_t *)malloc(n * sizeof(int16_t));
            if (pcm) {
                memcpy(pcm, buf + pos, n * 2);
                *out_len = n;
            }
            free(buf);
            return pcm;
        }
        pos += csz + (csz & 1);
    }
    free(buf);
    return NULL;
}

void *pa_simple_new(
    const char *server, const char *name, int dir, const char *dev,
    const char *stream_name, const void *ss, const void *map,
    const void *attr, int *error
) {
    (void)server; (void)name; (void)dir; (void)dev; (void)stream_name;
    (void)ss; (void)map; (void)attr;
    const char *mode = getenv("KEYTAO_FAKE_PULSE_MODE");
    if (!mode) mode = "normal";
    if (strcmp(mode, "hang_new") == 0) {
        for (;;) sleep(60);
    }
    FakePa *pa = (FakePa *)calloc(1, sizeof(FakePa));
    if (!pa) return NULL;
    pa->start_us = now_us();
    if (strcmp(mode, "hang_read") == 0) {
        pa->mode = 1;
    } else if (strcmp(mode, "fail_read") == 0) {
        pa->mode = 2;
    } else if (strcmp(mode, "hang_after_wav") == 0) {
        pa->mode = 3;
        pa->pcm = load_wav_pcm(getenv("KEYTAO_FAKE_PULSE_WAV"), &pa->pcm_len);
        pa->hang_after_samples = pa->pcm_len;
    } else if (strcmp(mode, "wav_paced") == 0) {
        pa->mode = 4;
        pa->pcm = load_wav_pcm(getenv("KEYTAO_FAKE_PULSE_WAV"), &pa->pcm_len);
        const char *lat = getenv("KEYTAO_FAKE_PULSE_LATENCY_MS");
        pa->latency_us = lat ? (uint64_t)atol(lat) * 1000ULL : 80000ULL;
    } else {
        pa->mode = 0;
    }
    if (error) *error = 0;
    return pa;
}

int pa_simple_read(void *s, void *data, size_t bytes, int *error) {
    FakePa *pa = (FakePa *)s;
    size_t n = bytes / 2;
    int16_t *out = (int16_t *)data;
    if (pa->mode == 1) {
        for (;;) sleep(60);
    }
    if (pa->mode == 2) {
        if (error) *error = 5;
        return -1;
    }
    if (pa->mode == 3) {
        if (pa->offset >= pa->hang_after_samples) {
            for (;;) sleep(60);
        }
        size_t take = pa->hang_after_samples - pa->offset;
        if (take > n) take = n;
        memcpy(out, pa->pcm + pa->offset, take * 2);
        if (take < n) memset(out + take, 0, (n - take) * 2);
        pa->offset += take;
        return 0;
    }
    if (pa->mode == 4) {
        /* Real-time paced WAV with simulated capture buffer latency. */
        size_t end_sample = pa->offset + n;
        uint64_t release_us = pa->start_us + ((uint64_t)end_sample * 1000000ULL) / 16000ULL + pa->latency_us;
        uint64_t cur = now_us();
        if (release_us > cur) {
            usleep((useconds_t)(release_us - cur));
        }
        if (pa->offset < pa->pcm_len) {
            size_t take = pa->pcm_len - pa->offset;
            if (take > n) take = n;
            memcpy(out, pa->pcm + pa->offset, take * 2);
            if (take < n) memset(out + take, 0, (n - take) * 2);
            pa->offset += take;
        } else {
            memset(out, 0, bytes);
            pa->offset += n;
        }
        return 0;
    }
    usleep(20000);
    memset(out, 0, bytes);
    return 0;
}

uint64_t pa_simple_get_latency(void *s, int *error) {
    FakePa *pa = (FakePa *)s;
    if (error) *error = 0;
    return pa->latency_us;
}

void pa_simple_free(void *s) {
    FakePa *pa = (FakePa *)s;
    if (pa) {
        free(pa->pcm);
        free(pa);
    }
}
"#;
    let dir = std::env::temp_dir();
    let pid = std::process::id();
    let ext = if cfg!(target_os = "macos") { "dylib" } else { "so" };
    let c_path = dir.join(format!("keytao-e2e-pulse-{pid}-{tag}.c"));
    let lib_path = dir.join(format!("keytao-e2e-pulse-{pid}-{tag}.{ext}"));
    fs::write(&c_path, SRC).expect("write e2e fake pulse C");
    let st = Command::new("cc")
        .args(["-shared", "-fPIC", "-O1"])
        .arg(&c_path)
        .arg("-o")
        .arg(&lib_path)
        .status()
        .expect("cc fake pulse");
    assert!(st.success(), "cc failed for e2e fake pulse");
    (c_path, lib_path)
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL and sample zh.wav"]
fn real_model_six_second_rule_and_three_second_no_audio_and_max_duration() {
    let model = PathBuf::from(
        std::env::var("KEYTAO_SPEECH_MODEL").expect("set KEYTAO_SPEECH_MODEL"),
    );
    let wav = model.parent().unwrap().join("zh.wav");
    let pcm = read_wav_pcm16(&wav);

    let mut d = Dictation::new(HelperSpec {
        program: helper_bin(),
        args: vec![],
        mic: false,
    });

    // 1. 6 s no-speech rule (counted in samples): 6.4 s of silence -> Done("") -> Hidden, None.
    d.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(10), || {
        d.view().phase == Phase::Listening
    }));
    let silence_chunk = vec![0i16; 1600]; // 100 ms
    for _ in 0..64 {
        d.push_audio(&silence_chunk);
        thread::sleep(Duration::from_millis(5));
        if !d.is_active() {
            break;
        }
    }
    assert!(
        wait_until(Duration::from_secs(5), || {
            d.view().phase == Phase::Hidden && !d.is_active()
        }),
        "6 s silence must end with Hidden, got {:?}",
        d.view().phase
    );
    assert_eq!(d.take_text(), None);

    // 2. 3 s no-new-sample with NO speech -> Error::NoMicrophone (before client 5 s timeout).
    d.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(5), || {
        d.view().phase == Phase::Listening
    }));
    let t_no_audio = Instant::now();
    assert!(
        wait_until(Duration::from_secs(5), || {
            d.view().phase == Phase::NoMicrophone
        }),
        "3 s without samples must produce NoMicrophone, got {:?}",
        d.view().phase
    );
    let elapsed_no_audio = t_no_audio.elapsed();
    assert!(
        elapsed_no_audio >= Duration::from_millis(2700)
            && elapsed_no_audio < Duration::from_millis(4500),
        "3 s no-audio timeout fired at {elapsed_no_audio:?}"
    );
    d.dismiss_error();

    // 3. 3 s no-new-sample WITH speech so far -> Done with text so far!
    d.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(5), || {
        d.view().phase == Phase::Listening
    }));
    // Push first 2.5 s of speech, then stop pushing audio completely.
    for chunk in pcm[..40_000].chunks(1600) {
        d.push_audio(chunk);
        thread::sleep(Duration::from_millis(10));
    }
    assert!(wait_until(Duration::from_secs(5), || !d.view().text.is_empty()));
    assert!(
        wait_until(Duration::from_secs(6), || {
            d.view().phase == Phase::Hidden && !d.is_active()
        }),
        "3 s stall with speech must finish with Done, got {:?}",
        d.view().phase
    );
    let partial_done = d.take_text().expect("expected text after 3 s stall with speech");
    assert!(!partial_done.is_empty());

    // 4. 5-minute max dictation cap: push 5 minutes of continuous audio fast -> auto-finishes with text.
    d.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(5), || {
        d.view().phase == Phase::Listening
    }));
    // Push 1 s of real speech + 300 s of speech-like tone (no 2 s silence pause) quickly.
    d.push_audio(&pcm[..40_000]);
    let tone_1s: Vec<i16> = (0..16_000)
        .map(|i| {
            let t = i as f32 / 16_000.0;
            (0.2 * 32767.0 * (2.0 * std::f32::consts::PI * 300.0 * t).sin()) as i16
        })
        .collect();
    for _ in 0..302 {
        if d.view().phase != Phase::Listening {
            break;
        }
        d.push_audio(&tone_1s);
        thread::sleep(Duration::from_millis(4));
    }
    assert!(
        wait_until(Duration::from_secs(20), || {
            d.view().phase == Phase::Hidden && !d.is_active()
        }),
        "5 min max dictation must auto-finish cleanly, got {:?}",
        d.view().phase
    );
    let max_text = d.take_text().expect("5 min cap must deliver recognized text");
    assert!(!max_text.is_empty());
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL and sample zh.wav"]
fn real_model_cancel_while_converting_and_single_model_load() {
    let model = PathBuf::from(
        std::env::var("KEYTAO_SPEECH_MODEL").expect("set KEYTAO_SPEECH_MODEL"),
    );
    let wav = model.parent().unwrap().join("zh.wav");
    let pcm = read_wav_pcm16(&wav);

    // 1. Quick cancel during cold load + immediate restart reuses the single running load.
    let mut d = Dictation::new(HelperSpec {
        program: helper_bin(),
        args: vec![],
        mic: false,
    });
    d.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(5), || {
        d.view().phase == Phase::Listening
    }));
    let pid = d.helper_pid().unwrap();
    // Cancel immediately while Recognizer::open is still loading, then start dictation 2.
    d.cancel();
    d.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(5), || {
        d.view().phase == Phase::Listening && d.view().dictation == 2
    }));
    assert_eq!(d.helper_pid(), Some(pid), "must reuse helper and single model load");
    for chunk in pcm.chunks(3200) {
        d.push_audio(chunk);
        thread::sleep(Duration::from_millis(5));
    }
    d.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(15), || {
        d.view().phase == Phase::Hidden && !d.is_active()
    }));
    let text1 = d.take_text().expect("text after quick cancel during load");
    assert!(!text1.is_empty());
    #[cfg(unix)]
    if let Some(rss_kb) = process_rss_kb(pid) {
        // Two concurrent loads peak at ~600 MB; one load stays well under 450 MB.
        assert!(
            rss_kb < 450_000,
            "RSS {rss_kb} KB suggests duplicate concurrent model loads"
        );
    }

    // 2. Cancel while Converting: finish a large burst, cancel during Converting, then next start
    //    must become Ready cleanly within 500 ms without leaking the cancelled text.
    d.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(5), || {
        d.view().phase == Phase::Listening
    }));
    // Push full zh.wav + another copy quickly so sess.finish() has real work to do.
    d.push_audio(&pcm);
    d.push_audio(&pcm);
    d.toggle(Some(&model));
    assert_eq!(d.view().phase, Phase::Converting);
    let t_cancel = Instant::now();
    d.cancel();
    assert_eq!(d.view().phase, Phase::Hidden);
    d.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(2), || {
        d.view().phase == Phase::Listening
    }));
    let ready_after_cancel_ms = t_cancel.elapsed().as_millis();
    assert!(
        ready_after_cancel_ms <= 600,
        "ready after cancel-while-converting took {ready_after_cancel_ms}ms"
    );
    assert_eq!(d.take_text(), None, "cancelled converting text must not leak");
    d.cancel();
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL and sample zh.wav"]
fn real_model_last_syllable_at_finish_wav_and_fake_pulse() {
    let model = PathBuf::from(
        std::env::var("KEYTAO_SPEECH_MODEL").expect("set KEYTAO_SPEECH_MODEL"),
    );
    assert_eq!(
        std::env::var("KEYTAO_VOICE_TEST").as_deref(),
        Ok("1"),
        "set KEYTAO_VOICE_TEST=1"
    );
    let wav = model.parent().unwrap().join("zh.wav");
    let full_pcm = read_wav_pcm16(&wav);

    // Get reference transcription for zh.wav.
    let mut d_ref = Dictation::new(HelperSpec {
        program: helper_bin(),
        args: vec![],
        mic: false,
    });
    d_ref.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(10), || {
        d_ref.view().phase == Phase::Listening
    }));
    d_ref.push_audio(&full_pcm);
    d_ref.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(15), || {
        d_ref.view().phase == Phase::Hidden && !d_ref.is_active()
    }));
    let ref_text = d_ref.take_text().expect("reference text");
    drop(d_ref);
    let last_char = ref_text
        .chars()
        .rev()
        .find(|c| !c.is_ascii_punctuation() && !"。，！？、；：".contains(*c))
        .expect("last CJK char in reference text");

    // Trim zh.wav so its last word ends right at the end of the file (~5.08 s -> 81_280 samples).
    let trimmed_samples = &full_pcm[..81_280.min(full_pcm.len())];
    let trimmed_ms = (trimmed_samples.len() as u64) * 1000 / 16_000;
    let trimmed_wav = std::env::temp_dir().join(format!(
        "keytao-voice-last-syl-{}.wav",
        std::process::id()
    ));
    write_wav_pcm16(&trimmed_wav, trimmed_samples);

    // 1. `--wav` mode: press Finish right when the last word ends.
    let mut d_wav = Dictation::new(HelperSpec {
        program: helper_bin(),
        args: vec!["--wav".into(), trimmed_wav.to_string_lossy().into_owned()],
        mic: true,
    });
    d_wav.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(10), || {
        d_wav.view().phase == Phase::Listening
    }));
    let t_ready = Instant::now();
    // Wait until the exact end of the trimmed speech sample, then finish.
    if let Some(rem) = Duration::from_millis(trimmed_ms).checked_sub(t_ready.elapsed()) {
        thread::sleep(rem);
    }
    d_wav.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(15), || {
        d_wav.view().phase == Phase::Hidden && !d_wav.is_active()
    }));
    let wav_text = d_wav.take_text().expect("wav finish text");
    assert!(
        wav_text.contains(last_char),
        "wav finish lost last syllable '{last_char}': ref={ref_text:?} got={wav_text:?}"
    );
    drop(d_wav);

    // 2. Fake libpulse-simple mode with 80 ms capture buffer latency: press Finish right when
    //    the last word ends and verify the buffered tail is drained before recognition.
    #[cfg(unix)]
    {
        let _env_guard = E2E_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let (c_path, lib_path) = build_e2e_fake_pulse("last_syl");
        // SAFETY: Single-threaded test invocation with --test-threads=1 or isolated env.
        unsafe {
            std::env::set_var("KEYTAO_PULSE_SIMPLE", &lib_path);
            std::env::set_var("KEYTAO_FAKE_PULSE_MODE", "wav_paced");
            std::env::set_var("KEYTAO_FAKE_PULSE_WAV", &trimmed_wav);
            std::env::set_var("KEYTAO_FAKE_PULSE_LATENCY_MS", "80");
        }
        let mut d_pa = Dictation::new(HelperSpec {
            program: helper_bin(),
            args: vec![],
            mic: true,
        });
        d_pa.toggle(Some(&model));
        assert!(wait_until(Duration::from_secs(10), || {
            d_pa.view().phase == Phase::Listening
        }));
        let t_ready_pa = Instant::now();
        if let Some(rem) = Duration::from_millis(trimmed_ms).checked_sub(t_ready_pa.elapsed()) {
            thread::sleep(rem);
        }
        d_pa.toggle(Some(&model));
        assert!(wait_until(Duration::from_secs(15), || {
            d_pa.view().phase == Phase::Hidden && !d_pa.is_active()
        }));
        let pa_text = d_pa.take_text().expect("fake pulse finish text");
        assert!(
            pa_text.contains(last_char),
            "fake pulse finish lost last syllable '{last_char}': ref={ref_text:?} got={pa_text:?}"
        );
        drop(d_pa);
        unsafe {
            std::env::remove_var("KEYTAO_PULSE_SIMPLE");
            std::env::remove_var("KEYTAO_FAKE_PULSE_MODE");
            std::env::remove_var("KEYTAO_FAKE_PULSE_WAV");
            std::env::remove_var("KEYTAO_FAKE_PULSE_LATENCY_MS");
        }
        let _ = fs::remove_file(&c_path);
        let _ = fs::remove_file(&lib_path);
    }

    let _ = fs::remove_file(&trimmed_wav);
}

#[cfg(unix)]
#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL and sample zh.wav"]
fn real_model_fake_pulse_hangs_and_eof_and_read_fail() {
    let _env_guard = E2E_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let model = PathBuf::from(
        std::env::var("KEYTAO_SPEECH_MODEL").expect("set KEYTAO_SPEECH_MODEL"),
    );
    assert_eq!(
        std::env::var("KEYTAO_VOICE_TEST").as_deref(),
        Ok("1"),
        "set KEYTAO_VOICE_TEST=1"
    );
    let wav = model.parent().unwrap().join("zh.wav");
    let (c_path, lib_path) = build_e2e_fake_pulse("hangs");

    // 1. pa_simple_read fails before any speech -> Error::NoMicrophone.
    unsafe {
        std::env::set_var("KEYTAO_PULSE_SIMPLE", &lib_path);
        std::env::set_var("KEYTAO_FAKE_PULSE_MODE", "fail_read");
    }
    let mut d_fail = Dictation::new(HelperSpec {
        program: helper_bin(),
        args: vec![],
        mic: true,
    });
    d_fail.toggle(Some(&model));
    assert!(
        wait_until(Duration::from_secs(5), || {
            d_fail.view().phase == Phase::NoMicrophone
        }),
        "read failure before speech must produce NoMicrophone, got {:?}",
        d_fail.view().phase
    );
    drop(d_fail);

    // 2. pa_simple_new hangs -> after 5 s emits NoMicrophone and helper exits itself.
    unsafe {
        std::env::set_var("KEYTAO_FAKE_PULSE_MODE", "hang_new");
    }
    let mut d_new = Dictation::new(HelperSpec {
        program: helper_bin(),
        args: vec![],
        mic: true,
    });
    let t_new = Instant::now();
    d_new.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(2), || d_new.helper_pid().is_some()));
    let pid_new = d_new.helper_pid().unwrap();
    assert!(
        wait_until(Duration::from_secs(8), || {
            d_new.view().phase == Phase::NoMicrophone
        }),
        "hung pa_simple_new must emit NoMicrophone after 5 s, got {:?}",
        d_new.view().phase
    );
    assert!(t_new.elapsed() >= Duration::from_millis(4800));
    assert!(
        wait_until(Duration::from_secs(2), || !process_exists(pid_new)),
        "helper pid {pid_new} must exit itself when pa_simple_new hangs"
    );
    drop(d_new);

    // 3. pa_simple_read hangs + cancel -> helper exits itself within ~500 ms.
    unsafe {
        std::env::set_var("KEYTAO_FAKE_PULSE_MODE", "hang_read");
    }
    let mut d_read = Dictation::new(HelperSpec {
        program: helper_bin(),
        args: vec![],
        mic: true,
    });
    d_read.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(5), || {
        d_read.view().phase == Phase::Listening
    }));
    let pid_read = d_read.helper_pid().unwrap();
    let t_cancel = Instant::now();
    d_read.cancel();
    assert!(
        wait_until(Duration::from_secs(2), || !process_exists(pid_read)),
        "helper pid {pid_read} must exit itself after cancel on hung pa_simple_read"
    );
    assert!(
        t_cancel.elapsed() < Duration::from_millis(1200),
        "cancel self-exit took {:?}",
        t_cancel.elapsed()
    );
    drop(d_read);

    // 4. pa_simple_read hangs + stdin EOF -> stdin reader thread ends helper immediately.
    let mut child = Command::new(helper_bin())
        .env("KEYTAO_VOICE_TEST", "1")
        .env("KEYTAO_PULSE_SIMPLE", &lib_path)
        .env("KEYTAO_FAKE_PULSE_MODE", "hang_read")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn helper for eof test");
    {
        let mut stdin = child.stdin.take().unwrap();
        let mut stdout = child.stdout.take().unwrap();
        keytao_voice::write_client_frame(
            &mut stdin,
            &keytao_voice::ClientMessage::Start {
                id: 1,
                model: model.to_string_lossy().into_owned(),
                mic: true,
            },
        )
        .unwrap();
        let ready = keytao_voice::read_helper_frame(&mut stdout).unwrap();
        assert!(matches!(ready, Some(keytao_voice::HelperMessage::Ready { id: 1 })));
        // Close stdin while helper's main thread is inside listening / hung pa_simple_read.
        let t_eof = Instant::now();
        drop(stdin);
        assert!(
            wait_until(Duration::from_secs(2), || {
                matches!(child.try_wait(), Ok(Some(_)))
            }),
            "helper must exit on stdin EOF even when pa_simple_read hangs"
        );
        assert!(
            t_eof.elapsed() < Duration::from_millis(500),
            "stdin EOF exit took {:?}",
            t_eof.elapsed()
        );
    }
    let _ = child.wait();

    // 5. Speech arrives then pa_simple_read hangs -> Finish sends Done FIRST, then helper exits.
    unsafe {
        std::env::set_var("KEYTAO_FAKE_PULSE_MODE", "hang_after_wav");
        std::env::set_var("KEYTAO_FAKE_PULSE_WAV", &wav);
    }
    let mut d_fin = Dictation::new(HelperSpec {
        program: helper_bin(),
        args: vec![],
        mic: true,
    });
    d_fin.toggle(Some(&model));
    assert!(wait_until(Duration::from_secs(5), || {
        d_fin.view().phase == Phase::Listening
    }));
    let pid_fin = d_fin.helper_pid().unwrap();
    assert!(wait_until(Duration::from_secs(10), || !d_fin.view().text.is_empty()));
    // Trigger finish while pa_simple_read is hung after feeding zh.wav.
    d_fin.toggle(Some(&model));
    assert!(
        wait_until(Duration::from_secs(15), || {
            d_fin.view().phase == Phase::Hidden && !d_fin.is_active()
        }),
        "finish on hung read must still deliver Done first, got {:?}",
        d_fin.view().phase
    );
    let text_before_exit = d_fin.take_text().expect("Done text must arrive before helper exits");
    assert!(!text_before_exit.is_empty());
    assert!(
        wait_until(Duration::from_secs(2), || !process_exists(pid_fin)),
        "helper pid {pid_fin} must exit itself after sending Done on hung mic"
    );
    drop(d_fin);

    unsafe {
        std::env::remove_var("KEYTAO_PULSE_SIMPLE");
        std::env::remove_var("KEYTAO_FAKE_PULSE_MODE");
        std::env::remove_var("KEYTAO_FAKE_PULSE_WAV");
    }
    let _ = fs::remove_file(&c_path);
    let _ = fs::remove_file(&lib_path);
}
