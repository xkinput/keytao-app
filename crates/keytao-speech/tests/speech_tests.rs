use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use keytao_speech::audio::{
    FRAME_SAMPLES, SAMPLE_RATE, calm_open_text, contains_speech, join_segments, split_long_audio,
};
use keytao_speech::{
    CancelHandle, Error, Recognizer, STRUCTURE_ID, Session, Update, check_model, compute_fbank,
    recommended_threads, simd_variant,
};
use tempfile::NamedTempFile;

fn make_wav_pcm16(path: &Path) -> Vec<i16> {
    let bytes = fs::read(path).expect("read wav");
    assert!(bytes.len() > 44 && &bytes[0..4] == b"RIFF", "not a RIFF wav");
    // Locate "data" chunk.
    let mut pos = 12usize;
    while pos + 8 <= bytes.len() {
        let tag = &bytes[pos..pos + 4];
        let size = u32::from_le_bytes(bytes[pos + 4..pos + 8].try_into().unwrap()) as usize;
        pos += 8;
        if tag == b"data" {
            let end = (pos + size).min(bytes.len());
            let mut samples = Vec::with_capacity((end - pos) / 2);
            for &chunk in bytes[pos..end].as_chunks::<2>().0 {
                samples.push(i16::from_le_bytes(chunk));
            }
            return samples;
        }
        pos = pos.saturating_add(size + (size & 1));
    }
    panic!("wav missing data chunk: {}", path.display());
}

fn make_quiet_noise(seconds: f32, amp: f32) -> Vec<i16> {
    let n = (seconds * SAMPLE_RATE as f32) as usize;
    let mut x: u32 = 0x9E37_79B9;
    (0..n)
        .map(|_| {
            x = x.wrapping_mul(1664525).wrapping_add(1013904223);
            let u = ((x >> 8) as f32 / 16777216.0) * 2.0 - 1.0;
            (u * amp * 32767.0) as i16
        })
        .collect()
}

fn make_keyboard_clicks(seconds: f32, interval_s: f32) -> Vec<i16> {
    let n = (seconds * SAMPLE_RATE as f32) as usize;
    let mut out = vec![0i16; n];
    let step = (interval_s * SAMPLE_RATE as f32) as usize;
    let mut pos = SAMPLE_RATE / 4;
    while pos + 320 < n {
        for k in 0..192 {
            let env = (-(k as f32) / 36.0).exp();
            let sig = ((k as f32 * 0.9).sin() * 0.6 + (k as f32 * 2.3).cos() * 0.4) * env;
            out[pos + k] = (sig * 14000.0) as i16;
        }
        pos += step;
    }
    out
}

fn model_path_from_env() -> PathBuf {
    let p = std::env::var("KEYTAO_SPEECH_MODEL")
        .expect("set KEYTAO_SPEECH_MODEL to run ignored model tests");
    PathBuf::from(p)
}

fn sample_dir_from_env() -> PathBuf {
    if let Ok(d) = std::env::var("KEYTAO_SPEECH_SAMPLES_DIR") {
        return PathBuf::from(d);
    }
    model_path_from_env()
        .parent()
        .expect("model parent dir")
        .to_path_buf()
}

fn strip_punct_for_join_check(s: &str) -> String {
    s.chars()
        .filter(|c| !matches!(c, '。' | '，' | '？' | '！' | '.' | ',' | '?' | '!' | ' '))
        .collect()
}

#[test]
fn fbank_matches_official_reference() {
    let mut pcm = Vec::with_capacity(8000);
    for i in 0..8000 {
        let s = (8000.0 * (2.0 * std::f64::consts::PI * 440.0 * i as f64 / 16000.0).sin()
            + 4000.0 * (2.0 * std::f64::consts::PI * 1320.0 * i as f64 / 16000.0).sin())
            as i16;
        pcm.push(s);
    }
    let (frames, fb) = compute_fbank(&pcm).expect("compute_fbank");
    assert_eq!(frames, 8);
    assert_eq!(fb.len(), 4480);

    // Reference numbers captured once from official QwenAudio/SenseVoice funasr-sensevoice.cpp.
    let expected: &[(usize, f32)] = &[
        (0, 11.461_09),
        (10, 11.421_31),
        (40, 14.059_615),
        (79, 12.559_945),
        (80, 11.461_09),
        (280, 14.059_615),
        (559, 10.786_59),
        (1692, 19.722_095),
        (4479, 12.559_945),
    ];
    for &(idx, want) in expected {
        let diff = (fb[idx] - want).abs();
        assert!(
            diff < 1e-4,
            "fbank[{idx}] mismatch: got {}, want {} (diff {diff})",
            fb[idx],
            want
        );
    }
    let sum: f64 = fb.iter().map(|&v| f64::from(v)).sum();
    assert!(
        (sum - 60252.591597557).abs() < 1e-2,
        "fbank sum mismatch: got {sum}"
    );

    // Audio shorter than one 25 ms window (400 samples) yields 0 frames without error.
    let (f0, v0) = compute_fbank(&[0i16; 399]).expect("short fbank");
    assert_eq!(f0, 0);
    assert!(v0.is_empty());
}

#[test]
fn check_model_rejects_empty_cut_damaged_and_foreign_files() {
    // 1. Empty file
    let f = NamedTempFile::new().unwrap();
    assert!(matches!(check_model(f.path()), Err(Error::InvalidModel(_))));

    // 2. Garbage / non-GGUF
    let mut f = NamedTempFile::new().unwrap();
    f.write_all(b"not a gguf model file at all 1234567890").unwrap();
    assert!(matches!(check_model(f.path()), Err(Error::InvalidModel(_))));

    // 3. Wrong GGUF version (v2)
    let mut f = NamedTempFile::new().unwrap();
    f.write_all(b"GGUF").unwrap();
    f.write_all(&2u32.to_le_bytes()).unwrap();
    f.write_all(&1u64.to_le_bytes()).unwrap();
    f.write_all(&0u64.to_le_bytes()).unwrap();
    assert!(matches!(check_model(f.path()), Err(Error::InvalidModel(_))));

    // 4. Corrupted huge tensor count / KV count (must not OOM or crash)
    let mut f = NamedTempFile::new().unwrap();
    f.write_all(b"GGUF").unwrap();
    f.write_all(&3u32.to_le_bytes()).unwrap();
    f.write_all(&u64::MAX.to_le_bytes()).unwrap();
    f.write_all(&u64::MAX.to_le_bytes()).unwrap();
    assert!(matches!(check_model(f.path()), Err(Error::InvalidModel(_))));

    // 5. Foreign architecture GGUF (e.g. "llama")
    let mut f = NamedTempFile::new().unwrap();
    f.write_all(b"GGUF").unwrap();
    f.write_all(&3u32.to_le_bytes()).unwrap();
    f.write_all(&1u64.to_le_bytes()).unwrap(); // n_tensors
    f.write_all(&1u64.to_le_bytes()).unwrap(); // n_kv
    let key = b"general.architecture";
    f.write_all(&(key.len() as u64).to_le_bytes()).unwrap();
    f.write_all(key).unwrap();
    f.write_all(&8u32.to_le_bytes()).unwrap(); // string
    let val = b"llama";
    f.write_all(&(val.len() as u64).to_le_bytes()).unwrap();
    f.write_all(val).unwrap();
    assert!(matches!(
        check_model(f.path()),
        Err(Error::UnsupportedStructure(ref s)) if s == "llama"
    ));

    // 6. Truncated mid-string header
    let mut f = NamedTempFile::new().unwrap();
    f.write_all(b"GGUF").unwrap();
    f.write_all(&3u32.to_le_bytes()).unwrap();
    f.write_all(&1u64.to_le_bytes()).unwrap();
    f.write_all(&1u64.to_le_bytes()).unwrap();
    f.write_all(&100u64.to_le_bytes()).unwrap();
    f.write_all(b"short").unwrap();
    assert!(matches!(check_model(f.path()), Err(Error::InvalidModel(_))));

    // 7. Missing file -> Io error
    assert!(matches!(
        check_model(Path::new("/nonexistent/keytao-missing-model.gguf")),
        Err(Error::Io(_))
    ));
}

#[test]
fn split_long_audio_cuts_at_quietest_point_between_20s_and_30s() {
    // 38 s loud tone with a 0.4 s quiet gap centered at 24.5 s.
    let total = SAMPLE_RATE * 38;
    let mut pcm = vec![12_000i16; total];
    let gap_start = SAMPLE_RATE * 24 + SAMPLE_RATE * 3 / 10; // 24.3 s
    let gap_end = SAMPLE_RATE * 24 + SAMPLE_RATE * 7 / 10; // 24.7 s
    for s in &mut pcm[gap_start..gap_end] {
        *s = 0;
    }
    let chunks = split_long_audio(&pcm);
    assert_eq!(chunks.len(), 2);
    let cut = chunks[0].len();
    assert!(
        cut >= gap_start && cut <= gap_end,
        "expected cut inside 24.3..24.7 s ({gap_start}..{gap_end}), got {cut}"
    );
    assert_eq!(chunks[0].len() + chunks[1].len(), total);
}

#[test]
fn silence_noise_and_clicks_rejected_by_speech_gate() {
    assert!(!contains_speech(&[]));
    assert!(!contains_speech(&[10_000i16; 1000])); // < 0.3 s
    assert!(!contains_speech(&vec![0i16; SAMPLE_RATE * 2]));
    assert!(!contains_speech(&make_quiet_noise(3.0, 0.004)));
    assert!(!contains_speech(&make_keyboard_clicks(3.0, 0.4)));

    // Sustained speech-like tone passes.
    let tone: Vec<i16> = (0..SAMPLE_RATE)
        .map(|i| (6000.0 * (2.0 * std::f32::consts::PI * 300.0 * i as f32 / 16000.0).sin()) as i16)
        .collect();
    assert!(contains_speech(&tone));
}

#[test]
fn calm_open_and_join_helpers() {
    assert_eq!(calm_open_text("你好世界。"), "你好世界");
    assert_eq!(calm_open_text("怎么了？！"), "怎么了");
    assert_eq!(calm_open_text("等等，"), "等等");
    assert_eq!(join_segments("你好。", "世界。"), "你好。世界。");
    assert_eq!(join_segments("Hello", "world"), "Hello world");
    assert_eq!(join_segments("Hello.", "World"), "Hello. World");
    assert!((1..=4).contains(&recommended_threads()));
    assert!(!simd_variant().is_empty());
}

#[test]
fn c_api_unknown_handles_and_utf8_error_truncation() {
    use keytao_speech::c_api::{
        KeytaoSpeechRecognizer, keytao_speech_cancel, keytao_speech_check_model,
        keytao_speech_close, keytao_speech_open, keytao_speech_session_finish,
        keytao_speech_session_push, keytao_speech_session_start, keytao_speech_string_free,
        keytao_speech_transcribe,
    };
    use std::ffi::{CStr, CString, c_char};

    let fake = std::ptr::without_provenance_mut::<KeytaoSpeechRecognizer>(424_242);
    let mut err = [0 as c_char; 128];

    unsafe {
        assert!(
            keytao_speech_transcribe(fake, std::ptr::null(), 0, err.as_mut_ptr(), err.len())
                .is_null()
        );
        assert!(
            CStr::from_ptr(err.as_ptr())
                .to_str()
                .unwrap()
                .contains("unknown")
        );
        assert_eq!(
            keytao_speech_session_start(
                fake,
                None,
                std::ptr::null_mut(),
                None,
                err.as_mut_ptr(),
                err.len()
            ),
            -1
        );
        assert!(keytao_speech_session_finish(fake, err.as_mut_ptr(), err.len()).is_null());
        keytao_speech_session_push(fake, std::ptr::null(), 0);
        keytao_speech_cancel(fake);
        keytao_speech_close(fake);
        keytao_speech_close(std::ptr::null_mut());
        keytao_speech_string_free(std::ptr::null_mut());

        // Missing model path with multi-byte UTF-8 into a tiny error buffer must produce valid UTF-8.
        let bad_path = CString::new("/nonexistent/路径_😀_𠀀.gguf").unwrap();
        let mut small_err = [0x55u8 as c_char; 14];
        assert!(
            keytao_speech_check_model(bad_path.as_ptr(), small_err.as_mut_ptr(), 12).is_null()
        );
        let msg = CStr::from_ptr(small_err.as_ptr())
            .to_str()
            .expect("truncated error must stay valid UTF-8");
        assert!(msg.len() <= 11);
        assert_eq!(small_err[12], 0x55 as c_char);
        assert!(keytao_speech_open(bad_path.as_ptr(), err.as_mut_ptr(), err.len()).is_null());
    }
}

// =========================================================================
// Model-backed integration tests (ignored by default; pass KEYTAO_SPEECH_MODEL)
// =========================================================================

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_check_header_valid_and_truncated() {
    let model = model_path_from_env();
    let info = check_model(&model).expect("valid model");
    assert_eq!(info.structure_id, STRUCTURE_ID);
    assert_eq!(info.vocab_size, 25055);
    assert_eq!(info.num_blocks, 50);
    assert_eq!(info.tp_blocks, 20);
    assert_eq!(info.tensor_count, 919);

    // Truncated copy (only first 512 KB, header intact but tensor payload missing) must fail.
    let mut trunc = NamedTempFile::new().unwrap();
    let mut src = File::open(&model).unwrap();
    let mut buf = vec![0u8; 512 * 1024];
    std::io::Read::read_exact(&mut src, &mut buf).unwrap();
    trunc.write_all(&buf).unwrap();
    assert!(
        matches!(check_model(trunc.path()), Err(Error::InvalidModel(_))),
        "truncated model must be rejected"
    );
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_four_samples_exact_ids_and_text() {
    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let mut rec = Recognizer::open(&model).expect("open recognizer");
    let cancel = AtomicBool::new(false);

    let cases: &[(&str, &[i32], &str)] = &[
        (
            "zh.wav",
            &[
                24884, 25004, 24993, 25016, 12227, 19359, 13161, 18926, 13153, 9931, 9699, 14487,
                16535, 9932, 10686, 9695, 14487, 9729,
            ],
            "开饭时间早上9点至下午5点。",
        ),
        (
            "en.wav",
            &[
                24885, 25004, 24993, 25016, 68, 3045, 3862, 4871, 2687, 664, 17, 3, 1701, 6, 2071,
                92, 20, 124, 9695, 9690, 2257, 7, 1065, 9688,
            ],
            "The tribal chieftain called for the boy and presented him with 50 pieces of code.",
        ),
        (
            "yue.wav",
            &[
                24888, 25004, 24993, 25016, 10880, 10482, 9957, 11767, 18387, 17282, 18191, 10995,
                10533, 24879, 12624, 12504, 17629, 11146, 12519, 12388, 9729,
            ],
            "呢几个字都表达唔到，我想讲嘅意思。",
        ),
        (
            "ko.wav",
            &[
                24896, 25004, 24993, 25016, 20199, 20288, 20084, 21814, 22157, 20372, 20089, 21845,
                20478, 20073, 20222, 20137, 9688,
            ],
            "조금만 생각을 하면서 살면 훨씬 편할 거야.",
        ),
    ];

    for &(file, want_ids, want_text) in cases {
        let pcm = make_wav_pcm16(&samples_dir.join(file));
        let ids = rec.transcribe_chunk_ids(&pcm, &cancel).expect("ids");
        assert_eq!(ids, want_ids, "IDs mismatch for {file}");
        let text = rec.transcribe(&pcm, &cancel).expect("text");
        assert_eq!(text, want_text, "text mismatch for {file}");
    }
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_short_silence_noise_and_clicks_give_empty_text() {
    let model = model_path_from_env();
    let mut rec = Recognizer::open(&model).expect("open");
    let cancel = AtomicBool::new(false);

    assert_eq!(rec.transcribe(&[], &cancel).unwrap(), "");
    assert_eq!(rec.transcribe(&[1000i16; 4799], &cancel).unwrap(), "");
    assert_eq!(rec.transcribe(&vec![0i16; SAMPLE_RATE * 3], &cancel).unwrap(), "");
    assert_eq!(
        rec.transcribe(&make_quiet_noise(3.0, 0.004), &cancel).unwrap(),
        ""
    );
    assert_eq!(
        rec.transcribe(&make_keyboard_clicks(3.0, 0.4), &cancel).unwrap(),
        ""
    );
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_cancel_stops_within_100ms() {
    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let zh = make_wav_pcm16(&samples_dir.join("zh.wav"));
    // Build a ~22 s clip so inference runs long enough to cancel mid-graph.
    let mut long_clip = Vec::with_capacity(SAMPLE_RATE * 24);
    for _ in 0..4 {
        long_clip.extend_from_slice(&zh);
    }

    let mut rec = Recognizer::open_with_threads(&model, 1).expect("open 1t");
    let cancel = Arc::new(AtomicBool::new(false));
    let cancel_t = Arc::clone(&cancel);

    let handle = thread::spawn(move || rec.transcribe(&long_clip, &cancel_t));
    thread::sleep(Duration::from_millis(40));
    let t_cancel = Instant::now();
    cancel.store(true, Ordering::Relaxed);
    let res = handle.join().unwrap();
    let elapsed = t_cancel.elapsed();
    assert!(matches!(res, Err(Error::Cancelled)), "expected Cancelled, got {res:?}");
    assert!(
        elapsed < Duration::from_millis(100),
        "cancel took {:?}, expected < 100 ms",
        elapsed
    );
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_long_audio_over_30s_cuts_and_joins() {
    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let zh = make_wav_pcm16(&samples_dir.join("zh.wav"));
    let en = make_wav_pcm16(&samples_dir.join("en.wav"));
    let pause = vec![0i16; SAMPLE_RATE]; // 1 s

    // 4 x zh (~22.5 s) + 1 s pause + en (~7.2 s) + 1 s pause + zh (~5.6 s) => ~37.3 s (> 30 s)
    let mut clip = Vec::new();
    for _ in 0..4 {
        clip.extend_from_slice(&zh);
    }
    clip.extend_from_slice(&pause);
    clip.extend_from_slice(&en);
    clip.extend_from_slice(&pause);
    clip.extend_from_slice(&zh);
    assert!(clip.len() > SAMPLE_RATE * 30);

    let mut rec = Recognizer::open(&model).expect("open");
    let cancel = AtomicBool::new(false);
    let text = rec.transcribe(&clip, &cancel).expect("transcribe >30s");
    // All 5 zh repetitions and the en clip must survive across the 20..30 s cut.
    let zh_matches = text.matches("9点至下午5点").count();
    assert_eq!(
        zh_matches, 5,
        "expected 5 zh segments across >30s cut, got {zh_matches} in: {text}"
    );
    assert!(
        text.contains("The tribal chieftain called for the boy and presented him with 50 pieces"),
        "missing en in: {text}"
    );
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_file_deleted_and_truncated_while_open() {
    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let zh = make_wav_pcm16(&samples_dir.join("zh.wav"));
    let cancel = AtomicBool::new(false);

    // 1. Deleted (unlinked) while open: Unix keeps the inode alive -> second run succeeds.
    let dir = tempfile::tempdir().unwrap();
    let copy1 = dir.path().join("model_del.gguf");
    fs::hard_link(&model, &copy1).or_else(|_| fs::copy(&model, &copy1).map(|_| ())).unwrap();
    let mut rec = Recognizer::open(&copy1).expect("open copy1");
    assert_eq!(rec.transcribe(&zh, &cancel).unwrap(), "开饭时间早上9点至下午5点。");
    fs::remove_file(&copy1).unwrap();
    assert_eq!(
        rec.transcribe(&zh, &cancel).unwrap(),
        "开饭时间早上9点至下午5点。",
        "second run after unlink must succeed without crashing"
    );
    drop(rec);

    // 2. Truncated in place while open: detected before touching mmap -> clean Error, no SIGBUS.
    let copy2 = dir.path().join("model_trunc.gguf");
    fs::copy(&model, &copy2).unwrap();
    let mut rec2 = Recognizer::open(&copy2).expect("open copy2");
    assert_eq!(rec2.transcribe(&zh, &cancel).unwrap(), "开饭时间早上9点至下午5点。");
    let f = fs::OpenOptions::new().write(true).open(&copy2).unwrap();
    f.set_len(1024).unwrap();
    drop(f);
    let err = rec2.transcribe(&zh, &cancel);
    assert!(
        matches!(err, Err(Error::ModelFileChanged(_))),
        "expected ModelFileChanged on in-place truncation, got {err:?}"
    );
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_session_joined_samples_fast_and_realtime() {
    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let zh = make_wav_pcm16(&samples_dir.join("zh.wav"));
    let en = make_wav_pcm16(&samples_dir.join("en.wav"));
    let yue = make_wav_pcm16(&samples_dir.join("yue.wav"));
    let ko = make_wav_pcm16(&samples_dir.join("ko.wav"));

    let mut rec = Recognizer::open(&model).expect("open");

    // Capture the single-sample texts produced by Session (contiguous from sample 0 to end,
    // matching Recognizer::transcribe). Note: SenseVoice's own reference-cli outputs "gold"
    // instead of "code" on en.wav whenever >= 100 ms of pause precedes it; allow only that
    // known en.wav homophone while asserting exact character equality on every other character.
    let mut single_texts = Vec::new();
    for sample in [&zh, &en, &yue, &ko] {
        let mut s = Session::new(rec);
        for chunk in sample.chunks(FRAME_SAMPLES) {
            s.push(chunk);
        }
        let t = s.finish().expect("single session finish");
        rec = s.into_recognizer();
        single_texts.push(t);
    }
    let expected_joined = strip_punct_for_join_check(&single_texts.join(""));
    let expected_joined_gold = expected_joined.replace("piecesofcode", "piecesofgold");

    for pause_ms in [200usize, 500, 1000] {
        let pause = vec![0i16; SAMPLE_RATE * pause_ms / 1000];
        let mut combined = Vec::new();
        combined.extend_from_slice(&zh);
        combined.extend_from_slice(&pause);
        combined.extend_from_slice(&en);
        combined.extend_from_slice(&pause);
        combined.extend_from_slice(&yue);
        combined.extend_from_slice(&pause);
        combined.extend_from_slice(&ko);

        // Fast-as-possible push in 20 ms chunks
        let updates = Arc::new(Mutex::new(Vec::<Update>::new()));
        let updates_cb = Arc::clone(&updates);
        let mut sess = Session::with_callback(rec, move |u| {
            updates_cb.lock().unwrap().push(u);
        });
        for chunk in combined.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        let text = sess.finish().expect("session finish fast");
        rec = sess.into_recognizer();

        let norm = strip_punct_for_join_check(&text);
        assert!(
            norm == expected_joined || norm == expected_joined_gold,
            "fast push mismatch for pause {pause_ms} ms: got '{text}' (norm='{norm}', want='{expected_joined}')"
        );
        // Verify calm open rule on all updates.
        let hist = updates.lock().unwrap();
        assert!(!hist.is_empty());
        for u in hist.iter() {
            assert!(
                !u.open.ends_with(['。', '，', '？', '！']),
                "open must omit closing CJK punct: {:?}",
                u.open
            );
        }
    }

    // Real-time push (20 ms chunks every 20 ms) with 1.0 s pause between zh and en.
    let pause1s = vec![0i16; SAMPLE_RATE];
    let mut rt_audio = Vec::new();
    rt_audio.extend_from_slice(&zh);
    rt_audio.extend_from_slice(&pause1s);
    rt_audio.extend_from_slice(&en);

    let rt_updates = Arc::new(Mutex::new(Vec::<Update>::new()));
    let rt_cb = Arc::clone(&rt_updates);
    let mut sess = Session::with_callback(rec, move |u| {
        rt_cb.lock().unwrap().push(u);
    });
    for chunk in rt_audio.chunks(FRAME_SAMPLES) {
        sess.push(chunk);
        thread::sleep(Duration::from_millis(20));
    }
    let rt_text = sess.finish().expect("realtime finish");
    let _rec = sess.into_recognizer();

    let want_rt = strip_punct_for_join_check(&format!("{}{}", single_texts[0], single_texts[1]));
    let want_rt_gold = want_rt.replace("piecesofcode", "piecesofgold");
    let got_rt = strip_punct_for_join_check(&rt_text);
    assert!(
        got_rt == want_rt || got_rt == want_rt_gold,
        "realtime push mismatch: got '{rt_text}'"
    );
    let hist = rt_updates.lock().unwrap();
    assert!(
        hist.iter().any(|u| !u.open.is_empty()),
        "expected live non-empty `open` updates while speaking"
    );
    // Verify non-empty `open` is never replaced by empty while `fixed` has not changed (until finish).
    for w in hist.windows(2) {
        if w[0].fixed == w[1].fixed && !w[0].open.is_empty() && w[1].open.is_empty() {
            // Only allowed on the final flush when open moves to fixed (which changes fixed unless empty).
            panic!("open regressed from {:?} to empty without cut", w[0].open);
        }
    }
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_session_amendment2_heard_and_silence_ms() {
    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let zh = make_wav_pcm16(&samples_dir.join("zh.wav"));
    let mut rec = Recognizer::open(&model).expect("open");

    // 1. Only quiet noise -> heard stays false, silence_ms reaches 6000, updates emitted every <=200ms, text empty.
    let noise = make_quiet_noise(6.2, 0.004);
    let updates = Arc::new(Mutex::new(Vec::<Update>::new()));
    let u_cb = Arc::clone(&updates);
    let mut sess = Session::with_callback(rec, move |u| u_cb.lock().unwrap().push(u));
    for chunk in noise.chunks(FRAME_SAMPLES) {
        sess.push(chunk);
    }
    let text = sess.finish().unwrap();
    rec = sess.into_recognizer();
    assert_eq!(text, "");
    let hist = updates.lock().unwrap();
    assert!(hist.len() >= 25, "expected periodic updates every 200 ms, got {}", hist.len());
    assert!(hist.iter().all(|u| !u.heard), "noise must never set heard");
    assert!(hist.last().unwrap().silence_ms >= 6000);

    // 2. Speech followed by silence / quiet noise / key clicks -> silence_ms reaches 2000 within 2.0..=2.4 s of tail sound.
    // Trim zh.wav's built-in 500 ms trailing silence so speech stops right at the end of `zh_speech`.
    let zh_speech = &zh[..SAMPLE_RATE * 5 + SAMPLE_RATE / 10]; // up to 5.10 s (last active = 5.08 s)
    for (label, tail) in [
        ("silence", vec![0i16; SAMPLE_RATE * 3]),
        ("quiet_noise", make_quiet_noise(3.0, 0.004)),
        ("key_clicks", make_keyboard_clicks(3.0, 0.4)),
    ] {
        let updates = Arc::new(Mutex::new(Vec::<Update>::new()));
        let u_cb = Arc::clone(&updates);
        let mut sess = Session::with_callback(rec, move |u| u_cb.lock().unwrap().push(u));
        for chunk in zh_speech.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        // Let the worker finish ingesting speech before feeding tail audio in real-time 20 ms chunks.
        thread::sleep(Duration::from_millis(250));
        let mut reached_at_ms = None;
        for (i, chunk) in tail.chunks(FRAME_SAMPLES).enumerate() {
            sess.push(chunk);
            thread::sleep(Duration::from_millis(20));
            if reached_at_ms.is_none()
                && let Some(last) = updates.lock().unwrap().last()
                && last.heard
                && last.silence_ms >= 2000
            {
                reached_at_ms = Some((i + 1) * 20);
            }
        }
        let text = sess.finish().unwrap();
        rec = sess.into_recognizer();
        assert!(
            text.contains("早上9点至下午5点"),
            "{label}: unexpected text '{text}'"
        );
        let hist = updates.lock().unwrap();
        assert!(hist.iter().any(|u| u.heard), "{label}: heard must be true");
        let at = reached_at_ms.unwrap_or(0);
        assert!(
            (2000..=2400).contains(&at),
            "{label}: silence_ms crossed 2000 at {at} ms (want 2000..=2400)"
        );
    }

    // 3. Normal 0.8 s pause inside a sentence does not come near 2000 ms and resets when speech resumes.
    let pause800 = vec![0i16; SAMPLE_RATE * 8 / 10];
    let updates = Arc::new(Mutex::new(Vec::<Update>::new()));
    let u_cb = Arc::clone(&updates);
    let mut sess = Session::with_callback(rec, move |u| u_cb.lock().unwrap().push(u));
    let zh_body = &zh[SAMPLE_RATE * 7 / 10..SAMPLE_RATE * 5 + SAMPLE_RATE / 10]; // active speech only
    for slice in [zh_body, &pause800[..], zh_body] {
        for chunk in slice.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
    }
    let _ = sess.finish().unwrap();
    let _rec = sess.into_recognizer();
    let hist = updates.lock().unwrap();
    let max_sil = hist.iter().filter(|u| u.heard).map(|u| u.silence_ms).max().unwrap_or(0);
    assert!(
        max_sil < 1400,
        "0.8 s mid-sentence pause should stay well below 2000 ms, got {max_sil} ms"
    );
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_session_cancel_under_100ms() {
    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let zh = make_wav_pcm16(&samples_dir.join("zh.wav"));
    let rec = Recognizer::open_with_threads(&model, 1).expect("open 1t");

    let sess = Session::new(rec);
    // Push ~11 s of speech quickly so worker is busy running inference.
    sess.push(&zh);
    sess.push(&zh);
    thread::sleep(Duration::from_millis(40));

    let t0 = Instant::now();
    sess.cancel();
    let _rec = sess.into_recognizer();
    let elapsed = t0.elapsed();
    assert!(
        elapsed < Duration::from_millis(100),
        "session cancel took {:?}, expected < 100 ms",
        elapsed
    );
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_session_cancel_handle_aborts_finish_and_reuses_recognizer() {
    fn assert_clone_send_sync<T: Clone + Send + Sync>() {}
    assert_clone_send_sync::<CancelHandle>();

    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let zh = make_wav_pcm16(&samples_dir.join("zh.wav"));
    let rec = Recognizer::open_with_threads(&model, 1).expect("open 1t");

    let mut sess = Session::new(rec);
    let cancel_handle = sess.cancel_handle();
    let kept_after = cancel_handle.clone();

    let mut long_clip = Vec::with_capacity(zh.len() * 3);
    for _ in 0..3 {
        long_clip.extend_from_slice(&zh);
    }
    sess.push(&long_clip);

    let fin_thread = thread::spawn(move || {
        let res = sess.finish();
        let rec = sess.into_recognizer();
        (res, rec)
    });

    thread::sleep(Duration::from_millis(40));
    let t0 = Instant::now();
    cancel_handle.cancel();
    let (res, mut rec) = fin_thread.join().unwrap();
    let elapsed = t0.elapsed();

    assert!(
        matches!(res, Err(Error::Cancelled)),
        "expected finish() to return Cancelled, got {res:?}"
    );
    assert!(
        elapsed < Duration::from_millis(150),
        "cancel_handle.cancel() took {elapsed:?} to abort finish()"
    );

    // A handle kept after the session has ended must do nothing and not affect the recognizer.
    kept_after.cancel();
    let text = rec
        .transcribe(&zh, &AtomicBool::new(false))
        .expect("recognizer must remain usable after cancelled finish");
    assert_eq!(text, "开饭时间早上9点至下午5点。");
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_amendment3_damaged_real_model_variants() {
    use std::io::{Read, Seek, SeekFrom};

    let model = model_path_from_env();
    let full_size = fs::metadata(&model).unwrap().len();
    let dir = tempfile::tempdir().unwrap();

    // Helper: assert both check_model and Recognizer::open return Err without aborting.
    let assert_rejected = |label: &str, p: &Path| {
        let r1 = check_model(p);
        assert!(r1.is_err(), "{label}: check_model must fail, got {r1:?}");
        let r2 = Recognizer::open(p);
        assert!(r2.is_err(), "{label}: Recognizer::open must fail");
    };

    // Read only the header + a small prefix (422,272 bytes) for fast header-mutation copies,
    // and use full copies for tail-truncation tests.
    let header_len: usize = 422_250;
    let mut header_bytes = vec![0u8; header_len];
    {
        let mut f = File::open(&model).unwrap();
        f.read_exact(&mut header_bytes).unwrap();
    }

    // 1. Cut right after header (422,250 bytes)
    let cut_hdr = dir.path().join("cut_after_header.gguf");
    fs::write(&cut_hdr, &header_bytes).unwrap();
    assert_rejected("cut after header (422250 B)", &cut_hdr);

    // 2. Cut one byte short of the end
    let cut_end = dir.path().join("cut_one_byte_short.gguf");
    fs::copy(&model, &cut_end).unwrap();
    fs::OpenOptions::new()
        .write(true)
        .open(&cut_end)
        .unwrap()
        .set_len(full_size - 1)
        .unwrap();
    assert_rejected("cut 1 byte short of end", &cut_end);

    // 3. Offset of `embed.weight` changed to 999999999
    let bad_embed_off = dir.path().join("bad_embed_offset.gguf");
    fs::copy(&model, &bad_embed_off).unwrap();
    {
        let needle = b"embed.weight";
        let pos = header_bytes
            .windows(needle.len())
            .position(|w| w == needle)
            .expect("embed.weight in header");
        // Layout in GGUF tensor info after name bytes: ndims(u32) + dims(2*u64) + ggml_type(u32) + rel_offset(u64)
        let off_pos = pos + needle.len() + 4 + 16 + 4;
        let mut f = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(&bad_embed_off)
            .unwrap();
        f.seek(SeekFrom::Start(off_pos as u64)).unwrap();
        f.write_all(&999_999_999u64.to_le_bytes()).unwrap();
    }
    assert_rejected("embed.weight offset=999999999", &bad_embed_off);

    // 4. `sv.output_size` stored as INT32 (5) instead of UINT32 (4), value unchanged
    let bad_out_type = dir.path().join("sv_output_size_int32.gguf");
    fs::copy(&model, &bad_out_type).unwrap();
    {
        let needle = b"sv.output_size";
        let pos = header_bytes
            .windows(needle.len())
            .position(|w| w == needle)
            .expect("sv.output_size in header");
        let type_pos = pos + needle.len();
        assert_eq!(
            u32::from_le_bytes(header_bytes[type_pos..type_pos + 4].try_into().unwrap()),
            4
        );
        let mut f = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(&bad_out_type)
            .unwrap();
        f.seek(SeekFrom::Start(type_pos as u64)).unwrap();
        f.write_all(&5u32.to_le_bytes()).unwrap();
    }
    assert_rejected("sv.output_size as INT32", &bad_out_type);

    // Helper: inject an extra u32 KV entry right after the 24-byte GGUF preamble and increment n_kv.
    let write_with_injected_u32_kv = |out_path: &Path, key: &str, val: u32| {
        let mut f = File::create(out_path).unwrap();
        let mut preamble = header_bytes[..24].to_vec();
        let old_nkv = u64::from_le_bytes(preamble[16..24].try_into().unwrap());
        preamble[16..24].copy_from_slice(&(old_nkv + 1).to_le_bytes());
        f.write_all(&preamble).unwrap();
        f.write_all(&(key.len() as u64).to_le_bytes()).unwrap();
        f.write_all(key.as_bytes()).unwrap();
        f.write_all(&4u32.to_le_bytes()).unwrap(); // UINT32
        f.write_all(&val.to_le_bytes()).unwrap();
        // Copy remainder of original file (sufficient to parse all KV & tensor table).
        f.write_all(&header_bytes[24..]).unwrap();
        // Pad to full_size so rejection is strictly due to the KV anomaly, not truncation.
        f.set_len(full_size + 4096).unwrap();
    };

    // 5. `sv.blank_id` twice
    let dup_blank = dir.path().join("dup_blank_id.gguf");
    write_with_injected_u32_kv(&dup_blank, "sv.blank_id", 0);
    assert_rejected("duplicate sv.blank_id", &dup_blank);

    // 6. `general.alignment` = 3
    let bad_align = dir.path().join("bad_alignment_3.gguf");
    write_with_injected_u32_kv(&bad_align, "general.alignment", 3);
    assert_rejected("general.alignment = 3", &bad_align);
}

fn f16_to_f32(h: u16) -> f32 {
    let sign = ((h >> 15) as u32) << 31;
    let exp = ((h >> 10) & 0x1f) as u32;
    let frac = (h & 0x3ff) as u32;
    if exp == 0 {
        if frac == 0 {
            f32::from_bits(sign)
        } else {
            let mut f = frac;
            let mut e = 127i32 - 14;
            while (f & 0x400) == 0 {
                f <<= 1;
                e -= 1;
            }
            f &= 0x3ff;
            f32::from_bits(sign | ((e as u32) << 23) | (f << 13))
        }
    } else if exp == 31 {
        f32::from_bits(sign | (0xff << 23) | (frac << 13))
    } else {
        f32::from_bits(sign | ((exp + 127 - 15) << 23) | (frac << 13))
    }
}

fn f32_to_f16(v: f32) -> u16 {
    let bits = v.to_bits();
    let sign = ((bits >> 16) & 0x8000) as u16;
    let exp = ((bits >> 23) & 0xff) as i32 - 127 + 15;
    let frac = bits & 0x7f_ffff;
    if exp <= 0 {
        if exp < -10 {
            return sign;
        }
        let m = (frac | 0x80_0000) >> (1 - exp);
        sign | (((m + 0x1000) >> 13) as u16)
    } else if exp >= 31 {
        sign | 0x7c00
    } else {
        sign | ((exp as u16) << 10) | (((frac + 0x1000) >> 13) as u16)
    }
}

fn dequant_q8_0(src: &[u8], n_elems: usize) -> Vec<f32> {
    let n_blocks = n_elems / 32;
    let mut out = Vec::with_capacity(n_elems);
    for b in 0..n_blocks {
        let blk = &src[b * 34..(b + 1) * 34];
        let scale = f16_to_f32(u16::from_le_bytes([blk[0], blk[1]]));
        for &q in &blk[2..34] {
            out.push((q as i8) as f32 * scale);
        }
    }
    out
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_matrix_weight_types_q8_f16_f32_all_run() {
    use std::io::{Read, Seek, SeekFrom};

    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let zh = make_wav_pcm16(&samples_dir.join("zh.wav"));
    let dir = tempfile::tempdir().unwrap();
    let copy_path = dir.path().join("mixed_matrix_types.gguf");
    fs::copy(&model, &copy_path).unwrap();

    // Parse header offsets in copy_path to rewrite:
    // - encoder.encoders0.0.self_attn.linear_q_k_v.weight [560, 1536]: F32 -> F16 (in-place)
    // - encoder.encoders0.0.self_attn.linear_out.weight   [512, 512]:  Q8_0 -> F16 (appended)
    // - encoder.encoders.0.self_attn.linear_out.weight    [512, 512]:  Q8_0 -> F32 (appended)
    // Remaining matrix weights stay Q8_0 (and real file already tests encoders0.0 qkv as F32).
    let header_len: usize = 422_250;
    let data_offset: u64 = 422_272;
    let mut header = vec![0u8; header_len];
    let mut f = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(&copy_path)
        .unwrap();
    f.read_exact(&mut header).unwrap();
    let mut end_rel = f.metadata().unwrap().len() - data_offset;
    let align_up_32 = |v: u64| (v + 31) & !31;

    let find_meta_pos = |name: &[u8]| -> (usize, u32, u64) {
        let pos = header
            .windows(name.len())
            .position(|w| w == name)
            .expect("tensor name in header");
        // After name bytes: ndims(4) + 2*u64(16) + type(4) + rel_offset(8)
        let type_pos = pos + name.len() + 4 + 16;
        let gtype = u32::from_le_bytes(header[type_pos..type_pos + 4].try_into().unwrap());
        let rel = u64::from_le_bytes(header[type_pos + 4..type_pos + 12].try_into().unwrap());
        (type_pos, gtype, rel)
    };

    // 1. encoders0.0 qkv: F32 -> F16 (in-place, smaller than F32)
    {
        let (type_pos, gtype, rel) =
            find_meta_pos(b"encoder.encoders0.0.self_attn.linear_q_k_v.weight");
        assert_eq!(gtype, 0);
        let n_elems = 560 * 1536;
        let mut raw = vec![0u8; n_elems * 4];
        f.seek(SeekFrom::Start(data_offset + rel)).unwrap();
        f.read_exact(&mut raw).unwrap();
        let mut f16_bytes = Vec::with_capacity(n_elems * 2);
        for &chunk in raw.as_chunks::<4>().0 {
            let v = f32::from_le_bytes(chunk);
            f16_bytes.extend_from_slice(&f32_to_f16(v).to_le_bytes());
        }
        f.seek(SeekFrom::Start(data_offset + rel)).unwrap();
        f.write_all(&f16_bytes).unwrap();
        f.seek(SeekFrom::Start(type_pos as u64)).unwrap();
        f.write_all(&1u32.to_le_bytes()).unwrap(); // GGML_TYPE_F16
    }

    // 2. encoders0.0 linear_out: Q8_0 -> F16 (appended at aligned EOF)
    {
        let (type_pos, gtype, rel) =
            find_meta_pos(b"encoder.encoders0.0.self_attn.linear_out.weight");
        assert_eq!(gtype, 8);
        let n_elems = 512 * 512;
        let mut raw = vec![0u8; (n_elems / 32) * 34];
        f.seek(SeekFrom::Start(data_offset + rel)).unwrap();
        f.read_exact(&mut raw).unwrap();
        let f32_vals = dequant_q8_0(&raw, n_elems);
        let mut f16_bytes = Vec::with_capacity(n_elems * 2);
        for v in f32_vals {
            f16_bytes.extend_from_slice(&f32_to_f16(v).to_le_bytes());
        }
        end_rel = align_up_32(end_rel);
        f.seek(SeekFrom::Start(data_offset + end_rel)).unwrap();
        f.write_all(&f16_bytes).unwrap();
        f.seek(SeekFrom::Start(type_pos as u64)).unwrap();
        f.write_all(&1u32.to_le_bytes()).unwrap(); // GGML_TYPE_F16
        f.write_all(&end_rel.to_le_bytes()).unwrap();
        end_rel += f16_bytes.len() as u64;
    }

    // 3. encoders.0 linear_out: Q8_0 -> F32 (appended at aligned EOF)
    {
        let (type_pos, gtype, rel) =
            find_meta_pos(b"encoder.encoders.0.self_attn.linear_out.weight");
        assert_eq!(gtype, 8);
        let n_elems = 512 * 512;
        let mut raw = vec![0u8; (n_elems / 32) * 34];
        f.seek(SeekFrom::Start(data_offset + rel)).unwrap();
        f.read_exact(&mut raw).unwrap();
        let f32_vals = dequant_q8_0(&raw, n_elems);
        let mut f32_bytes = Vec::with_capacity(n_elems * 4);
        for v in f32_vals {
            f32_bytes.extend_from_slice(&v.to_le_bytes());
        }
        end_rel = align_up_32(end_rel);
        f.seek(SeekFrom::Start(data_offset + end_rel)).unwrap();
        f.write_all(&f32_bytes).unwrap();
        f.seek(SeekFrom::Start(type_pos as u64)).unwrap();
        f.write_all(&0u32.to_le_bytes()).unwrap(); // GGML_TYPE_F32
        f.write_all(&end_rel.to_le_bytes()).unwrap();
    }
    drop(f);

    let info = check_model(&copy_path).expect("mixed Q8_0/F16/F32 matrix model must pass check_model");
    assert_eq!(info.structure_id, STRUCTURE_ID);
    let mut rec = Recognizer::open(&copy_path).expect("mixed matrix model must open");
    let cancel = AtomicBool::new(false);
    let text = rec.transcribe(&zh, &cancel).expect("mixed matrix model must transcribe");
    assert_eq!(text, "开饭时间早上9点至下午5点。");
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_session_no_updates_after_cancel_or_finish_and_finish_twice() {
    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let zh = make_wav_pcm16(&samples_dir.join("zh.wav"));
    let mut rec = Recognizer::open_with_threads(&model, 1).expect("open 1t");

    // 1. Cancel during callback: cancel waits for that one callback, then 0 callbacks & poll()==None.
    let in_first_cb = Arc::new(AtomicBool::new(false));
    let cb_done = Arc::new(AtomicBool::new(false));
    let cancelled_at = Arc::new(AtomicBool::new(false));
    let leaked_after_cancel = Arc::new(std::sync::atomic::AtomicUsize::new(0));

    let in_first_cb_c = Arc::clone(&in_first_cb);
    let cb_done_c = Arc::clone(&cb_done);
    let cancelled_at_c = Arc::clone(&cancelled_at);
    let leaked_c = Arc::clone(&leaked_after_cancel);

    let mut sess = Session::with_callback(rec, move |_u| {
        if cancelled_at_c.load(Ordering::Acquire) {
            leaked_c.fetch_add(1, Ordering::Relaxed);
            return;
        }
        if !in_first_cb_c.swap(true, Ordering::AcqRel) {
            thread::sleep(Duration::from_millis(60));
            cb_done_c.store(true, Ordering::Release);
        }
    });

    // Push 10 s of audio so there would be ~50 periodic updates if not stopped.
    let silence_10s = vec![0i16; SAMPLE_RATE * 10];
    sess.push(&silence_10s);
    let wait_start = Instant::now();
    while !in_first_cb.load(Ordering::Acquire) {
        assert!(wait_start.elapsed() < Duration::from_secs(2), "first callback never fired");
        thread::sleep(Duration::from_millis(2));
    }
    sess.cancel();
    // cancel() MUST have waited for the in-flight first callback to finish.
    assert!(cb_done.load(Ordering::Acquire), "cancel returned before active callback finished");
    cancelled_at.store(true, Ordering::Release);
    assert!(sess.poll().is_none(), "poll() must return None after cancel()");
    // Wait briefly to ensure worker emits no further updates after cancel() returned.
    thread::sleep(Duration::from_millis(50));
    rec = sess.into_recognizer();
    assert_eq!(
        leaked_after_cancel.load(Ordering::Relaxed),
        0,
        "no callback may fire after cancel() returns"
    );

    // 2. Finish twice returns the same final text, and poll() returns None after finish().
    let finished_flag = Arc::new(AtomicBool::new(false));
    let leaked_after_finish = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let ff = Arc::clone(&finished_flag);
    let lf = Arc::clone(&leaked_after_finish);
    let mut sess2 = Session::with_callback(rec, move |_u| {
        if ff.load(Ordering::Acquire) {
            lf.fetch_add(1, Ordering::Relaxed);
        }
    });
    for chunk in zh.chunks(FRAME_SAMPLES) {
        sess2.push(chunk);
    }
    let r1 = sess2.finish().expect("first finish");
    finished_flag.store(true, Ordering::Release);
    assert!(!r1.is_empty());
    assert!(sess2.poll().is_none(), "poll() must return None after finish()");
    let r2 = sess2.finish().expect("second finish");
    assert_eq!(r1, r2, "second finish() must return the same final text");
    assert_eq!(leaked_after_finish.load(Ordering::Relaxed), 0);
    rec = sess2.into_recognizer();

    // 3. Cancel during an in-flight recognition pass (no callback running) returns immediately
    // without waiting for the pass to complete.
    let mut long_clip = Vec::with_capacity(SAMPLE_RATE * 16);
    for _ in 0..3 {
        long_clip.extend_from_slice(&zh);
    }
    let sess3 = Session::new(rec);
    sess3.push(&long_clip);
    thread::sleep(Duration::from_millis(40));
    let t_cancel = Instant::now();
    sess3.cancel();
    let cancel_return_dt = t_cancel.elapsed();
    assert!(
        cancel_return_dt < Duration::from_millis(25),
        "cancel() must not wait for a recognition pass, took {cancel_return_dt:?}"
    );
    let _rec = sess3.into_recognizer();
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_c_api_handles_double_close_close_during_finish_and_callbacks() {
    use keytao_speech::c_api::{
        KeytaoSpeechRecognizer, KeytaoSpeechUpdate, keytao_speech_cancel, keytao_speech_close,
        keytao_speech_open, keytao_speech_session_finish, keytao_speech_session_push,
        keytao_speech_session_start, keytao_speech_string_free, keytao_speech_transcribe,
    };
    use std::ffi::{CStr, CString, c_char, c_void};

    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let zh = make_wav_pcm16(&samples_dir.join("zh.wav"));
    let c_model = CString::new(model.to_str().unwrap()).unwrap();
    let mut err = [0 as c_char; 256];

    // 1. Handle value is a small integer ID (never a heap address), double close & use-after-close are safe.
    unsafe {
        let h = keytao_speech_open(c_model.as_ptr(), err.as_mut_ptr(), err.len());
        assert!(!h.is_null(), "open failed: {:?}", CStr::from_ptr(err.as_ptr()));
        assert!(h.addr() < 1_000_000, "handle must be table ID, not heap address: {:#x}", h.addr());
        let txt = keytao_speech_transcribe(h, zh.as_ptr(), zh.len(), err.as_mut_ptr(), err.len());
        assert!(!txt.is_null());
        assert_eq!(CStr::from_ptr(txt).to_str().unwrap(), "开饭时间早上9点至下午5点。");
        keytao_speech_string_free(txt);

        keytao_speech_close(h);
        keytao_speech_close(h); // double close: must be safe no-op
        assert!(
            keytao_speech_transcribe(h, zh.as_ptr(), zh.len(), err.as_mut_ptr(), err.len())
                .is_null(),
            "transcribe on closed handle must fail safely"
        );
    }

    // 2. cancel during waiting finish aborts finish in < 100 ms.
    unsafe {
        let h = keytao_speech_open(c_model.as_ptr(), err.as_mut_ptr(), err.len());
        assert!(!h.is_null());
        assert_eq!(
            keytao_speech_session_start(h, None, std::ptr::null_mut(), None, err.as_mut_ptr(), err.len()),
            0
        );
        let mut long_clip = Vec::with_capacity(SAMPLE_RATE * 20);
        for _ in 0..3 {
            long_clip.extend_from_slice(&zh);
        }
        keytao_speech_session_push(h, long_clip.as_ptr(), long_clip.len());
        let h_id = h.addr();
        let t_fin = thread::spawn(move || {
            let mut e = [0 as c_char; 256];
            let p = keytao_speech_session_finish(
                std::ptr::without_provenance_mut(h_id),
                e.as_mut_ptr(),
                e.len(),
            );
            let msg = CStr::from_ptr(e.as_ptr()).to_string_lossy().into_owned();
            (p.is_null(), msg)
        });
        thread::sleep(Duration::from_millis(40));
        let t0 = Instant::now();
        keytao_speech_cancel(h);
        let (is_null, msg) = t_fin.join().unwrap();
        let dt = t0.elapsed();
        assert!(is_null, "cancelled finish must return NULL");
        assert!(msg.contains("cancelled"), "expected cancelled error, got: {msg}");
        assert!(dt < Duration::from_millis(150), "cancel took {dt:?} to abort waiting finish");
        keytao_speech_close(h);
    }

    // 3. close during waiting finish aborts finish safely without UAF.
    unsafe {
        let h = keytao_speech_open(c_model.as_ptr(), err.as_mut_ptr(), err.len());
        assert!(!h.is_null());
        assert_eq!(
            keytao_speech_session_start(h, None, std::ptr::null_mut(), None, err.as_mut_ptr(), err.len()),
            0
        );
        let mut long_clip = Vec::with_capacity(SAMPLE_RATE * 20);
        for _ in 0..3 {
            long_clip.extend_from_slice(&zh);
        }
        keytao_speech_session_push(h, long_clip.as_ptr(), long_clip.len());
        let h_id = h.addr();
        let t_fin = thread::spawn(move || {
            let mut e = [0 as c_char; 256];
            let p = keytao_speech_session_finish(
                std::ptr::without_provenance_mut(h_id),
                e.as_mut_ptr(),
                e.len(),
            );
            p.is_null()
        });
        thread::sleep(Duration::from_millis(40));
        keytao_speech_close(h);
        assert!(t_fin.join().unwrap(), "close during finish must end finish cleanly");
    }

    // 4. Calls from inside callback:
    //    - finish / transcribe / start return error (no self-join / panic / deadlock)
    //    - push / cancel work without deadlocking
    struct CbState {
        handle_id: usize,
        done: AtomicBool,
        finish_errored: AtomicBool,
        transcribe_errored: AtomicBool,
        start_errored: AtomicBool,
        finish_err: Mutex<String>,
        transcribe_err: Mutex<String>,
        start_err: Mutex<String>,
        mode: u8, // 0 = check errors + push + cancel; 1 = close from callback; 2 = push while main calls start
    }
    unsafe extern "C" fn reentrant_cb(_u: *const KeytaoSpeechUpdate, ud: *mut c_void) {
        let st = unsafe { &*(ud as *const CbState) };
        let h: *mut KeytaoSpeechRecognizer = std::ptr::without_provenance_mut(st.handle_id);
        let mut e = [0 as c_char; 128];
        if st.mode == 0 {
            if st.done.swap(true, Ordering::AcqRel) {
                return;
            }
            let r_fin = unsafe { keytao_speech_session_finish(h, e.as_mut_ptr(), e.len()) };
            st.finish_errored.store(r_fin.is_null(), Ordering::Release);
            *st.finish_err.lock().unwrap() =
                unsafe { CStr::from_ptr(e.as_ptr()) }.to_string_lossy().into_owned();
            e.fill(0);
            let r_tr = unsafe {
                keytao_speech_transcribe(h, std::ptr::null(), 0, e.as_mut_ptr(), e.len())
            };
            st.transcribe_errored.store(r_tr.is_null(), Ordering::Release);
            *st.transcribe_err.lock().unwrap() =
                unsafe { CStr::from_ptr(e.as_ptr()) }.to_string_lossy().into_owned();
            e.fill(0);
            let r_st = unsafe {
                keytao_speech_session_start(h, None, std::ptr::null_mut(), None, e.as_mut_ptr(), e.len())
            };
            st.start_errored.store(r_st != 0, Ordering::Release);
            *st.start_err.lock().unwrap() =
                unsafe { CStr::from_ptr(e.as_ptr()) }.to_string_lossy().into_owned();
            let extra = [0i16; 320];
            unsafe {
                keytao_speech_session_push(h, extra.as_ptr(), extra.len());
                keytao_speech_cancel(h);
            }
        } else if st.mode == 1 {
            if st.done.swap(true, Ordering::AcqRel) {
                return;
            }
            unsafe {
                keytao_speech_close(h);
            }
        } else if st.mode == 2 {
            st.done.store(true, Ordering::Release);
            thread::sleep(Duration::from_millis(30));
            let extra = [0i16; 320];
            unsafe {
                keytao_speech_session_push(h, extra.as_ptr(), extra.len());
            }
        }
    }

    // 4a: finish/transcribe/start error + exact error text + post-callback handle usability
    unsafe {
        let h = keytao_speech_open(c_model.as_ptr(), err.as_mut_ptr(), err.len());
        assert!(!h.is_null());
        let cb_state = Box::new(CbState {
            handle_id: h.addr(),
            done: AtomicBool::new(false),
            finish_errored: AtomicBool::new(false),
            transcribe_errored: AtomicBool::new(false),
            start_errored: AtomicBool::new(false),
            finish_err: Mutex::new(String::new()),
            transcribe_err: Mutex::new(String::new()),
            start_err: Mutex::new(String::new()),
            mode: 0,
        });
        let ud = (&*cb_state as *const CbState) as *mut c_void;
        assert_eq!(
            keytao_speech_session_start(h, Some(reentrant_cb), ud, None, err.as_mut_ptr(), err.len()),
            0
        );
        let silence = vec![0i16; SAMPLE_RATE];
        keytao_speech_session_push(h, silence.as_ptr(), silence.len());
        let t0 = Instant::now();
        while !cb_state.done.load(Ordering::Acquire) {
            assert!(t0.elapsed() < Duration::from_secs(2));
            thread::sleep(Duration::from_millis(5));
        }
        // Reclaim handle after callback-cancel and verify exact error texts & handle usability.
        keytao_speech_cancel(h);
        assert!(cb_state.finish_errored.load(Ordering::Acquire));
        assert!(cb_state.transcribe_errored.load(Ordering::Acquire));
        assert!(cb_state.start_errored.load(Ordering::Acquire));
        let fin_msg = cb_state.finish_err.lock().unwrap().clone();
        let tr_msg = cb_state.transcribe_err.lock().unwrap().clone();
        let st_msg = cb_state.start_err.lock().unwrap().clone();
        assert!(
            fin_msg.contains("cannot call finish from inside update callback"),
            "unexpected callback finish error: {fin_msg:?}"
        );
        assert!(
            tr_msg.contains("cannot call transcribe from inside update callback"),
            "unexpected callback transcribe error: {tr_msg:?}"
        );
        assert!(
            st_msg.contains("cannot call start from inside update callback"),
            "unexpected callback start error: {st_msg:?}"
        );
        // Handle must remain usable afterwards (not stuck in Busy).
        err.fill(0);
        let after = keytao_speech_transcribe(h, zh.as_ptr(), zh.len(), err.as_mut_ptr(), err.len());
        assert!(
            !after.is_null(),
            "handle must stay usable after callback re-entrancy errors; err={:?}",
            CStr::from_ptr(err.as_ptr())
        );
        assert_eq!(CStr::from_ptr(after).to_str().unwrap(), "开饭时间早上9点至下午5点。");
        keytao_speech_string_free(after);
        keytao_speech_close(h);
    }

    // 4b: close from inside callback (must not self-join or panic)
    unsafe {
        let h = keytao_speech_open(c_model.as_ptr(), err.as_mut_ptr(), err.len());
        assert!(!h.is_null());
        let cb_state = Box::new(CbState {
            handle_id: h.addr(),
            done: AtomicBool::new(false),
            finish_errored: AtomicBool::new(false),
            transcribe_errored: AtomicBool::new(false),
            start_errored: AtomicBool::new(false),
            finish_err: Mutex::new(String::new()),
            transcribe_err: Mutex::new(String::new()),
            start_err: Mutex::new(String::new()),
            mode: 1,
        });
        let ud = (&*cb_state as *const CbState) as *mut c_void;
        assert_eq!(
            keytao_speech_session_start(h, Some(reentrant_cb), ud, None, err.as_mut_ptr(), err.len()),
            0
        );
        let silence = vec![0i16; SAMPLE_RATE];
        keytao_speech_session_push(h, silence.as_ptr(), silence.len());
        let t0 = Instant::now();
        while !cb_state.done.load(Ordering::Acquire) {
            assert!(t0.elapsed() < Duration::from_secs(2));
            thread::sleep(Duration::from_millis(5));
        }
        // Wait briefly for detached worker thread to finish returning from callback before dropping cb_state.
        thread::sleep(Duration::from_millis(40));
        // Handle was closed inside callback, so further calls fail cleanly.
        assert!(keytao_speech_session_finish(h, err.as_mut_ptr(), err.len()).is_null());
    }

    // 4c: callback calling push while main thread calls start (previously AB-BA deadlock)
    unsafe {
        let h = keytao_speech_open(c_model.as_ptr(), err.as_mut_ptr(), err.len());
        assert!(!h.is_null());
        let cb_state = Box::new(CbState {
            handle_id: h.addr(),
            done: AtomicBool::new(false),
            finish_errored: AtomicBool::new(false),
            transcribe_errored: AtomicBool::new(false),
            start_errored: AtomicBool::new(false),
            finish_err: Mutex::new(String::new()),
            transcribe_err: Mutex::new(String::new()),
            start_err: Mutex::new(String::new()),
            mode: 2,
        });
        let ud = (&*cb_state as *const CbState) as *mut c_void;
        assert_eq!(
            keytao_speech_session_start(h, Some(reentrant_cb), ud, None, err.as_mut_ptr(), err.len()),
            0
        );
        let silence = vec![0i16; SAMPLE_RATE * 2];
        keytao_speech_session_push(h, silence.as_ptr(), silence.len());
        let t0 = Instant::now();
        while !cb_state.done.load(Ordering::Acquire) {
            assert!(t0.elapsed() < Duration::from_secs(2));
            thread::sleep(Duration::from_millis(2));
        }
        // While callback is sleeping then calling push(), replace session via start().
        assert_eq!(
            keytao_speech_session_start(h, None, std::ptr::null_mut(), None, err.as_mut_ptr(), err.len()),
            0
        );
        keytao_speech_close(h);
    }

    // 5. UI-lock contention: main thread holds a lock that the callback also takes, then calls
    //    cancel() or close(). Both must return within ~200 ms (never hang) and allow the single
    //    in-flight callback to finish once the caller unlocks.
    struct UiLockState {
        ui_lock: Mutex<u64>,
        entered: AtomicBool,
        completed: std::sync::atomic::AtomicUsize,
    }
    unsafe extern "C" fn ui_lock_cb(_u: *const KeytaoSpeechUpdate, ud: *mut c_void) {
        let st = unsafe { &*(ud as *const UiLockState) };
        st.entered.store(true, Ordering::Release);
        let _g = st.ui_lock.lock().unwrap();
        st.completed.fetch_add(1, Ordering::AcqRel);
    }

    for test_close in [false, true] {
        unsafe {
            let h = keytao_speech_open(c_model.as_ptr(), err.as_mut_ptr(), err.len());
            assert!(!h.is_null());
            let st = Box::new(UiLockState {
                ui_lock: Mutex::new(1),
                entered: AtomicBool::new(false),
                completed: std::sync::atomic::AtomicUsize::new(0),
            });
            let ud = (&*st as *const UiLockState) as *mut c_void;
            assert_eq!(
                keytao_speech_session_start(h, Some(ui_lock_cb), ud, None, err.as_mut_ptr(), err.len()),
                0
            );

            // Lock UI mutex BEFORE pushing audio so the first callback blocks on ui_lock.
            let guard = st.ui_lock.lock().unwrap();
            let silence = vec![0i16; SAMPLE_RATE * 2];
            keytao_speech_session_push(h, silence.as_ptr(), silence.len());
            let w0 = Instant::now();
            while !st.entered.load(Ordering::Acquire) {
                assert!(w0.elapsed() < Duration::from_secs(2), "ui_lock_cb never entered");
                thread::sleep(Duration::from_millis(2));
            }
            thread::sleep(Duration::from_millis(10));

            let t0 = Instant::now();
            if test_close {
                keytao_speech_close(h);
            } else {
                keytao_speech_cancel(h);
            }
            let dt = t0.elapsed();
            assert!(
                dt >= Duration::from_millis(180) && dt < Duration::from_millis(500),
                "test_close={test_close}: expected ~200 ms bounded wait, got {dt:?}"
            );

            // Release UI lock so the single late callback can finish cleanly; no further updates fire.
            drop(guard);
            let w1 = Instant::now();
            while st.completed.load(Ordering::Acquire) == 0 {
                assert!(w1.elapsed() < Duration::from_secs(2), "late callback never completed");
                thread::sleep(Duration::from_millis(2));
            }
            thread::sleep(Duration::from_millis(40));
            assert_eq!(
                st.completed.load(Ordering::Acquire),
                1,
                "test_close={test_close}: at most one late callback may run"
            );
            if !test_close {
                keytao_speech_close(h);
            }
        }
    }

    // 6. user_data release callback lifecycle across finish, cancel, close, replaced session,
    //    null callback, failed start, UI-lock 200 ms timeout, and worker panic.
    use std::sync::atomic::AtomicUsize;

    struct RelCtx {
        ui_lock: Mutex<u64>,
        entered: AtomicBool,
        in_cb: AtomicBool,
        overlap_detected: AtomicBool,
        cb_calls: AtomicUsize,
        rel_calls: Arc<AtomicUsize>,
        rel_while_in_cb: Arc<AtomicBool>,
        block_on_ui_lock: bool,
    }
    unsafe extern "C" fn rel_update_cb(_u: *const KeytaoSpeechUpdate, ud: *mut c_void) {
        let ctx = unsafe { &*(ud as *const RelCtx) };
        ctx.in_cb.store(true, Ordering::Release);
        ctx.entered.store(true, Ordering::Release);
        ctx.cb_calls.fetch_add(1, Ordering::AcqRel);
        if ctx.block_on_ui_lock {
            let _g = ctx.ui_lock.lock().unwrap();
        }
        ctx.in_cb.store(false, Ordering::Release);
    }
    unsafe extern "C" fn rel_free_cb(ud: *mut c_void) {
        let ctx = unsafe { Box::from_raw(ud as *mut RelCtx) };
        if ctx.in_cb.load(Ordering::Acquire) {
            ctx.rel_while_in_cb.store(true, Ordering::Release);
            ctx.overlap_detected.store(true, Ordering::Release);
        }
        ctx.rel_calls.fetch_add(1, Ordering::AcqRel);
        // Box<RelCtx> is freed here.
    }

    let make_ctx = |block_on_ui_lock: bool| -> (*mut c_void, Arc<AtomicUsize>, Arc<AtomicBool>) {
        let rel_calls = Arc::new(AtomicUsize::new(0));
        let rel_while_in_cb = Arc::new(AtomicBool::new(false));
        let b = Box::new(RelCtx {
            ui_lock: Mutex::new(0),
            entered: AtomicBool::new(false),
            in_cb: AtomicBool::new(false),
            overlap_detected: AtomicBool::new(false),
            cb_calls: AtomicUsize::new(0),
            rel_calls: Arc::clone(&rel_calls),
            rel_while_in_cb: Arc::clone(&rel_while_in_cb),
            block_on_ui_lock,
        });
        (Box::into_raw(b).cast(), rel_calls, rel_while_in_cb)
    };

    unsafe {
        let h = keytao_speech_open(c_model.as_ptr(), err.as_mut_ptr(), err.len());
        assert!(!h.is_null());

        // 6a: finish calls release once
        let (ud, rc, ov) = make_ctx(false);
        assert_eq!(keytao_speech_session_start(h, Some(rel_update_cb), ud, Some(rel_free_cb), err.as_mut_ptr(), err.len()), 0);
        let sil = vec![0i16; SAMPLE_RATE / 2];
        keytao_speech_session_push(h, sil.as_ptr(), sil.len());
        let fin = keytao_speech_session_finish(h, err.as_mut_ptr(), err.len());
        assert!(!fin.is_null());
        keytao_speech_string_free(fin);
        assert_eq!(rc.load(Ordering::Acquire), 1, "finish must call release once");
        assert!(!ov.load(Ordering::Acquire));

        // 6b: callback == NULL with release != NULL calls release once
        let (ud, rc, _) = make_ctx(false);
        assert_eq!(keytao_speech_session_start(h, None, ud, Some(rel_free_cb), err.as_mut_ptr(), err.len()), 0);
        let fin = keytao_speech_session_finish(h, err.as_mut_ptr(), err.len());
        assert!(!fin.is_null());
        keytao_speech_string_free(fin);
        assert_eq!(rc.load(Ordering::Acquire), 1, "null callback with release must still release once");

        // 6c: replaced session releases old user_data once, then cancel releases new one once
        let (ud1, rc1, ov1) = make_ctx(false);
        let (ud2, rc2, ov2) = make_ctx(false);
        assert_eq!(keytao_speech_session_start(h, Some(rel_update_cb), ud1, Some(rel_free_cb), err.as_mut_ptr(), err.len()), 0);
        assert_eq!(keytao_speech_session_start(h, Some(rel_update_cb), ud2, Some(rel_free_cb), err.as_mut_ptr(), err.len()), 0);
        assert_eq!(rc1.load(Ordering::Acquire), 1, "replaced session must release previous user_data");
        assert!(!ov1.load(Ordering::Acquire));
        keytao_speech_cancel(h);
        let w0 = Instant::now();
        while rc2.load(Ordering::Acquire) == 0 {
            assert!(w0.elapsed() < Duration::from_secs(2));
            thread::sleep(Duration::from_millis(2));
        }
        assert_eq!(rc2.load(Ordering::Acquire), 1, "cancel must release user_data once");
        assert!(!ov2.load(Ordering::Acquire));

        // 6d: close while callback is blocked on ui_lock (200 ms timeout) does NOT release until
        //     caller unlocks and callback returns!
        let (ud_uaf, rc_uaf, ov_uaf) = make_ctx(true);
        let ctx_ref = &*(ud_uaf as *const RelCtx);
        assert_eq!(keytao_speech_session_start(h, Some(rel_update_cb), ud_uaf, Some(rel_free_cb), err.as_mut_ptr(), err.len()), 0);
        let lock_guard = ctx_ref.ui_lock.lock().unwrap();
        let sil2 = vec![0i16; SAMPLE_RATE * 2];
        keytao_speech_session_push(h, sil2.as_ptr(), sil2.len());
        let w0 = Instant::now();
        while !ctx_ref.entered.load(Ordering::Acquire) {
            assert!(w0.elapsed() < Duration::from_secs(2));
            thread::sleep(Duration::from_millis(2));
        }
        thread::sleep(Duration::from_millis(10));
        keytao_speech_close(h);
        assert_eq!(rc_uaf.load(Ordering::Acquire), 0, "release must NOT fire while callback is still blocked");
        // Unlocking lets callback finish and drop Box<RelCtx> in release.
        drop(lock_guard);
        let w1 = Instant::now();
        while rc_uaf.load(Ordering::Acquire) == 0 {
            assert!(w1.elapsed() < Duration::from_secs(2));
            thread::sleep(Duration::from_millis(2));
        }
        assert_eq!(rc_uaf.load(Ordering::Acquire), 1, "release must fire once after blocked callback returns");
        assert!(!ov_uaf.load(Ordering::Acquire), "release must never run while callback runs");

        // 6e: failed start on closed handle must NOT call release
        let (ud_fail, rc_fail, _) = make_ctx(false);
        assert_eq!(keytao_speech_session_start(h, Some(rel_update_cb), ud_fail, Some(rel_free_cb), err.as_mut_ptr(), err.len()), -1);
        assert_eq!(rc_fail.load(Ordering::Acquire), 0, "failed start on closed handle must not call release");
        drop(Box::from_raw(ud_fail as *mut RelCtx));

        // 6f: worker panic (unwinding inside Session worker) drops callback guard after
        //     CallbackGuard clears in_callback, invoking release once without hanging drop().
        let rec_p = Recognizer::open(&model).expect("open for panic test");
        let (ud_p, rc_p, ov_p) = make_ctx(false);
        struct DropRel(*mut c_void);
        unsafe impl Send for DropRel {}
        impl Drop for DropRel {
            fn drop(&mut self) {
                unsafe { rel_free_cb(self.0) };
            }
        }
        let drop_rel = DropRel(ud_p);
        let sess_p = Session::with_callback(rec_p, move |_u| {
            let _keep = &drop_rel;
            panic!("intentional worker panic to test release drop");
        });
        sess_p.push(&sil);
        let w2 = Instant::now();
        while rc_p.load(Ordering::Acquire) == 0 {
            assert!(w2.elapsed() < Duration::from_secs(2));
            thread::sleep(Duration::from_millis(2));
        }
        assert_eq!(rc_p.load(Ordering::Acquire), 1, "worker panic must still call release once");
        assert!(!ov_p.load(Ordering::Acquire));
        let t_drop = Instant::now();
        drop(sess_p);
        assert!(t_drop.elapsed() < Duration::from_millis(150), "drop after worker panic must not wait 200 ms");
    }
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_quiet_speech_and_noise_rejection_matrix() {
    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let cancel = AtomicBool::new(false);

    let scale_pcm = |pcm: &[i16], factor: f32| -> Vec<i16> {
        pcm.iter()
            .map(|&s| ((s as f32 * factor).round()).clamp(-32768.0, 32767.0) as i16)
            .collect()
    };
    let white_rms = |secs: f32, target_rms: f32, seed: u32| -> Vec<i16> {
        let n = (secs * SAMPLE_RATE as f32) as usize;
        let mut x = seed;
        let amp = target_rms * 3.0f32.sqrt();
        (0..n)
            .map(|_| {
                x = x.wrapping_mul(1664525).wrapping_add(1013904223);
                let u = ((x >> 8) as f32 / 16777216.0) * 2.0 - 1.0;
                (u * amp * 32767.0).clamp(-32768.0, 32767.0) as i16
            })
            .collect()
    };
    let hum_rms = |secs: f32, freq: f32, target_rms: f32| -> Vec<i16> {
        let n = (secs * SAMPLE_RATE as f32) as usize;
        let amp = target_rms * 2.0f32.sqrt();
        (0..n)
            .map(|i| {
                let t = i as f32 / SAMPLE_RATE as f32;
                ((2.0 * std::f32::consts::PI * freq * t).sin() * amp * 32767.0)
                    .clamp(-32768.0, 32767.0) as i16
            })
            .collect()
    };
    let breath_rms = |secs: f32, target_rms: f32| -> Vec<i16> {
        let raw = white_rms(secs, 1.0, 0xCAFE_BABE);
        let mut y = 0.0f32;
        let mut out = Vec::with_capacity(raw.len());
        let mut sum_sq = 0.0f64;
        for (i, &s) in raw.iter().enumerate() {
            let x = s as f32 / 32768.0;
            y = 0.85 * y + 0.15 * x;
            let t = i as f32 / SAMPLE_RATE as f32;
            let env = (0.5 - 0.5 * (2.0 * std::f32::consts::PI * 0.4 * t).cos()).powf(1.5);
            let v = y * env;
            sum_sq += f64::from(v) * f64::from(v);
            out.push(v);
        }
        let cur_rms = (sum_sq / out.len() as f64).sqrt() as f32;
        let g = if cur_rms > 1e-6 { target_rms / cur_rms } else { 0.0 };
        out.into_iter()
            .map(|v| (v * g * 32767.0).clamp(-32768.0, 32767.0) as i16)
            .collect()
    };
    let mix_add = |a: &[i16], b: &[i16]| -> Vec<i16> {
        a.iter().zip(b.iter()).map(|(&x, &y)| x.saturating_add(y)).collect()
    };

    let mut rec = Recognizer::open(&model).expect("open");

    // 1. Quiet speech (100, 20, 10, 5, 2 %) + speech over white noise at 15 dB SNR + 5% with -60 dBFS room noise.
    for (name, needle) in [
        ("zh.wav", "时间早上9点至下午5点"),
        ("en.wav", "called for the boy and presented him with 50 pieces of"),
        ("yue.wav", "呢几个字都表达唔到"),
        ("ko.wav", "편할 거야"),
    ] {
        let pcm = make_wav_pcm16(&samples_dir.join(name));
        for pct in [100usize, 20, 10, 5, 2] {
            let scaled = scale_pcm(&pcm, pct as f32 / 100.0);
            let t_tr = rec.transcribe(&scaled, &cancel).unwrap();
            assert!(t_tr.contains(needle), "{name}@{pct}% transcribe got: {t_tr:?}");

            let mut sess = Session::new(rec);
            for chunk in scaled.chunks(FRAME_SAMPLES) {
                sess.push(chunk);
            }
            let t_se = sess.finish().unwrap();
            rec = sess.into_recognizer();
            assert!(t_se.contains(needle), "{name}@{pct}% session got: {t_se:?}");
        }

        // Speech over white noise at 15 dB SNR
        let sp_rms = keytao_speech::audio::rms_level(&pcm);
        let noise15 = white_rms(pcm.len() as f32 / SAMPLE_RATE as f32, sp_rms / 10.0f32.powf(15.0 / 20.0), 0x5555_1234);
        let mixed15 = mix_add(&pcm, &noise15);
        let t_tr15 = rec.transcribe(&mixed15, &cancel).unwrap();
        assert!(t_tr15.contains(needle), "{name}+15dB transcribe got: {t_tr15:?}");
        let mut sess = Session::new(rec);
        for chunk in mixed15.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        let t_se15 = sess.finish().unwrap();
        rec = sess.into_recognizer();
        assert!(t_se15.contains(needle), "{name}+15dB session got: {t_se15:?}");

        // 5% speech + -60 dBFS room noise in Session
        let scaled5 = scale_pcm(&pcm, 0.05);
        let room60 = white_rms(scaled5.len() as f32 / SAMPLE_RATE as f32, 0.001, 0x1357_2468);
        let mixed5 = mix_add(&scaled5, &room60);
        let mut sess = Session::new(rec);
        for chunk in mixed5.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        let t_se5 = sess.finish().unwrap();
        rec = sess.into_recognizer();
        assert!(t_se5.contains(needle), "{name}@5%+room60 session got: {t_se5:?}");
    }

    // 2. Noise rejection: white noise & 50/60 Hz hum up to RMS 0.06, breathing up to RMS 0.05, key clicks.
    let noise_cases: Vec<(&str, Vec<i16>)> = vec![
        ("white@0.015", white_rms(3.0, 0.015, 0x1111_2222)),
        ("white@0.060", white_rms(3.0, 0.060, 0x1111_2222)),
        ("hum50@0.020", hum_rms(3.0, 50.0, 0.020)),
        ("hum50@0.060", hum_rms(3.0, 50.0, 0.060)),
        ("hum60@0.020", hum_rms(3.0, 60.0, 0.020)),
        ("hum60@0.060", hum_rms(3.0, 60.0, 0.060)),
        ("breath@0.025", breath_rms(3.0, 0.025)),
        ("breath@0.050", breath_rms(3.0, 0.050)),
        ("clicks@0.1s", make_keyboard_clicks(3.0, 0.1)),
    ];
    for (label, pcm) in &noise_cases {
        let t_tr = rec.transcribe(pcm, &cancel).unwrap();
        assert_eq!(t_tr, "", "{label}: transcribe must return empty text, got {t_tr:?}");

        let heard_any = Arc::new(AtomicBool::new(false));
        let hc = Arc::clone(&heard_any);
        let mut sess = Session::with_callback(rec, move |u| {
            if u.heard {
                hc.store(true, Ordering::Relaxed);
            }
        });
        for chunk in pcm.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        let t_se = sess.finish().unwrap();
        rec = sess.into_recognizer();
        assert_eq!(t_se, "", "{label}: session must return empty text, got {t_se:?}");
        assert!(!heard_any.load(Ordering::Relaxed), "{label}: heard must remain false");
    }
}

fn char_edit_distance(a: &str, b: &str) -> usize {
    let av: Vec<char> = a.chars().collect();
    let bv: Vec<char> = b.chars().collect();
    let mut prev: Vec<usize> = (0..=bv.len()).collect();
    let mut curr = vec![0usize; bv.len() + 1];
    for (i, &ca) in av.iter().enumerate() {
        curr[0] = i + 1;
        for (j, &cb) in bv.iter().enumerate() {
            let cost = usize::from(ca != cb);
            curr[j + 1] = (prev[j + 1] + 1).min(curr[j] + 1).min(prev[j] + cost);
        }
        std::mem::swap(&mut prev, &mut curr);
    }
    prev[bv.len()]
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_session_matches_transcribe_across_noise_music_singing_and_review_cases() {
    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let cancel = AtomicBool::new(false);

    let scale_rms = |v: Vec<f32>, target: f32| -> Vec<i16> {
        let sq: f64 = v.iter().map(|&x| f64::from(x) * f64::from(x)).sum();
        let cur = (sq / v.len().max(1) as f64).sqrt() as f32;
        let g = if cur > 1e-9 { target / cur } else { 0.0 };
        v.into_iter()
            .map(|x| (x * g * 32767.0).clamp(-32768.0, 32767.0) as i16)
            .collect()
    };
    let scale_pcm = |pcm: &[i16], factor: f32| -> Vec<i16> {
        pcm.iter()
            .map(|&s| ((s as f32 * factor).round()).clamp(-32768.0, 32767.0) as i16)
            .collect()
    };
    let mix = |a: &[i16], b: &[i16]| -> Vec<i16> {
        a.iter()
            .enumerate()
            .map(|(i, &x)| x.saturating_add(b[i % b.len()]))
            .collect()
    };
    let make_white = |n: usize, rms: f32, mut seed: u32| -> Vec<i16> {
        let v: Vec<f32> = (0..n)
            .map(|_| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                ((seed >> 8) as f32 / 16777216.0) * 2.0 - 1.0
            })
            .collect();
        scale_rms(v, rms)
    };
    let make_music = |n: usize, rms: f32| -> Vec<i16> {
        let chords: [[f32; 4]; 4] = [
            [130.81, 261.63, 329.63, 392.00],
            [110.00, 220.00, 261.63, 329.63],
            [87.31, 174.61, 220.00, 261.63],
            [98.00, 196.00, 246.94, 293.66],
        ];
        let v: Vec<f32> = (0..n)
            .map(|i| {
                let t = i as f32 / SAMPLE_RATE as f32;
                let ch = &chords[((t / 1.5) as usize) % 4];
                let beat = 0.65 + 0.35 * (2.0 * std::f32::consts::PI * 2.0 * t).sin().abs();
                let mut s = 0.0f32;
                for &f in ch {
                    let p = 2.0 * std::f32::consts::PI * f * t;
                    s += p.sin() + 0.3 * (2.0 * p).sin() + 0.15 * (3.0 * p).sin();
                }
                let mel_f =
                    ch[2] * if ((t * 4.0) as usize).is_multiple_of(2) { 2.0 } else { 1.5 };
                s += 0.6 * (2.0 * std::f32::consts::PI * mel_f * t).sin();
                s * beat
            })
            .collect();
        scale_rms(v, rms)
    };
    let make_singing = |n: usize, rms: f32| -> Vec<i16> {
        let notes = [293.66f32, 329.63, 392.00, 349.23, 329.63, 293.66];
        let mut phase = 0.0f64;
        let v: Vec<f32> = (0..n)
            .map(|i| {
                let t = i as f32 / SAMPLE_RATE as f32;
                let f0 = notes[((t / 0.6) as usize) % notes.len()];
                let vib = 1.0 + 0.025 * (2.0 * std::f32::consts::PI * 5.5 * t).sin();
                phase += 2.0 * std::f64::consts::PI * f64::from(f0 * vib) / SAMPLE_RATE as f64;
                let p = phase as f32;
                let env = 0.75 + 0.25 * (2.0 * std::f32::consts::PI * 1.2 * t).sin();
                (p.sin() + 0.6 * (2.0 * p).sin() + 0.35 * (3.0 * p).sin() + 0.2 * (4.0 * p).sin())
                    * env
            })
            .collect();
        scale_rms(v, rms)
    };
    let make_applause = |n: usize, rms: f32| -> Vec<i16> {
        let mut x = 0xDEAD_BEEFu32;
        let mut buf = vec![0.0f32; n];
        let mut env = 0.0f32;
        let mut lp = 0.0f32;
        let mut hp_prev = 0.0f32;
        for slot in &mut buf {
            x = x.wrapping_mul(1664525).wrapping_add(1013904223);
            if (x >> 20) < 12 {
                env = (env + 0.9).min(2.5);
            }
            env *= 0.994;
            x = x.wrapping_mul(1664525).wrapping_add(1013904223);
            let u = ((x >> 8) as f32 / 16777216.0) * 2.0 - 1.0;
            lp = 0.55 * lp + 0.45 * u;
            let bp = lp - 0.85 * hp_prev;
            hp_prev = lp;
            *slot = bp * (0.25 + env);
        }
        scale_rms(buf, rms)
    };
    let make_vowel = |n: usize, rms: f32| -> Vec<i16> {
        let v: Vec<f32> = (0..n)
            .map(|i| {
                let t = i as f32 / SAMPLE_RATE as f32;
                let p = 2.0 * std::f32::consts::PI * 180.0 * t;
                p.sin() + 0.7 * (2.0 * p).sin() + 0.5 * (3.0 * p).sin() + 0.3 * (4.0 * p).sin()
            })
            .collect();
        scale_rms(v, rms)
    };
    let make_fan = |n: usize, rms: f32| -> Vec<i16> {
        let mut x = 0x51A7_1234u32;
        let mut y = 0.0f32;
        let v: Vec<f32> = (0..n)
            .map(|i| {
                x = x.wrapping_mul(1664525).wrapping_add(1013904223);
                let u = ((x >> 8) as f32 / 16777216.0) * 2.0 - 1.0;
                y = 0.75 * y + 0.25 * u;
                let t = i as f32 / SAMPLE_RATE as f32;
                y + 0.15 * (2.0 * std::f32::consts::PI * 120.0 * t).sin()
            })
            .collect();
        scale_rms(v, rms)
    };

    let mut rec_slot = Some(Recognizer::open(&model).expect("open"));
    let samples = [
        ("zh", make_wav_pcm16(&samples_dir.join("zh.wav"))),
        ("en", make_wav_pcm16(&samples_dir.join("en.wav"))),
        ("yue", make_wav_pcm16(&samples_dir.join("yue.wav"))),
        ("ko", make_wav_pcm16(&samples_dir.join("ko.wav"))),
    ];

    let mut failures: Vec<String> = Vec::new();
    let mut check_pair = |label: &str, pcm: &[i16], require_nonempty: bool| {
        let mut rec = rec_slot.take().expect("recognizer");
        let t_tr = rec.transcribe(pcm, &cancel).unwrap();
        let mut sess = Session::new(rec);
        for chunk in pcm.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        let t_se = sess.finish().unwrap();
        rec_slot = Some(sess.into_recognizer());
        let dist = char_edit_distance(
            &strip_punct_for_join_check(&t_tr),
            &strip_punct_for_join_check(&t_se),
        );
        println!("TABLE | {label:24} | d={dist} | tr={t_tr} || se={t_se}");
        if require_nonempty && (t_tr.is_empty() || t_se.is_empty()) {
            failures.push(format!("{label}: empty (tr={t_tr:?}, se={t_se:?})"));
        } else if dist > 1 {
            failures.push(format!("{label}: d={dist} (tr={t_tr:?}, se={t_se:?})"));
        }
    };

    for (name, pcm) in &samples {
        for pct in [100usize, 20, 10, 5, 2] {
            let sp = scale_pcm(pcm, pct as f32 / 100.0);
            check_pair(&format!("{name} {pct}% clean"), &sp, true);
        }
        for pct in [5usize, 2] {
            let sp = scale_pcm(pcm, pct as f32 / 100.0);
            let rm = make_white(sp.len(), 0.001, 0x1357_2468);
            check_pair(&format!("{name} {pct}% room-60dB"), &mix(&sp, &rm), true);
        }
        let sp_rms = keytao_speech::audio::rms_level(pcm);
        let n15 = make_white(pcm.len(), sp_rms / 10.0f32.powf(15.0 / 20.0), 0x5555_1234);
        check_pair(&format!("{name} 100% white+15dB"), &mix(pcm, &n15), true);

        for pct in [100usize, 20, 5] {
            let sp = scale_pcm(pcm, pct as f32 / 100.0);
            for mrms in [0.005f32, 0.015, 0.030] {
                let m = make_music(sp.len(), mrms);
                check_pair(&format!("{name} {pct}% mus@{mrms:.3}"), &mix(&sp, &m), true);
            }
            let sg = make_singing(sp.len(), 0.02);
            check_pair(&format!("{name} {pct}% sing@0.02"), &mix(&sp, &sg), true);
            let appl_rms = if pct == 5 { 0.003 } else { 0.015 };
            let ap = make_applause(sp.len(), appl_rms);
            check_pair(&format!("{name} {pct}% appl@{appl_rms:.3}"), &mix(&sp, &ap), true);
        }
    }

    // Review-specific cases: steady vowel before 10% zh, singing before 100% zh, zh@20%+fan@0.030.
    let zh = &samples[0].1;
    let mut v1_zh10 = make_vowel(SAMPLE_RATE, 0.05);
    v1_zh10.extend_from_slice(&scale_pcm(zh, 0.10));
    check_pair("zh 10% after 1s vowel", &v1_zh10, true);

    let mut v25_zh10 = make_vowel(SAMPLE_RATE * 5 / 2, 0.15);
    v25_zh10.extend_from_slice(&scale_pcm(zh, 0.10));
    check_pair("zh 10% after 2.5s vowel", &v25_zh10, true);

    let mut s25_zh = make_singing(SAMPLE_RATE * 5 / 2, 0.15);
    s25_zh.extend_from_slice(zh);
    check_pair("zh 100% after 2.5s sing", &s25_zh, true);

    let zh20_fan = mix(&scale_pcm(zh, 0.20), &make_fan(zh.len(), 0.030));
    check_pair("zh 20% fan@0.030", &zh20_fan, true);

    let mut rec = rec_slot.take().expect("recognizer");
    // Pure non-speech (music, singing, applause) must return "" in both transcribe and Session.
    let n3 = SAMPLE_RATE * 3;
    for (label, pcm) in [
        ("pure mus@0.02", make_music(n3, 0.02)),
        ("pure mus@0.06", make_music(n3, 0.06)),
        ("pure mus@0.15", make_music(n3, 0.15)),
        ("pure sing@0.05", make_singing(n3, 0.05)),
        ("pure sing@0.15", make_singing(n3, 0.15)),
        ("pure appl@0.025", make_applause(n3, 0.025)),
        ("pure appl@0.050", make_applause(n3, 0.050)),
    ] {
        let t_tr = rec.transcribe(&pcm, &cancel).unwrap();
        let heard_any = Arc::new(AtomicBool::new(false));
        let hc = Arc::clone(&heard_any);
        let mut sess = Session::with_callback(rec, move |u| {
            if u.heard {
                hc.store(true, Ordering::Relaxed);
            }
        });
        for chunk in pcm.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        let t_se = sess.finish().unwrap();
        rec = sess.into_recognizer();
        assert_eq!(t_tr, "", "{label}: transcribe must be empty, got {t_tr:?}");
        assert_eq!(t_se, "", "{label}: session must be empty, got {t_se:?}");
        assert!(!heard_any.load(Ordering::Relaxed), "{label}: heard must be false");
    }
    assert!(
        failures.is_empty(),
        "mismatched rows ({}):\n{}",
        failures.len(),
        failures.join("\n")
    );
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_short_answers_after_room_noise_and_music_hum_rejection() {
    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let cancel = AtomicBool::new(false);

    let scale_rms = |v: &[f32], target: f32| -> Vec<i16> {
        let sq: f64 = v.iter().map(|&x| f64::from(x) * f64::from(x)).sum();
        let cur = (sq / v.len().max(1) as f64).sqrt() as f32;
        let g = if cur > 1e-9 { target / cur } else { 0.0 };
        v.iter()
            .map(|&x| (x * g * 32767.0).round().clamp(-32768.0, 32767.0) as i16)
            .collect()
    };
    let make_white = |n: usize, rms: f32, mut seed: u32| -> Vec<i16> {
        let v: Vec<f32> = (0..n)
            .map(|_| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                ((seed >> 8) as f32 / 16777216.0) * 2.0 - 1.0
            })
            .collect();
        scale_rms(&v, rms)
    };
    let scale_pcm = |pcm: &[i16], factor: f32| -> Vec<i16> {
        pcm.iter()
            .map(|&s| (s as f32 * factor).round().clamp(-32768.0, 32767.0) as i16)
            .collect()
    };
    let make_plucked_arpeggio = |n: usize, rms: f32| -> Vec<i16> {
        let arp_notes: [f32; 8] = [196.0, 246.94, 293.66, 392.0, 329.63, 293.66, 246.94, 220.0];
        let step = SAMPLE_RATE / 4;
        let mut v = vec![0.0f32; n];
        let mut pos = 0usize;
        let mut ni = 0usize;
        while pos < n {
            let f = arp_notes[ni % arp_notes.len()];
            let nd = (SAMPLE_RATE * 12 / 10).min(n - pos);
            for k in 0..nd {
                let t = k as f32 / SAMPLE_RATE as f32;
                let env = (1.0 - (-t * 250.0).exp()) * (-t * 5.0).exp();
                let p = 2.0 * std::f32::consts::PI * f * t;
                let s = p.sin()
                    + 0.5 * (2.0 * p).sin() * (-t * 2.0).exp()
                    + 0.25 * (3.0 * p).sin() * (-t * 4.0).exp()
                    + 0.15 * (4.0 * p).sin() * (-t * 6.0).exp();
                v[pos + k] += s * env;
            }
            pos += step;
            ni += 1;
        }
        scale_rms(&v, rms)
    };
    let make_formant_hum = |n: usize, rms: f32| -> Vec<i16> {
        let mut phase = 0.0f64;
        let mut v = Vec::with_capacity(n);
        for i in 0..n {
            let t = i as f32 / SAMPLE_RATE as f32;
            let f0 = 180.0
                * (1.0
                    + 0.08 * (2.0 * std::f32::consts::PI * 0.5 * t).sin()
                    + 0.02 * (2.0 * std::f32::consts::PI * 5.5 * t).sin());
            phase += 2.0 * std::f64::consts::PI * f64::from(f0) / SAMPLE_RATE as f64;
            let f1 = 600.0 + 120.0 * (2.0 * std::f32::consts::PI * 0.6 * t).sin();
            let f2 = 1400.0 + 300.0 * (2.0 * std::f32::consts::PI * 0.4 * t).cos();
            let mut s = 0.0f32;
            for h in 1..=16 {
                let fh = f0 * h as f32;
                let w1 = (-((fh - f1) / 140.0).powi(2)).exp();
                let w2 = 0.7 * (-((fh - f2) / 220.0).powi(2)).exp();
                s += (w1 + w2) * (phase as f32 * h as f32).sin();
            }
            let env = 0.6 + 0.4 * (2.0 * std::f32::consts::PI * 0.9 * t).sin();
            v.push(s * env);
        }
        scale_rms(&v, rms)
    };

    let zh = make_wav_pcm16(&samples_dir.join("zh.wav"));
    let en = make_wav_pcm16(&samples_dir.join("en.wav"));
    let yue = make_wav_pcm16(&samples_dir.join("yue.wav"));
    let ko = make_wav_pcm16(&samples_dir.join("ko.wav"));

    let short_cuts: &[(&str, &[i16])] = &[
        ("zh_kaifan", &zh[SAMPLE_RATE * 68 / 100..SAMPLE_RATE * 182 / 100]),
        ("zh_zaoshang", &zh[SAMPLE_RATE * 185 / 100..SAMPLE_RATE * 255 / 100]),
        ("en_tribal", &en[SAMPLE_RATE * 105 / 100..SAMPLE_RATE * 195 / 100]),
        ("yue_geigo", &yue[SAMPLE_RATE * 88 / 100..SAMPLE_RATE * 150 / 100]),
        ("ko_jogeum", &ko[SAMPLE_RATE * 72 / 100..SAMPLE_RATE * 145 / 100]),
    ];

    let room50 = make_white(SAMPLE_RATE * 12, 0.00316, 0x2002_0002);
    let room45 = make_white(SAMPLE_RATE * 12, 0.00562, 0x3003_0003);

    let mut rec = Recognizer::open(&model).expect("open");

    // 1. Short answers after 3, 5, 8 s of -50 / -45 dBFS room noise at 100% and 20% volume
    //    must appear in both `transcribe` and `Session`.
    for &(name, cut) in short_cuts {
        for &vol in &[100usize, 20] {
            let scaled = scale_pcm(cut, vol as f32 / 100.0);
            for &lead_s in &[3usize, 5, 8] {
                for &(r_label, r_buf) in &[("-50dBFS", &room50), ("-45dBFS", &room45)] {
                    let lead_n = lead_s * SAMPLE_RATE;
                    let total_n = lead_n + scaled.len() + SAMPLE_RATE;
                    let mut clip = r_buf[..total_n].to_vec();
                    for (i, &s) in scaled.iter().enumerate() {
                        clip[lead_n + i] = clip[lead_n + i].saturating_add(s);
                    }
                    let t_tr = rec.transcribe(&clip, &cancel).unwrap();
                    assert!(
                        !t_tr.is_empty(),
                        "{name}@{vol}% lead={lead_s}s {r_label}: transcribe dropped short answer"
                    );
                    let mut sess = Session::new(rec);
                    for chunk in clip.chunks(FRAME_SAMPLES) {
                        sess.push(chunk);
                    }
                    let t_se = sess.finish().unwrap();
                    rec = sess.into_recognizer();
                    assert!(
                        !t_se.is_empty(),
                        "{name}@{vol}% lead={lead_s}s {r_label}: Session dropped short answer (tr={t_tr:?})"
                    );
                }
            }
        }
    }

    // 2. Live-vs-final agreement: words seen in `open` after waiting in -50 dBFS room noise
    //    must not be dropped at finish.
    {
        let lead_n = 3 * SAMPLE_RATE;
        let word = short_cuts[1].1; // zh_zaoshang (0.70 s)
        let mut clip = room50[..lead_n + word.len() + SAMPLE_RATE].to_vec();
        for (i, &s) in word.iter().enumerate() {
            clip[lead_n + i] = clip[lead_n + i].saturating_add(s);
        }
        let saw_open = Arc::new(Mutex::new(String::new()));
        let so = Arc::clone(&saw_open);
        let mut sess = Session::with_callback(rec, move |u| {
            if !u.open.is_empty() {
                *so.lock().unwrap() = u.open;
            }
        });
        // Push the 3 s room noise fast, then push the spoken word + tail in real-time 20 ms chunks
        // so live passes actually fire during the word.
        for chunk in clip[..lead_n].chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        thread::sleep(Duration::from_millis(60));
        for chunk in clip[lead_n..].chunks(FRAME_SAMPLES) {
            sess.push(chunk);
            thread::sleep(Duration::from_millis(20));
        }
        let final_text = sess.finish().unwrap();
        rec = sess.into_recognizer();
        let live_seen = saw_open.lock().unwrap().clone();
        assert!(!live_seen.is_empty(), "expected non-empty live open text during short answer");
        assert!(
            !final_text.is_empty(),
            "final text must not drop words seen in live open ({live_seen:?})"
        );
    }

    // 3. Hard non-speech (plucked acoustic arpeggio 5s/15s/60s and formant humming 2s/5s)
    //    must stay empty with heard == false in both `transcribe` and `Session`.
    let ns_cases: Vec<(&str, Vec<i16>)> = vec![
        ("pluck_5s_0.06", make_plucked_arpeggio(5 * SAMPLE_RATE, 0.06)),
        ("pluck_15s_0.12", make_plucked_arpeggio(15 * SAMPLE_RATE, 0.12)),
        ("pluck_60s_0.08", make_plucked_arpeggio(60 * SAMPLE_RATE, 0.08)),
        ("fhum_2s_0.08", make_formant_hum(2 * SAMPLE_RATE, 0.08)),
        ("fhum_5s_0.08", make_formant_hum(5 * SAMPLE_RATE, 0.08)),
    ];
    for (label, pcm) in &ns_cases {
        let t_tr = rec.transcribe(pcm, &cancel).unwrap();
        assert_eq!(t_tr, "", "{label}: transcribe must stay empty, got {t_tr:?}");

        let heard_any = Arc::new(AtomicBool::new(false));
        let hc = Arc::clone(&heard_any);
        let mut sess = Session::with_callback(rec, move |u| {
            if u.heard {
                hc.store(true, Ordering::Relaxed);
            }
        });
        for chunk in pcm.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        let t_se = sess.finish().unwrap();
        rec = sess.into_recognizer();
        assert_eq!(t_se, "", "{label}: Session must stay empty, got {t_se:?}");
        assert!(!heard_any.load(Ordering::Relaxed), "{label}: heard must remain false");
    }

    // 4. Repeated short word separated by 6 s of -50 dBFS noise must keep `fixed` strictly
    //    monotonic across all updates and never finish empty.
    {
        let word = short_cuts[1].1; // zh_zaoshang
        let gap = 6 * SAMPLE_RATE;
        let total = gap + word.len() + gap + word.len() + gap + word.len() + SAMPLE_RATE;
        let mut clip = make_white(total, 0.00316, 0x4242_0001);
        let mut off = gap;
        for _ in 0..3 {
            for (i, &s) in word.iter().enumerate() {
                clip[off + i] = clip[off + i].saturating_add(s);
            }
            off += word.len() + gap;
        }
        let prev = Arc::new(Mutex::new((String::new(), false, 0usize)));
        let pc = Arc::clone(&prev);
        let mut sess = Session::with_callback(rec, move |u| {
            let mut st = pc.lock().unwrap();
            if !u.fixed.starts_with(&st.0) || (st.1 && !u.heard) {
                st.2 += 1;
            }
            st.0 = u.fixed;
            st.1 = u.heard;
        });
        for chunk in clip.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        let final_text = sess.finish().unwrap();
        let _rec = sess.into_recognizer();
        let violations = prev.lock().unwrap().2;
        assert_eq!(violations, 0, "fixed/heard must be strictly monotonic across repeated words");
        assert!(!final_text.is_empty(), "repeated spoken word must never end empty");
    }
}

fn dbfs_to_rms(dbfs: f32) -> f32 {
    10.0f32.powf(dbfs / 20.0)
}

fn scale_f32_to_rms(v: &[f32], target_rms: f32) -> Vec<i16> {
    let sq: f64 = v.iter().map(|&x| f64::from(x) * f64::from(x)).sum();
    let cur = (sq / v.len().max(1) as f64).sqrt() as f32;
    let g = if cur > 1e-9 { target_rms / cur } else { 0.0 };
    v.iter()
        .map(|&x| (x * g * 32767.0).round().clamp(-32768.0, 32767.0) as i16)
        .collect()
}

/// Uneven room noise: quiet floor plus random bursts of 40..=400 ms every 0.3..=1.5 s.
fn make_uneven_room_noise(secs: f32, burst_dbfs: f32, mut seed: u32) -> Vec<i16> {
    let n = (secs * SAMPLE_RATE as f32) as usize;
    let mut next_u = || -> f32 {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        (seed >> 8) as f32 / 16777216.0
    };
    // Colored broadband room sound (gentle low-pass like clothes/street/TV bleed).
    let mut lp = 0.0f32;
    let mut raw = Vec::with_capacity(n);
    for _ in 0..n {
        let u = next_u() * 2.0 - 1.0;
        lp = 0.72 * lp + 0.28 * u;
        raw.push(lp);
    }
    // Envelope: quiet base (0.18) + random bursts (1.0) of 40..400 ms every 0.3..1.5 s.
    let mut env = vec![0.18f32; n];
    let mut pos = (0.25 * SAMPLE_RATE as f32) as usize;
    let edge = SAMPLE_RATE / 100; // 10 ms smooth ramp
    while pos < n {
        let dur_ms = 40.0 + next_u() * 360.0;
        let dur = ((dur_ms / 1000.0) * SAMPLE_RATE as f32) as usize;
        let end = (pos + dur).min(n);
        let gain = 0.75 + next_u() * 0.5;
        for (k, slot) in env[pos..end].iter_mut().enumerate() {
            let rem = end - pos - 1 - k;
            let fade_in = if k < edge { k as f32 / edge as f32 } else { 1.0 };
            let fade_out = if rem < edge { rem as f32 / edge as f32 } else { 1.0 };
            *slot = slot.max(gain * fade_in.min(fade_out));
        }
        let gap_s = 0.30 + next_u() * 1.20;
        pos = end + (gap_s * SAMPLE_RATE as f32) as usize;
    }
    let shaped: Vec<f32> = raw.iter().zip(env.iter()).map(|(&r, &e)| r * e).collect();
    scale_f32_to_rms(&shaped, dbfs_to_rms(burst_dbfs))
}

/// Realistic microphone breathing: low-pass noise modulated by 0.38 Hz inhale/exhale bursts.
fn make_breathing_room_noise(secs: f32, dbfs: f32, mut seed: u32) -> Vec<i16> {
    let n = (secs * SAMPLE_RATE as f32) as usize;
    let mut y = 0.0f32;
    let mut v = Vec::with_capacity(n);
    for i in 0..n {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        let u = ((seed >> 8) as f32 / 16777216.0) * 2.0 - 1.0;
        y = 0.86 * y + 0.14 * u;
        let t = i as f32 / SAMPLE_RATE as f32;
        let cycle = (0.5 - 0.5 * (2.0 * std::f32::consts::PI * 0.42 * t).cos()).powf(2.2);
        v.push(y * (0.06 + 0.94 * cycle));
    }
    scale_f32_to_rms(&v, dbfs_to_rms(dbfs))
}

/// Keyboard clicks plus phone-handling taps / desk thumps (50..120 ms damped bursts).
fn make_clicks_and_taps(secs: f32, dbfs: f32, mut seed: u32) -> Vec<i16> {
    let n = (secs * SAMPLE_RATE as f32) as usize;
    let mut next_u = || -> f32 {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        (seed >> 8) as f32 / 16777216.0
    };
    let mut v = vec![0.0f32; n];
    // Soft room base floor
    for slot in &mut v {
        *slot = (next_u() * 2.0 - 1.0) * 0.04;
    }
    let mut pos = SAMPLE_RATE / 5;
    let mut kind = 0usize;
    while pos < n {
        if kind.is_multiple_of(2) {
            // Sharp keyboard click (18 ms) + resonant case tail (65 ms)
            let len = (SAMPLE_RATE * 85 / 1000).min(n - pos);
            for k in 0..len {
                let t = k as f32 / SAMPLE_RATE as f32;
                let click = (-(t * 90.0)).exp() * ((t * 2800.0).sin() + 0.5 * (t * 4900.0).cos());
                let body = (-(t * 28.0)).exp() * 0.7 * (2.0 * std::f32::consts::PI * 220.0 * t).sin();
                v[pos + k] += click + body;
            }
        } else {
            // Phone/desk tap or finger rustle (90..130 ms)
            let len = (SAMPLE_RATE * (90 + ((next_u() * 40.0) as usize)) / 1000).min(n - pos);
            for k in 0..len {
                let t = k as f32 / SAMPLE_RATE as f32;
                let env = (1.0 - (-t * 140.0).exp()) * (-(t * 20.0)).exp();
                let u = next_u() * 2.0 - 1.0;
                let thump = (2.0 * std::f32::consts::PI * 165.0 * t).sin() * 0.65 + u * 0.45;
                v[pos + k] += thump * env;
            }
        }
        kind += 1;
        let gap_s = 0.25 + next_u() * 0.55;
        pos += (gap_s * SAMPLE_RATE as f32) as usize;
    }
    scale_f32_to_rms(&v, dbfs_to_rms(dbfs))
}

/// Soft instrumental music without singing (chord progression + gentle melody).
fn make_soft_instrumental_music(secs: f32, dbfs: f32) -> Vec<i16> {
    let n = (secs * SAMPLE_RATE as f32) as usize;
    let chords: [[f32; 4]; 4] = [
        [130.81, 261.63, 329.63, 392.00],
        [110.00, 220.00, 261.63, 329.63],
        [87.31, 174.61, 220.00, 261.63],
        [98.00, 196.00, 246.94, 293.66],
    ];
    let v: Vec<f32> = (0..n)
        .map(|i| {
            let t = i as f32 / SAMPLE_RATE as f32;
            let ch = &chords[((t / 1.5) as usize) % 4];
            let beat = 0.65 + 0.35 * (2.0 * std::f32::consts::PI * 2.0 * t).sin().abs();
            let mut s = 0.0f32;
            for &f in ch {
                let p = 2.0 * std::f32::consts::PI * f * t;
                s += p.sin() + 0.3 * (2.0 * p).sin() + 0.15 * (3.0 * p).sin();
            }
            let mel_f = ch[2] * if ((t * 4.0) as usize).is_multiple_of(2) { 2.0 } else { 1.5 };
            s += 0.5 * (2.0 * std::f32::consts::PI * mel_f * t).sin();
            s * beat
        })
        .collect();
    scale_f32_to_rms(&v, dbfs_to_rms(dbfs))
}

/// Simulates phone AGC lifting room noise by `boost_db` (e.g. +12 dB) linearly in dB over `ramp_secs`.
fn apply_agc_gain_ramp(pcm: &[i16], boost_db: f32, ramp_secs: f32) -> Vec<i16> {
    let ramp_samples = (ramp_secs * SAMPLE_RATE as f32).max(1.0);
    pcm.iter()
        .enumerate()
        .map(|(i, &s)| {
            let frac = (i as f32 / ramp_samples).min(1.0);
            let gain = 10.0f32.powf((boost_db * frac) / 20.0);
            (s as f32 * gain).round().clamp(-32768.0, 32767.0) as i16
        })
        .collect()
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_room_noise_after_speech_reaches_2000ms() {
    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let zh_full = make_wav_pcm16(&samples_dir.join("zh.wav"));
    let en_full = make_wav_pcm16(&samples_dir.join("en.wav"));
    // Trim built-in trailing silence so speech ends right at the end of the slice.
    let zh_speech = &zh_full[..SAMPLE_RATE * 5 + SAMPLE_RATE / 10]; // 5.10 s
    let en_speech = &en_full[..SAMPLE_RATE * 7]; // 7.00 s

    let tails: Vec<(&str, Vec<i16>)> = vec![
        ("uneven_-50dBFS", make_uneven_room_noise(5.0, -50.0, 0x1001_0001)),
        ("uneven_-40dBFS", make_uneven_room_noise(5.0, -40.0, 0x1001_0002)),
        ("uneven_-30dBFS", make_uneven_room_noise(5.0, -30.0, 0x1001_0003)),
        (
            "uneven_-50_agc12",
            apply_agc_gain_ramp(&make_uneven_room_noise(5.0, -50.0, 0x1001_0004), 12.0, 2.0),
        ),
        (
            "uneven_-40_agc12",
            apply_agc_gain_ramp(&make_uneven_room_noise(5.0, -40.0, 0x1001_0005), 12.0, 2.0),
        ),
        ("breath_-45dBFS", make_breathing_room_noise(5.0, -45.0, 0x2002_0001)),
        ("breath_-35dBFS", make_breathing_room_noise(5.0, -35.0, 0x2002_0002)),
        (
            "breath_-45_agc12",
            apply_agc_gain_ramp(&make_breathing_room_noise(5.0, -45.0, 0x2002_0003), 12.0, 2.0),
        ),
        ("taps_-45dBFS", make_clicks_and_taps(5.0, -45.0, 0x3003_0001)),
        ("taps_-35dBFS", make_clicks_and_taps(5.0, -35.0, 0x3003_0002)),
        (
            "taps_-45_agc12",
            apply_agc_gain_ramp(&make_clicks_and_taps(5.0, -45.0, 0x3003_0003), 12.0, 2.0),
        ),
        ("music_-45dBFS", make_soft_instrumental_music(5.0, -45.0)),
        ("music_-35dBFS", make_soft_instrumental_music(5.0, -35.0)),
        (
            "music_-45_agc12",
            apply_agc_gain_ramp(&make_soft_instrumental_music(5.0, -45.0), 12.0, 2.0),
        ),
    ];

    let mut rec = Recognizer::open(&model).expect("open");
    let mut total_cases = 0usize;
    let mut reached_2000 = 0usize;
    let mut in_window = 0usize;
    let mut failures: Vec<String> = Vec::new();

    for &(sp_name, sp_pcm, needle) in &[
        ("zh", zh_speech, "早上9点至下午5点"),
        ("en", en_speech, "50 pieces of"),
    ] {
        for (tail_name, tail_pcm) in &tails {
            for &realtime in &[false, true] {
                total_cases += 1;
                let mode = if realtime { "rt" } else { "fast" };
                let updates = Arc::new(Mutex::new(Vec::<Update>::new()));
                let u_cb = Arc::clone(&updates);
                let mut sess = Session::with_callback(rec, move |u| {
                    u_cb.lock().unwrap().push(u);
                });

                // Push speech first and wait for worker to decode it.
                for chunk in sp_pcm.chunks(FRAME_SAMPLES) {
                    sess.push(chunk);
                }
                let w0 = Instant::now();
                loop {
                    let heard_now = updates.lock().unwrap().last().is_some_and(|u| u.heard);
                    if heard_now || w0.elapsed() >= Duration::from_secs(3) {
                        break;
                    }
                    thread::sleep(Duration::from_millis(10));
                }
                // Let any in-flight speech pass finish before tail begins.
                thread::sleep(Duration::from_millis(80));

                let mut reached_at_ms: Option<usize> = None;
                let mut max_sil_ms: u32 = 0;

                if realtime {
                    for (i, chunk) in tail_pcm.chunks(FRAME_SAMPLES).enumerate() {
                        sess.push(chunk);
                        thread::sleep(Duration::from_millis(20));
                        let tail_ms = (i + 1) * 20;
                        let guard = updates.lock().unwrap();
                        if let Some(last) = guard.last()
                            && last.heard
                        {
                            max_sil_ms = max_sil_ms.max(last.silence_ms);
                            if reached_at_ms.is_none() && last.silence_ms >= 2000 {
                                reached_at_ms = Some(tail_ms);
                                break;
                            }
                        }
                    }
                } else {
                    // Fast push: feed 200 ms blocks without real-time sleep, waiting only for
                    // the worker to emit an update for each block so live passes run normally.
                    let step = SAMPLE_RATE / 5; // 200 ms
                    for (i, chunk) in tail_pcm.chunks(step).enumerate() {
                        let prev_len = updates.lock().unwrap().len();
                        sess.push(chunk);
                        let tail_ms = ((i + 1) * step).min(tail_pcm.len()) * 1000 / SAMPLE_RATE;
                        let wait = Instant::now();
                        while updates.lock().unwrap().len() == prev_len
                            && wait.elapsed() < Duration::from_secs(3)
                        {
                            thread::sleep(Duration::from_millis(2));
                        }
                        let guard = updates.lock().unwrap();
                        if let Some(last) = guard.last()
                            && last.heard
                        {
                            max_sil_ms = max_sil_ms.max(last.silence_ms);
                            if reached_at_ms.is_none() && last.silence_ms >= 2000 {
                                reached_at_ms = Some(tail_ms);
                                break;
                            }
                        }
                    }
                }

                let final_text = sess.finish().unwrap();
                rec = sess.into_recognizer();

                if reached_at_ms.is_some() {
                    reached_2000 += 1;
                }
                let ok_window = reached_at_ms.is_some_and(|ms| (2000..=2800).contains(&ms));
                if ok_window {
                    in_window += 1;
                }
                let text_ok = final_text.contains(needle);
                println!(
                    "ROOM_NOISE | {sp_name} | {tail_name:18} | {mode:4} | hit={:?} | max_sil={max_sil_ms}ms | text_ok={text_ok}",
                    reached_at_ms
                );
                if !ok_window || !text_ok {
                    failures.push(format!(
                        "{sp_name}/{tail_name}/{mode}: hit={reached_at_ms:?} max_sil={max_sil_ms}ms text_ok={text_ok} text={final_text:?}"
                    ));
                }
            }
        }
    }

    println!(
        "ROOM_NOISE_SUMMARY | reached_2000={reached_2000}/{total_cases} | in_2000_2800={in_window}/{total_cases}"
    );
    assert!(
        failures.is_empty(),
        "room noise pause failures ({}/{}):\n{}",
        failures.len(),
        total_cases,
        failures.join("\n")
    );
}

#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_pause_edge_cases_and_work_rate() {
    let model = model_path_from_env();
    let samples_dir = sample_dir_from_env();
    let zh_full = make_wav_pcm16(&samples_dir.join("zh.wav"));
    let en_full = make_wav_pcm16(&samples_dir.join("en.wav"));

    // Active bodies (without leading/trailing silence) for stitching cleanly.
    let zh_speech = &zh_full[..SAMPLE_RATE * 5 + SAMPLE_RATE / 10]; // 5.10 s
    let zh_body = &zh_full[SAMPLE_RATE * 7 / 10..SAMPLE_RATE * 5 + SAMPLE_RATE / 10]; // 4.40 s
    let en_body = &en_full[SAMPLE_RATE * 11 / 10..SAMPLE_RATE * 7]; // 5.90 s

    let scale_pcm = |pcm: &[i16], factor: f32| -> Vec<i16> {
        pcm.iter()
            .map(|&s| (s as f32 * factor).round().clamp(-32768.0, 32767.0) as i16)
            .collect()
    };
    let mix = |a: &[i16], b: &[i16]| -> Vec<i16> {
        a.iter()
            .enumerate()
            .map(|(i, &x)| x.saturating_add(b[i % b.len()]))
            .collect()
    };

    // Helper: feed audio in 200 ms paced-fast steps (waiting for worker update per block)
    // and return (max_silence_ms_seen_while_heard, first_2000_at_ms, final_text, update_count).
    let run_paced = |rec: Recognizer,
                     pcm: &[i16],
                     stop_at_2000: bool|
     -> (Recognizer, u32, Option<usize>, String, usize) {
        let updates = Arc::new(Mutex::new(Vec::<Update>::new()));
        let u_cb = Arc::clone(&updates);
        let mut sess = Session::with_callback(rec, move |u| {
            u_cb.lock().unwrap().push(u);
        });
        let step = SAMPLE_RATE / 5; // 200 ms
        let mut max_sil = 0u32;
        let mut first_2000 = None;
        for (i, chunk) in pcm.chunks(step).enumerate() {
            let prev_len = updates.lock().unwrap().len();
            sess.push(chunk);
            let at_ms = ((i + 1) * step).min(pcm.len()) * 1000 / SAMPLE_RATE;
            let wait = Instant::now();
            while updates.lock().unwrap().len() == prev_len
                && wait.elapsed() < Duration::from_secs(5)
            {
                thread::sleep(Duration::from_millis(2));
            }
            let guard = updates.lock().unwrap();
            for u in &guard[prev_len..] {
                if u.heard {
                    max_sil = max_sil.max(u.silence_ms);
                    if first_2000.is_none() && u.silence_ms >= 2000 {
                        first_2000 = Some(at_ms);
                    }
                }
            }
            if stop_at_2000 && first_2000.is_some() {
                break;
            }
        }
        let n_updates = updates.lock().unwrap().len();
        let text = sess.finish().unwrap();
        let rec = sess.into_recognizer();
        (rec, max_sil, first_2000, text, n_updates)
    };

    let mut rec = Recognizer::open(&model).expect("open");

    // 1. Mid-sentence pauses of 1.0 s and 1.5 s (both quiet and uneven -40 dBFS room noise):
    //    must NEVER reach silence_ms >= 2000 during the pause, and sentence stays whole.
    for &(sp_label, part1, part2, n1, n2) in &[
        (
            "zh",
            &zh_body[..SAMPLE_RATE * 114 / 100], // "开饭时间" / "开放时间"
            &zh_body[SAMPLE_RATE * 114 / 100..], // "早上9点至下午5点"
            "时间",
            "下午5点",
        ),
        (
            "en",
            &en_body[..SAMPLE_RATE * 23 / 10], // "The tribal chieftain called for the boy" (active to 2.30 s)
            &en_body[SAMPLE_RATE * 27 / 10..], // "and presented him with 50 pieces of code" (active at 2.70 s)
            "chieftain",
            "50 pieces",
        ),
    ] {
        for &pause_ms in &[1000usize, 1500] {
            for &noisy in &[false, true] {
                let pause_n = SAMPLE_RATE * pause_ms / 1000;
                let pause_pcm = if noisy {
                    make_uneven_room_noise(pause_ms as f32 / 1000.0, -40.0, 0x4444_0001)
                } else {
                    vec![0i16; pause_n]
                };
                let mut clip = Vec::with_capacity(part1.len() + pause_pcm.len() + part2.len());
                clip.extend_from_slice(part1);
                clip.extend_from_slice(&pause_pcm);
                clip.extend_from_slice(part2);

                let (next_rec, max_sil, hit, text, _) = run_paced(rec, &clip, false);
                rec = next_rec;
                println!(
                    "MID_PAUSE | {sp_label} | {pause_ms}ms | noisy={noisy} | max_sil={max_sil}ms | hit={hit:?} | text={text}"
                );
                assert!(
                    hit.is_none() && max_sil < 2000,
                    "{sp_label} {pause_ms}ms noisy={noisy}: mid-sentence pause must not hit 2000 (max_sil={max_sil}ms, hit={hit:?})"
                );
                assert!(
                    text.contains(n1) && text.contains(n2),
                    "{sp_label} {pause_ms}ms noisy={noisy}: sentence not whole: {text:?}"
                );
            }
        }
    }

    // 2. Real-time speech + real-time uneven AGC room noise: full end-to-end real-time pacing.
    {
        let tail = apply_agc_gain_ramp(
            &make_uneven_room_noise(5.0, -40.0, 0x5555_0001),
            12.0,
            2.0,
        );
        let updates = Arc::new(Mutex::new(Vec::<Update>::new()));
        let u_cb = Arc::clone(&updates);
        let mut sess = Session::with_callback(rec, move |u| u_cb.lock().unwrap().push(u));
        for chunk in zh_speech.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
            thread::sleep(Duration::from_millis(20));
        }
        let max_during_speech = updates
            .lock()
            .unwrap()
            .iter()
            .filter(|u| u.heard)
            .map(|u| u.silence_ms)
            .max()
            .unwrap_or(0);
        let mut reached_at_ms = None;
        for (i, chunk) in tail.chunks(FRAME_SAMPLES).enumerate() {
            sess.push(chunk);
            thread::sleep(Duration::from_millis(20));
            if reached_at_ms.is_none()
                && let Some(last) = updates.lock().unwrap().last()
                && last.heard
                && last.silence_ms >= 2000
            {
                reached_at_ms = Some((i + 1) * 20);
                break;
            }
        }
        let text = sess.finish().unwrap();
        rec = sess.into_recognizer();
        println!(
            "RT_FULL | zh+uneven_-40_agc12 | max_during_speech={max_during_speech}ms | hit={reached_at_ms:?} | text={text}"
        );
        assert!(max_during_speech < 2000, "real-time speech ended prematurely");
        let at = reached_at_ms.expect("real-time zh + uneven AGC noise must reach 2000");
        assert!(
            (2000..=2800).contains(&at),
            "expected hit in 2000..=2800 ms, got {at} ms"
        );
        assert!(text.contains("早上9点至下午5点"));
    }

    // 3. Speech right after 3 s of uneven noise / breathing / soft music still starts cleanly.
    for (n_label, lead_noise) in [
        ("uneven_-40dBFS", make_uneven_room_noise(3.0, -40.0, 0x6666_0001)),
        ("breath_-35dBFS", make_breathing_room_noise(3.0, -35.0, 0x6666_0002)),
        ("music_-40dBFS", make_soft_instrumental_music(3.0, -40.0)),
    ] {
        let mut clip = lead_noise.clone();
        clip.extend_from_slice(zh_body);
        let (next_rec, max_sil, hit, text, _) = run_paced(rec, &clip, false);
        rec = next_rec;
        println!(
            "AFTER_NOISE | {n_label:16} -> zh | max_sil={max_sil}ms | hit={hit:?} | text={text}"
        );
        assert!(
            hit.is_none() && max_sil < 2000,
            "{n_label} -> zh: must not hit 2000 while speaking after noise (max_sil={max_sil}ms)"
        );
        assert!(
            text.contains("早上9点至下午5点"),
            "{n_label} -> zh: speech after noise not recognized: {text:?}"
        );
    }

    // 4. Quiet speech (5 % and 2 %, plus 5 % over -60 dBFS room noise) is not ended while speaking.
    for &(sp_label, sp_body, needle) in &[
        ("zh", zh_body, "早上9点至下午5点"),
        ("en", en_body, "50 pieces"),
    ] {
        for &pct in &[5usize, 2] {
            let quiet = scale_pcm(sp_body, pct as f32 / 100.0);
            let (next_rec, max_sil, hit, text, _) = run_paced(rec, &quiet, false);
            rec = next_rec;
            println!(
                "QUIET_SPEECH | {sp_label}@{pct}% | max_sil={max_sil}ms | hit={hit:?} | text={text}"
            );
            assert!(
                hit.is_none() && max_sil < 2000,
                "{sp_label}@{pct}%: quiet speech must not hit 2000 while speaking (max_sil={max_sil}ms)"
            );
            assert!(text.contains(needle), "{sp_label}@{pct}%: missing text: {text:?}");
        }
        let quiet5 = scale_pcm(sp_body, 0.05);
        let room60 = make_quiet_noise(quiet5.len() as f32 / SAMPLE_RATE as f32, dbfs_to_rms(-60.0));
        let mixed = mix(&quiet5, &room60);
        let (next_rec, max_sil, hit, text, _) = run_paced(rec, &mixed, false);
        rec = next_rec;
        println!(
            "QUIET_SPEECH | {sp_label}@5%+room60 | max_sil={max_sil}ms | hit={hit:?} | text={text}"
        );
        assert!(hit.is_none() && max_sil < 2000);
        assert!(text.contains(needle));
    }

    // 5. 40 s of continuous speech (crossing multiple 15 s MaxOpen cuts) never reaches 2000.
    for &(label, body, needle_norm, min_count) in &[
        ("zh_40s", zh_body, "9点至下午5点", 10usize),
        ("en_40s", en_body, "50pieces", 7usize),
    ] {
        let mut long_40s = Vec::with_capacity(SAMPLE_RATE * 45);
        while long_40s.len() < SAMPLE_RATE * 41 {
            long_40s.extend_from_slice(body);
        }
        let dur_s = long_40s.len() as f64 / SAMPLE_RATE as f64;
        let t0 = Instant::now();
        let (next_rec, max_sil, hit, text, n_updates) = run_paced(rec, &long_40s, false);
        let wall_s = t0.elapsed().as_secs_f64();
        rec = next_rec;
        let count = strip_punct_for_join_check(&text).matches(needle_norm).count();
        println!(
            "LONG_40S | {label} | dur={dur_s:.1}s | max_sil={max_sil}ms | hit={hit:?} | matches={count} | updates={n_updates} | wall={wall_s:.2}s"
        );
        assert!(
            hit.is_none() && max_sil < 2000,
            "{label}: 40 s continuous speech must never hit 2000 (max_sil={max_sil}ms, hit={hit:?})"
        );
        assert!(
            count >= min_count,
            "{label}: expected >= {min_count} matches of {needle_norm:?}, got {count} in {text:?}"
        );
        assert!(
            wall_s < dur_s,
            "{label}: paced recognition took {wall_s:.2}s (slower than real-time {dur_s:.1}s)"
        );
    }

    // 6. Another voice in the background that is genuinely recognized holds dictation open.
    {
        let bg_voice = scale_pcm(en_body, 0.35);
        let mut clip = Vec::with_capacity(zh_speech.len() + bg_voice.len());
        clip.extend_from_slice(zh_speech);
        clip.extend_from_slice(&bg_voice);
        let (next_rec, max_sil, hit, text, _) = run_paced(rec, &clip, false);
        let _rec = next_rec;
        println!(
            "BG_VOICE | zh + 35% en | max_sil={max_sil}ms | hit={hit:?} | text={text}"
        );
        assert!(
            hit.is_none() && max_sil < 2000,
            "genuinely recognized background voice should hold dictation open (max_sil={max_sil}ms)"
        );
        assert!(text.contains("9点至下午5点") && text.contains("50 pieces"));
    }
}
