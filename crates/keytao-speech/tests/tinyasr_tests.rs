//! Model-backed integration tests for the TinyASR backend.
//!
//! Skips cleanly with a message when the big test files are not present.
//! Set `KEYTAO_TINYASR_DIR` (defaults to `/private/tmp/claude-501/tinyasr`) and optionally
//! `KEYTAO_SPEECH_MODEL` (for the live comparison against SenseVoice).

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use keytao_speech::audio::{FRAME_SAMPLES, SAMPLE_RATE};
use keytao_speech::{
    Error, Recognizer, Session, TINYASR_STRUCTURE_ID, Update, check_model, recommended_threads,
};
use tempfile::TempDir;

fn tinyasr_data_dir() -> Option<PathBuf> {
    let p = std::env::var("KEYTAO_TINYASR_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|_| PathBuf::from("/private/tmp/claude-501/tinyasr"));
    if p.join("models/zh.tzf").is_file()
        && p.join("models/silero_vad.onnx").is_file()
        && p.join("models/tinylid.bin").is_file()
    {
        Some(p)
    } else {
        eprintln!(
            "SKIP: TinyASR test data not found at {} (set KEYTAO_TINYASR_DIR)",
            p.display()
        );
        None
    }
}

fn sensevoice_model_path() -> Option<PathBuf> {
    if let Ok(p) = std::env::var("KEYTAO_SPEECH_MODEL") {
        let pb = PathBuf::from(p);
        if pb.is_file() {
            return Some(pb);
        }
    }
    let fallback = PathBuf::from(
        "/Users/rea/code/keytao-org/keytao-app/.agent-runs/speech/sensevoice-small-q8.gguf",
    );
    if fallback.is_file() {
        Some(fallback)
    } else {
        None
    }
}

fn link_or_copy(src: &Path, dst: &Path) {
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent).unwrap();
    }
    if fs::hard_link(src, dst).is_err() {
        fs::copy(src, dst).unwrap();
    }
}

/// Builds a contract-§2 compliant TinyASR models root in a temp dir (hard-linked, no symlinks).
/// `langs` is a slice of `(id, code, lid, pack_name)` tuples.
fn build_tinyasr_layout(
    data_dir: &Path,
    langs: &[(&str, &str, &str, &str)],
    include_lid: bool,
) -> (TempDir, PathBuf) {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path();
    let models = data_dir.join("models");

    link_or_copy(
        &models.join("silero_vad.onnx"),
        &root.join("tinyasr-vad/v1/silero_vad.onnx"),
    );
    if include_lid {
        link_or_copy(
            &models.join("tinylid.bin"),
            &root.join("tinyasr-lid/v1/tinylid.bin"),
        );
    }

    let mut lang_entries = Vec::new();
    for &(id, code, lid, pack) in langs {
        let src = models.join(format!("{pack}.tzf"));
        let rel = format!("tinyasr-{pack}/v1/{pack}.tzf");
        let dst = root.join(&rel);
        if !dst.exists() {
            link_or_copy(&src, &dst);
        }
        lang_entries.push(serde_json::json!({
            "id": id,
            "code": code,
            "lid": lid,
            "pack": rel,
        }));
    }

    let mut cfg = serde_json::json!({
        "format": "tinyasr-config-1",
        "languages": lang_entries,
        "vad": "tinyasr-vad/v1/silero_vad.onnx",
    });
    if include_lid {
        cfg["lid"] = serde_json::json!("tinyasr-lid/v1/tinylid.bin");
    }

    let cfg_path = root.join("tinyasr/v1/tinyasr.json");
    fs::create_dir_all(cfg_path.parent().unwrap()).unwrap();
    fs::write(&cfg_path, serde_json::to_vec(&cfg).unwrap()).unwrap();
    (tmp, cfg_path)
}

fn read_wav_pcm16(path: &Path) -> Vec<i16> {
    let bytes = fs::read(path).expect("read wav");
    assert!(bytes.len() > 44 && &bytes[0..4] == b"RIFF", "not RIFF wav");
    let mut pos = 12usize;
    let mut fmt = 1u16;
    let mut bits = 16u16;
    while pos + 8 <= bytes.len() {
        let tag = &bytes[pos..pos + 4];
        let size = u32::from_le_bytes(bytes[pos + 4..pos + 8].try_into().unwrap()) as usize;
        pos += 8;
        let end = (pos + size).min(bytes.len());
        if tag == b"fmt " && end >= pos + 16 {
            fmt = u16::from_le_bytes([bytes[pos], bytes[pos + 1]]);
            bits = u16::from_le_bytes([bytes[pos + 14], bytes[pos + 15]]);
        } else if tag == b"data" {
            return if fmt == 3 || bits == 32 {
                bytes[pos..end]
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .map(|c| {
                        let v = f32::from_le_bytes(*c);
                        (v * 32767.0).clamp(-32768.0, 32767.0) as i16
                    })
                    .collect()
            } else {
                bytes[pos..end]
                    .as_chunks::<2>()
                    .0
                    .iter()
                    .map(|c| i16::from_le_bytes(*c))
                    .collect()
            };
        }
        pos = pos.saturating_add(size + (size & 1));
    }
    panic!("wav missing data chunk: {}", path.display());
}

#[cfg(unix)]
fn process_cpu_seconds() -> f64 {
    let mut usage = std::mem::MaybeUninit::<libc::rusage>::zeroed();
    unsafe {
        if libc::getrusage(libc::RUSAGE_SELF, usage.as_mut_ptr()) == 0 {
            let u = usage.assume_init();
            let user = u.ru_utime.tv_sec as f64 + u.ru_utime.tv_usec as f64 / 1e6;
            let sys = u.ru_stime.tv_sec as f64 + u.ru_stime.tv_usec as f64 / 1e6;
            return user + sys;
        }
    }
    0.0
}

#[cfg(not(unix))]
fn process_cpu_seconds() -> f64 {
    0.0
}

fn norm_cer_chars(s: &str) -> Vec<char> {
    // Match cer.py normalization: ASCII/fullwidth width folding + lowercase + alphanumeric only.
    s.chars()
        .map(|c| match c {
            '\u{FF01}'..='\u{FF5E}' => char::from_u32(c as u32 - 0xFEE0).unwrap_or(c),
            '\u{3000}' => ' ',
            other => other,
        })
        .flat_map(char::to_lowercase)
        .filter(|c| c.is_alphanumeric())
        .collect()
}

fn edit_distance(a: &[char], b: &[char]) -> usize {
    let mut d: Vec<usize> = (0..=b.len()).collect();
    for (i, &x) in a.iter().enumerate() {
        let mut prev = d[0];
        d[0] = i + 1;
        for (j, &y) in b.iter().enumerate() {
            let cur = (d[j + 1] + 1)
                .min(d[j] + 1)
                .min(prev + usize::from(x != y));
            prev = d[j + 1];
            d[j + 1] = cur;
        }
    }
    d[b.len()]
}

fn sorted_wavs(dir: &Path) -> Vec<PathBuf> {
    let mut files: Vec<PathBuf> = fs::read_dir(dir)
        .unwrap()
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("wav"))
        .collect();
    files.sort();
    files
}

const FIVE_LANGS: &[(&str, &str, &str, &str)] = &[
    ("zh", "zh-Hans", "zh", "zh"),
    ("yue", "yue", "yue", "yue"),
    ("en", "en", "en", "en-es-it-pt"),
    ("ja", "ja", "ja", "ja"),
    ("ko", "ko", "ko", "ko"),
];

#[test]
#[ignore = "requires TinyASR test data (KEYTAO_TINYASR_DIR)"]
fn tinyasr_open_c_api_pack_limit_damaged_and_small_stack() {
    let Some(data_dir) = tinyasr_data_dir() else {
        return;
    };

    // 1. Valid config passes check_model, Recognizer::open, and C API without any C API changes.
    let (_tmp, cfg_path) = build_tinyasr_layout(&data_dir, FIVE_LANGS, true);
    let info = check_model(&cfg_path).expect("check_model on tinyasr.json");
    assert_eq!(info.structure_id, TINYASR_STRUCTURE_ID);
    assert_eq!(info.architecture, "tinyasr");

    let zh_wav = sorted_wavs(&data_dir.join("fleurs/zh/dev"))[0].clone();
    let en_wav = sorted_wavs(&data_dir.join("fleurs/en/dev"))[0].clone();
    let ja_wav = sorted_wavs(&data_dir.join("fleurs/ja/dev"))[0].clone();
    let zh_pcm = read_wav_pcm16(&zh_wav);
    let en_pcm = read_wav_pcm16(&en_wav);
    let ja_pcm = read_wav_pcm16(&ja_wav);

    // C API end-to-end on tinyasr.json
    {
        use keytao_speech::c_api::{
            keytao_speech_check_model, keytao_speech_close, keytao_speech_open,
            keytao_speech_session_finish, keytao_speech_session_push, keytao_speech_session_start,
            keytao_speech_string_free, keytao_speech_transcribe,
        };
        use std::ffi::{CStr, CString, c_char};
        let c_path = CString::new(cfg_path.to_str().unwrap()).unwrap();
        let mut err = [0 as c_char; 256];
        unsafe {
            let sid = keytao_speech_check_model(c_path.as_ptr(), err.as_mut_ptr(), err.len());
            assert!(!sid.is_null(), "c check_model failed: {:?}", CStr::from_ptr(err.as_ptr()));
            assert_eq!(CStr::from_ptr(sid).to_str().unwrap(), TINYASR_STRUCTURE_ID);
            keytao_speech_string_free(sid);

            let h = keytao_speech_open(c_path.as_ptr(), err.as_mut_ptr(), err.len());
            assert!(!h.is_null(), "c open failed: {:?}", CStr::from_ptr(err.as_ptr()));
            let out = keytao_speech_transcribe(h, zh_pcm.as_ptr(), zh_pcm.len(), err.as_mut_ptr(), err.len());
            assert!(!out.is_null(), "c transcribe failed: {:?}", CStr::from_ptr(err.as_ptr()));
            let text = CStr::from_ptr(out).to_str().unwrap().to_string();
            keytao_speech_string_free(out);
            assert!(!text.is_empty(), "c transcribe returned empty text");

            assert_eq!(
                keytao_speech_session_start(h, None, std::ptr::null_mut(), None, err.as_mut_ptr(), err.len()),
                0
            );
            for chunk in en_pcm.chunks(FRAME_SAMPLES) {
                keytao_speech_session_push(h, chunk.as_ptr(), chunk.len());
            }
            let fin = keytao_speech_session_finish(h, err.as_mut_ptr(), err.len());
            assert!(!fin.is_null(), "c finish failed: {:?}", CStr::from_ptr(err.as_ptr()));
            let en_text = CStr::from_ptr(fin).to_str().unwrap().to_string();
            keytao_speech_string_free(fin);
            assert!(
                en_text.chars().any(|c| c.is_ascii_alphabetic()),
                "expected English text from C API session, got {en_text:?}"
            );
            keytao_speech_close(h);
        }
    }

    // 2. At most 2 packs in memory when switching across 3 distinct packs (zh -> en -> ja).
    let mut rec = Recognizer::open(&cfg_path).expect("open 5-lang");
    let cancel = AtomicBool::new(false);
    assert!(rec.loaded_pack_count() <= 2);
    let _ = rec.transcribe(&zh_pcm, &cancel).unwrap();
    assert_eq!(rec.active_language(), Some("zh"));
    assert!(rec.loaded_pack_count() <= 2);
    let _ = rec.transcribe(&en_pcm, &cancel).unwrap();
    assert_eq!(rec.active_language(), Some("en"));
    assert!(rec.loaded_pack_count() <= 2);
    let _ = rec.transcribe(&ja_pcm, &cancel).unwrap();
    assert_eq!(rec.active_language(), Some("ja"));
    assert_eq!(
        rec.loaded_pack_count(),
        2,
        "pack cache must stay capped at <= 2 packs in memory"
    );
    drop(rec);

    // 3. Small stack (512 KiB, matching macOS/iOS secondary pthread default) must not overflow.
    let cfg_clone = cfg_path.clone();
    let zh_clone = zh_pcm.clone();
    let small_stack_res = thread::Builder::new()
        .name("small-stack-512k".into())
        .stack_size(512 * 1024)
        .spawn(move || {
            let mut r = Recognizer::open_with_threads(&cfg_clone, 2).expect("open on 512k stack");
            let t = r
                .transcribe(&zh_clone, &AtomicBool::new(false))
                .expect("transcribe on 512k stack");
            assert!(!t.is_empty());
        })
        .expect("spawn 512k thread")
        .join();
    assert!(small_stack_res.is_ok(), "small-stack thread failed: {small_stack_res:?}");

    // 4. Missing pack and truncated/damaged initial pack must fail cleanly at open() without panic.
    {
        let (tmp_dmg, dmg_cfg) = build_tinyasr_layout(&data_dir, &[FIVE_LANGS[0]], false);
        // Truncate zh.tzf to 1024 bytes (header magic TZF6 intact, body damaged)
        let pack_file = tmp_dmg.path().join("tinyasr-zh/v1/zh.tzf");
        let mut head = vec![0u8; 1024];
        {
            use std::io::Read;
            let mut f = fs::File::open(&pack_file).unwrap();
            f.read_exact(&mut head).unwrap();
        }
        fs::remove_file(&pack_file).unwrap(); // unlink hardlink before writing!
        fs::write(&pack_file, &head).unwrap();
        assert!(
            Recognizer::open(&dmg_cfg).is_err(),
            "damaged/truncated initial pack must be refused"
        );

        // Missing pack refused
        fs::remove_file(&pack_file).unwrap();
        assert!(check_model(&dmg_cfg).is_err(), "missing pack must fail check_model");
        assert!(Recognizer::open(&dmg_cfg).is_err(), "missing pack must fail open");
    }
}

#[test]
#[ignore = "requires TinyASR test data (KEYTAO_TINYASR_DIR)"]
fn tinyasr_fleurs_84_zh_cer() {
    let Some(data_dir) = tinyasr_data_dir() else {
        return;
    };
    let (_tmp, cfg_path) = build_tinyasr_layout(&data_dir, &[FIVE_LANGS[0]], false);

    // Load reference texts from fleurs/dev.tsv
    let dev_tsv = fs::read_to_string(data_dir.join("fleurs/dev.tsv")).expect("read fleurs/dev.tsv");
    let mut refs: HashMap<String, String> = HashMap::new();
    for line in dev_tsv.lines() {
        let cols: Vec<&str> = line.split('\t').collect();
        if cols.len() >= 3 {
            refs.insert(cols[1].to_string(), cols[2].to_string());
        }
    }

    // Use the exact 84 recordings from out/ta-file.tsv if present, else first 84 sorted zh wavs.
    let wav_paths: Vec<PathBuf> = if let Ok(ta_tsv) = fs::read_to_string(data_dir.join("out/ta-file.tsv")) {
        ta_tsv
            .lines()
            .filter_map(|l| l.split('\t').next())
            .map(|rel| data_dir.join(rel))
            .collect()
    } else {
        sorted_wavs(&data_dir.join("fleurs/zh/dev")).into_iter().take(84).collect()
    };
    assert_eq!(wav_paths.len(), 84, "expected 84 FLEURS zh recordings");

    let mut rec = Recognizer::open(&cfg_path).expect("open zh tinyasr");
    let cancel = AtomicBool::new(false);

    let t0 = Instant::now();
    let cpu0 = process_cpu_seconds();
    let mut total_err = 0usize;
    let mut total_ref = 0usize;
    let mut total_audio_s = 0.0f64;
    let mut exact = 0usize;

    for wav in &wav_paths {
        let fname = wav.file_name().unwrap().to_str().unwrap();
        let ref_text = refs.get(fname).expect("ref text in dev.tsv");
        let pcm = read_wav_pcm16(wav);
        total_audio_s += pcm.len() as f64 / SAMPLE_RATE as f64;
        let hyp = rec.transcribe(&pcm, &cancel).expect("transcribe zh");
        let r = norm_cer_chars(ref_text);
        let h = norm_cer_chars(&hyp);
        let e = edit_distance(&r, &h);
        total_err += e;
        total_ref += r.len();
        if e == 0 {
            exact += 1;
        }
    }

    let wall_s = t0.elapsed().as_secs_f64();
    let cpu_s = process_cpu_seconds() - cpu0;
    let cer_pct = 100.0 * total_err as f64 / total_ref.max(1) as f64;
    println!(
        "FLEURS_84_ZH | n={} | CER={:.2}% ({}/{}) | exact={} | audio={:.1}s | wall={:.2}s | cpu={:.2}s | cpu/s={:.4}",
        wav_paths.len(),
        cer_pct,
        total_err,
        total_ref,
        exact,
        total_audio_s,
        wall_s,
        cpu_s,
        cpu_s / total_audio_s
    );
    assert!(
        cer_pct <= 8.5,
        "FLEURS 84 zh CER {cer_pct:.2}% exceeded 8.5% limit"
    );
}

#[test]
#[ignore = "requires TinyASR test data (KEYTAO_TINYASR_DIR)"]
fn tinyasr_lid_199_five_languages_session() {
    let Some(data_dir) = tinyasr_data_dir() else {
        return;
    };
    let (tmp, cfg_path) = build_tinyasr_layout(&data_dir, FIVE_LANGS, true);
    let last_lang_file = tmp.path().join("tinyasr/last-language");

    // 40 zh + 36 yue + 54 en + 31 ja + 38 ko = 199 recordings matching lid5.tsv,
    // interleaved round-robin so consecutive sessions always start in a DIFFERENT remembered
    // language and must actually take over via LID!
    let mut queues: Vec<(&str, std::collections::VecDeque<PathBuf>)> = vec![
        ("zh", sorted_wavs(&data_dir.join("fleurs/zh/dev")).into_iter().take(40).collect()),
        ("yue", sorted_wavs(&data_dir.join("fleurs/yue/dev")).into_iter().take(36).collect()),
        ("en", sorted_wavs(&data_dir.join("fleurs/en/dev")).into_iter().take(54).collect()),
        ("ja", sorted_wavs(&data_dir.join("fleurs/ja/dev")).into_iter().take(31).collect()),
        ("ko", sorted_wavs(&data_dir.join("fleurs/ko/dev")).into_iter().take(38).collect()),
    ];
    let mut cases: Vec<(&str, PathBuf)> = Vec::with_capacity(199);
    while cases.len() < 199 {
        for (lang, q) in &mut queues {
            if let Some(w) = q.pop_front() {
                cases.push((*lang, w));
            }
        }
    }
    assert_eq!(cases.len(), 199);

    let mut rec = Recognizer::open(&cfg_path).expect("open 5-lang");
    let _ = &last_lang_file;
    let mut right = 0usize;
    let mut per_lang: HashMap<&str, (usize, usize)> = HashMap::new();
    let mut wrong_pairs: HashMap<String, usize> = HashMap::new();
    let t0 = Instant::now();

    for (want, wav) in &cases {
        let pcm = read_wav_pcm16(wav);
        let mut sess = Session::new(rec);
        for chunk in pcm.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        let text = sess.finish().expect("session finish");
        rec = sess.into_recognizer();
        let got = rec.active_language().unwrap_or("").to_string();
        let entry = per_lang.entry(want).or_insert((0, 0));
        entry.1 += 1;
        if got == *want {
            right += 1;
            entry.0 += 1;
        } else {
            *wrong_pairs.entry(format!("{want}->{got}")).or_insert(0) += 1;
            eprintln!("LID_MISS | want={want} got={got} file={} text={text:?}", wav.display());
        }
        assert!(rec.loaded_pack_count() <= 2);
    }

    println!(
        "LID_199_SESSION | right={right}/199 ({:.1}%) | wall={:.2}s | per_lang={:?} | wrong={:?}",
        100.0 * right as f64 / 199.0,
        t0.elapsed().as_secs_f64(),
        per_lang,
        wrong_pairs
    );
    assert!(
        right >= 188,
        "expected >= 188/199 right languages in 5-lang Session, got {right}/199 (wrong={wrong_pairs:?})"
    );
}

#[test]
#[ignore = "requires TinyASR test data (KEYTAO_TINYASR_DIR)"]
fn tinyasr_long_wav_live_vs_sensevoice() {
    let Some(data_dir) = tinyasr_data_dir() else {
        return;
    };
    let Some(sv_model) = sensevoice_model_path() else {
        eprintln!("SKIP: SenseVoice model not found (set KEYTAO_SPEECH_MODEL)");
        return;
    };
    let long_wav = data_dir.join("long.wav");
    if !long_wav.is_file() {
        eprintln!("SKIP: long.wav not found at {}", long_wav.display());
        return;
    }

    let pcm = read_wav_pcm16(&long_wav);
    let audio_s = pcm.len() as f64 / SAMPLE_RATE as f64;
    let (_tmp, ta_cfg) = build_tinyasr_layout(&data_dir, &[FIVE_LANGS[0]], false);
    let threads = recommended_threads();

    let run_live = |label: &str, model: &Path| -> (f64, f64, f64, f64, String) {
        let rec = Recognizer::open_with_threads(model, threads).expect("open");
        let first_text = Arc::new(Mutex::new(None::<f64>));
        let last_cb = Arc::new(Mutex::new(Instant::now()));
        let worst_gap_ms = Arc::new(Mutex::new(0.0f64));
        let ft_cb = Arc::clone(&first_text);
        let lc_cb = Arc::clone(&last_cb);
        let wg_cb = Arc::clone(&worst_gap_ms);
        let wall0 = Instant::now();
        let cpu0 = process_cpu_seconds();
        let mut sess = Session::with_callback(rec, move |u| {
            let now = Instant::now();
            let mut prev = lc_cb.lock().unwrap();
            let gap = now.duration_since(*prev).as_secs_f64() * 1000.0;
            *prev = now;
            let mut wg = wg_cb.lock().unwrap();
            if gap > *wg {
                *wg = gap;
            }
            if !u.fixed.is_empty() || !u.open.is_empty() {
                let mut ft = ft_cb.lock().unwrap();
                if ft.is_none() {
                    *ft = Some(wall0.elapsed().as_secs_f64());
                }
            }
        });
        *last_cb.lock().unwrap() = Instant::now();
        for (i, chunk) in pcm.chunks(FRAME_SAMPLES).enumerate() {
            let due = (i + 1) as f64 * 0.02;
            let now = wall0.elapsed().as_secs_f64();
            if due > now {
                thread::sleep(Duration::from_secs_f64(due - now));
            }
            sess.push(chunk);
        }
        let t_fin = Instant::now();
        let text = sess.finish().expect("finish");
        let finish_ms = t_fin.elapsed().as_secs_f64() * 1000.0;
        let cpu_s = process_cpu_seconds() - cpu0;
        let first_s = first_text.lock().unwrap().unwrap_or(f64::NAN);
        let worst_ms = *worst_gap_ms.lock().unwrap();
        let mut rec = sess.into_recognizer();
        // Also measure longest single 15 s window pass directly for comparison.
        let mut longest_pass_ms = 0.0f64;
        let cancel = AtomicBool::new(false);
        for win in pcm.chunks(SAMPLE_RATE * 15) {
            let tp = Instant::now();
            let _ = rec.transcribe(win, &cancel).unwrap();
            let dt = tp.elapsed().as_secs_f64() * 1000.0;
            if dt > longest_pass_ms {
                longest_pass_ms = dt;
            }
        }
        println!(
            "LONG_WAV_LIVE | {label:10} | threads={threads} | audio={audio_s:.2}s | cpu={cpu_s:.3}s ({:.4}/s) | first_text={first_s:.3}s | worst_gap={worst_ms:.0}ms | longest_15s_pass={longest_pass_ms:.0}ms | finish={finish_ms:.0}ms | chars={}",
            cpu_s / audio_s,
            text.chars().count()
        );
        (cpu_s, first_s, worst_ms, finish_ms, text)
    };

    let (sv_cpu, sv_first, _sv_worst, _sv_fin, sv_text) = run_live("SenseVoice", &sv_model);
    let (ta_cpu, ta_first, _ta_worst, _ta_fin, ta_text) = run_live("TinyASR", &ta_cfg);

    assert!(!sv_text.is_empty());
    assert!(!ta_text.is_empty());
    assert!(
        ta_cpu <= sv_cpu,
        "TinyASR live CPU ({ta_cpu:.3}s) exceeded SenseVoice CPU ({sv_cpu:.3}s)"
    );
    assert!(
        ta_first <= sv_first + 0.3,
        "TinyASR first_text ({ta_first:.3}s) later than SenseVoice ({sv_first:.3}s) + 0.3s"
    );
}

#[test]
#[ignore = "requires TinyASR test data (KEYTAO_TINYASR_DIR)"]
fn tinyasr_quiet_noise_clicks_and_music_give_empty_text() {
    let Some(data_dir) = tinyasr_data_dir() else {
        return;
    };
    let (_tmp, cfg_path) = build_tinyasr_layout(&data_dir, &[FIVE_LANGS[0], FIVE_LANGS[2]], true);
    let mut rec = Recognizer::open(&cfg_path).expect("open");
    let cancel = AtomicBool::new(false);

    let scale_rms = |v: &[f32], target: f32| -> Vec<i16> {
        let sq: f64 = v.iter().map(|&x| f64::from(x) * f64::from(x)).sum();
        let cur = (sq / v.len().max(1) as f64).sqrt() as f32;
        let g = if cur > 1e-9 { target / cur } else { 0.0 };
        v.iter()
            .map(|&x| (x * g * 32767.0).round().clamp(-32768.0, 32767.0) as i16)
            .collect()
    };
    let white_rms = |secs: f32, target_rms: f32, mut seed: u32| -> Vec<i16> {
        let n = (secs * SAMPLE_RATE as f32) as usize;
        let v: Vec<f32> = (0..n)
            .map(|_| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                ((seed >> 8) as f32 / 16777216.0) * 2.0 - 1.0
            })
            .collect();
        scale_rms(&v, target_rms)
    };
    let hum_rms = |secs: f32, freq: f32, target_rms: f32| -> Vec<i16> {
        let n = (secs * SAMPLE_RATE as f32) as usize;
        let v: Vec<f32> = (0..n)
            .map(|i| (2.0 * std::f32::consts::PI * freq * i as f32 / SAMPLE_RATE as f32).sin())
            .collect();
        scale_rms(&v, target_rms)
    };
    let breath_rms = |secs: f32, target_rms: f32| -> Vec<i16> {
        let raw = white_rms(secs, 1.0, 0xCAFE_BABE);
        let mut y = 0.0f32;
        let v: Vec<f32> = raw
            .iter()
            .enumerate()
            .map(|(i, &s)| {
                let x = s as f32 / 32768.0;
                y = 0.85 * y + 0.15 * x;
                let t = i as f32 / SAMPLE_RATE as f32;
                let env = (0.5 - 0.5 * (2.0 * std::f32::consts::PI * 0.4 * t).cos()).powf(1.5);
                y * env
            })
            .collect();
        scale_rms(&v, target_rms)
    };
    let clicks = |secs: f32, interval_s: f32| -> Vec<i16> {
        let n = (secs * SAMPLE_RATE as f32) as usize;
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
    };
    let music = |secs: f32, target_rms: f32| -> Vec<i16> {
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
                let mel_f =
                    ch[2] * if ((t * 4.0) as usize).is_multiple_of(2) { 2.0 } else { 1.5 };
                s += 0.6 * (2.0 * std::f32::consts::PI * mel_f * t).sin();
                s * beat
            })
            .collect();
        scale_rms(&v, target_rms)
    };
    let plucked = |secs: f32, target_rms: f32| -> Vec<i16> {
        let n = (secs * SAMPLE_RATE as f32) as usize;
        let notes: [f32; 8] = [196.0, 246.94, 293.66, 392.0, 329.63, 293.66, 246.94, 220.0];
        let step = SAMPLE_RATE / 4;
        let mut v = vec![0.0f32; n];
        let mut pos = 0usize;
        let mut ni = 0usize;
        while pos < n {
            let f = notes[ni % notes.len()];
            let nd = (SAMPLE_RATE * 12 / 10).min(n - pos);
            for k in 0..nd {
                let t = k as f32 / SAMPLE_RATE as f32;
                let env = (1.0 - (-t * 250.0).exp()) * (-t * 5.0).exp();
                let p = 2.0 * std::f32::consts::PI * f * t;
                v[pos + k] += (p.sin() + 0.5 * (2.0 * p).sin() * (-t * 2.0).exp()) * env;
            }
            pos += step;
            ni += 1;
        }
        scale_rms(&v, target_rms)
    };

    let singing = |secs: f32, target_rms: f32| -> Vec<i16> {
        let n = (secs * SAMPLE_RATE as f32) as usize;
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
        scale_rms(&v, target_rms)
    };
    let applause = |secs: f32, target_rms: f32| -> Vec<i16> {
        let n = (secs * SAMPLE_RATE as f32) as usize;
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
        scale_rms(&buf, target_rms)
    };
    let formant_hum = |secs: f32, target_rms: f32| -> Vec<i16> {
        let n = (secs * SAMPLE_RATE as f32) as usize;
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
        scale_rms(&v, target_rms)
    };

    let cases: Vec<(&str, Vec<i16>)> = vec![
        ("empty", vec![]),
        ("short_299ms", vec![1000i16; 4799]),
        ("silence_3s", vec![0i16; SAMPLE_RATE * 3]),
        ("quiet_noise", white_rms(3.0, 0.004, 0x9E37_79B9)),
        ("white@0.015", white_rms(3.0, 0.015, 0x1111_2222)),
        ("white@0.060", white_rms(3.0, 0.060, 0x1111_2222)),
        ("hum50@0.020", hum_rms(3.0, 50.0, 0.020)),
        ("hum50@0.060", hum_rms(3.0, 50.0, 0.060)),
        ("hum60@0.060", hum_rms(3.0, 60.0, 0.060)),
        ("breath@0.025", breath_rms(3.0, 0.025)),
        ("breath@0.050", breath_rms(3.0, 0.050)),
        ("clicks@0.1s", clicks(3.0, 0.1)),
        ("clicks@0.4s", clicks(3.0, 0.4)),
        ("music@0.02", music(3.0, 0.02)),
        ("music@0.06", music(3.0, 0.06)),
        ("music@0.15", music(3.0, 0.15)),
        ("sing@0.05", singing(3.0, 0.05)),
        ("sing@0.15", singing(3.0, 0.15)),
        ("appl@0.025", applause(3.0, 0.025)),
        ("appl@0.050", applause(3.0, 0.050)),
        ("plucked_5s", plucked(5.0, 0.08)),
        ("fhum_2s", formant_hum(2.0, 0.08)),
    ];

    for (label, pcm) in &cases {
        let t_tr = rec.transcribe(pcm, &cancel).unwrap();
        assert_eq!(t_tr, "", "{label}: TinyASR transcribe must be empty, got {t_tr:?}");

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
        assert_eq!(t_se, "", "{label}: TinyASR session must be empty, got {t_se:?}");
        assert!(!heard_any.load(Ordering::Relaxed), "{label}: heard must remain false");
    }
}

#[test]
#[ignore = "requires TinyASR test data (KEYTAO_TINYASR_DIR)"]
fn tinyasr_takeover_silence_ms_cancel_finish_and_damaged_second_pack() {
    let Some(data_dir) = tinyasr_data_dir() else {
        return;
    };
    let en_wav = sorted_wavs(&data_dir.join("fleurs/en/dev"))[0].clone();
    let zh_wav = sorted_wavs(&data_dir.join("fleurs/zh/dev"))[0].clone();
    let en_pcm = read_wav_pcm16(&en_wav);
    let zh_pcm = read_wav_pcm16(&zh_wav);

    // 1. Takeover after a mid-dictation cut: `zh` is remembered, speaker speaks ~0.85 s English
    //    + 0.85 s pause (forces Cut 1 in `zh` into `fixed` before 1 s speech checkpoint!)
    //    + remaining English -> mid-dictation takeover replaces `fixed` completely with English,
    //    zero Chinese left, `silence_ms` without a jump!
    {
        let (tmp, cfg_path) = build_tinyasr_layout(&data_dir, &[FIVE_LANGS[0], FIVE_LANGS[2]], true);
        fs::write(tmp.path().join("tinyasr/last-language"), "zh").unwrap();
        let rec = Recognizer::open(&cfg_path).expect("open zh+en");
        assert_eq!(rec.active_language(), Some("zh"));

        let cut_at = (SAMPLE_RATE * 85 / 100).min(en_pcm.len());
        let mut paused_en = Vec::with_capacity(en_pcm.len() + SAMPLE_RATE);
        paused_en.extend_from_slice(&en_pcm[..cut_at]);
        paused_en.extend(std::iter::repeat_n(0i16, SAMPLE_RATE * 85 / 100));
        paused_en.extend_from_slice(&en_pcm[cut_at..]);

        let updates = Arc::new(Mutex::new(Vec::<Update>::new()));
        let u_cb = Arc::clone(&updates);
        let mut sess = Session::with_callback(rec, move |u| {
            u_cb.lock().unwrap().push(u);
        });
        for chunk in paused_en.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
            thread::sleep(Duration::from_millis(5));
        }
        let final_text = sess.finish().expect("finish takeover");
        let rec = sess.into_recognizer();

        assert_eq!(rec.active_language(), Some("en"), "must switch to English");
        let saved = fs::read_to_string(tmp.path().join("tinyasr/last-language")).unwrap();
        assert_eq!(saved.trim(), "en", "last-language must be updated to en");
        assert!(
            final_text.chars().any(|c| c.is_ascii_alphabetic()),
            "final text must be English: {final_text:?}"
        );
        assert!(
            !final_text.chars().any(|c| ('\u{4E00}'..='\u{9FFF}').contains(&c)),
            "no Chinese text may remain after English takeover: {final_text:?}"
        );

        // Verify silence_ms never jumped wildly between adjacent updates when heard was unchanged.
        let hist = updates.lock().unwrap();
        for w in hist.windows(2) {
            if w[0].heard && w[1].heard && w[1].silence_ms > w[0].silence_ms {
                let jump = w[1].silence_ms - w[0].silence_ms;
                assert!(
                    jump <= 600,
                    "unexpected silence_ms jump during takeover: {} -> {} (fixed {:?} -> {:?})",
                    w[0].silence_ms,
                    w[1].silence_ms,
                    w[0].fixed,
                    w[1].fixed
                );
            }
        }
    }

    // 2. Finish during a takeover: push English audio fast while `zh` is active and immediately
    //    call `finish()` — must complete cleanly in English with zero Chinese left.
    {
        let (tmp, cfg_path) = build_tinyasr_layout(&data_dir, &[FIVE_LANGS[0], FIVE_LANGS[2]], true);
        fs::write(tmp.path().join("tinyasr/last-language"), "zh").unwrap();
        let rec = Recognizer::open(&cfg_path).expect("open zh+en");
        let mut sess = Session::new(rec);
        // Push first 1.5 s, let live pass / takeover start, then push rest and finish immediately.
        let split = (SAMPLE_RATE * 3 / 2).min(en_pcm.len());
        sess.push(&en_pcm[..split]);
        thread::sleep(Duration::from_millis(30));
        sess.push(&en_pcm[split..]);
        let final_text = sess.finish().expect("finish during takeover");
        let rec = sess.into_recognizer();
        assert_eq!(rec.active_language(), Some("en"));
        assert!(
            !final_text.chars().any(|c| ('\u{4E00}'..='\u{9FFF}').contains(&c)),
            "no Chinese may remain after finish-during-takeover: {final_text:?}"
        );
        assert!(final_text.chars().any(|c| c.is_ascii_alphabetic()));
    }

    // 3. Cancel during a takeover: must abort cleanly with Err(Cancelled) and leave recognizer usable.
    {
        let (tmp, cfg_path) = build_tinyasr_layout(&data_dir, &[FIVE_LANGS[0], FIVE_LANGS[2]], true);
        fs::write(tmp.path().join("tinyasr/last-language"), "zh").unwrap();
        let rec = Recognizer::open_with_threads(&cfg_path, 1).expect("open 1t");
        let mut sess = Session::new(rec);
        let cancel_handle = sess.cancel_handle();
        let mut long_en = Vec::new();
        for _ in 0..3 {
            long_en.extend_from_slice(&en_pcm);
        }
        sess.push(&long_en);
        let fin_thread = thread::spawn(move || {
            let res = sess.finish();
            let rec = sess.into_recognizer();
            (res, rec)
        });
        thread::sleep(Duration::from_millis(20));
        cancel_handle.cancel();
        let (res, mut rec) = fin_thread.join().unwrap();
        assert!(
            matches!(res, Err(Error::Cancelled)),
            "expected Cancelled during takeover, got {res:?}"
        );
        let check = rec
            .transcribe(&zh_pcm, &AtomicBool::new(false))
            .expect("recognizer reusable after cancelled takeover");
        assert!(!check.is_empty());
    }

    // 4. Damaged second pack during dictation (contract §4):
    //    `zh` is healthy and initial, `en` pack is damaged after open -> stay with `zh`, log 1 line,
    //    NO error for the user!
    {
        let (tmp, cfg_path) = build_tinyasr_layout(&data_dir, &[FIVE_LANGS[0], FIVE_LANGS[2]], true);
        fs::write(tmp.path().join("tinyasr/last-language"), "zh").unwrap();
        // Damage en-es-it-pt.tzf (keep valid TZF magic >= 64 B so open() succeeds on zh,
        // while loading en pack during takeover fails cleanly).
        let en_pack = tmp.path().join("tinyasr-en-es-it-pt/v1/en-es-it-pt.tzf");
        let mut dmg = b"TZF6".to_vec();
        dmg.resize(512, 0xFF);
        fs::remove_file(&en_pack).unwrap();
        fs::write(&en_pack, &dmg).unwrap();

        let rec = Recognizer::open(&cfg_path).expect("open succeeds with healthy initial zh");
        let mut sess = Session::new(rec);
        for chunk in en_pcm.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        let res = sess.finish();
        let rec = sess.into_recognizer();
        assert!(
            res.is_ok(),
            "damaged second pack during takeover must NOT error for user, got {res:?}"
        );
        assert_eq!(
            rec.active_language(),
            Some("zh"),
            "must stay with current language when second pack cannot be loaded"
        );
    }
}

/// A long dictation whose language is never sure (here: the languages change every few seconds)
/// must not lose words when the closing check switches the language after all.
#[test]
#[ignore = "requires TinyASR test data (KEYTAO_TINYASR_DIR)"]
fn tinyasr_long_unsure_dictation_keeps_every_word() {
    let Some(data_dir) = tinyasr_data_dir() else {
        return;
    };
    let wavs: Vec<Vec<PathBuf>> = ["ja", "ko", "yue", "zh", "en"]
        .iter()
        .map(|l| sorted_wavs(&data_dir.join(format!("fleurs/{l}/dev"))))
        .collect();
    // Five orders of the languages, side by side.
    let run = |start: usize| -> bool {
        let mut pcm = Vec::new();
        let mut i = 0;
        while pcm.len() < SAMPLE_RATE * 120 {
            let lang = &wavs[(start + i) % 5];
            let wav = read_wav_pcm16(&lang[i % lang.len()]);
            pcm.extend_from_slice(&wav[..wav.len().min(SAMPLE_RATE * 2)]);
            pcm.extend(std::iter::repeat_n(0i16, SAMPLE_RATE));
            i += 1;
        }
        let dictate = |langs: &[(&str, &str, &str, &str)]| {
            let (tmp, cfg_path) = build_tinyasr_layout(&data_dir, langs, true);
            fs::write(tmp.path().join("tinyasr/last-language"), "ko").unwrap();
            let rec = Recognizer::open_with_threads(&cfg_path, 1).expect("open");
            let mut sess = Session::new(rec);
            for chunk in pcm.chunks(FRAME_SAMPLES) {
                sess.push(chunk);
            }
            let text = norm_cer_chars(&sess.finish().expect("finish"));
            let active = sess.into_recognizer().active_language().unwrap().to_owned();
            (text.len(), active)
        };
        let (got, active) = dictate(FIVE_LANGS);
        // The same recording with only the final language switched on: nothing to detect.
        let only: Vec<_> = FIVE_LANGS.iter().copied().filter(|l| l.0 == active).collect();
        let (want, _) = dictate(&only);
        println!("LONG_UNSURE | start={start} active={active} got={got} want={want}");
        assert!(got * 10 >= want * 9, "words lost: {got} of {want} characters left ({active})");
        active != "ko"
    };
    let switched = thread::scope(|s| {
        let runs: Vec<_> = (0..5).map(|start| s.spawn({ let run = &run; move || run(start) })).collect();
        runs.into_iter().map(|r| r.join().unwrap()).filter(|&b| b).count()
    });
    assert!(switched > 0, "no recording made the language switch");
}

/// A kept-open recognizer loads the second pack only when the language changes: folders or files
/// replaced by links since then must not lead it outside the models folder.
#[cfg(unix)]
#[test]
#[ignore = "requires TinyASR test data (KEYTAO_TINYASR_DIR)"]
fn tinyasr_paths_are_checked_again_when_a_pack_is_loaded_late() {
    let Some(data_dir) = tinyasr_data_dir() else {
        return;
    };
    let en = read_wav_pcm16(&sorted_wavs(&data_dir.join("fleurs/en/dev"))[0]);
    let run = |link: Option<&str>| {
        let (tmp, cfg_path) = build_tinyasr_layout(&data_dir, &[FIVE_LANGS[0], FIVE_LANGS[2]], true);
        let outside = TempDir::new().unwrap();
        fs::write(tmp.path().join("tinyasr/last-language"), "zh").unwrap();
        let rec = Recognizer::open_with_threads(&cfg_path, 2).expect("open");
        if let Some(rel) = link {
            let moved = outside.path().join("moved");
            fs::rename(tmp.path().join(rel), &moved).expect("move away");
            std::os::unix::fs::symlink(&moved, tmp.path().join(rel)).expect("link");
        }
        let mut sess = Session::new(rec);
        for chunk in en.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        sess.finish().expect("finish");
        sess.into_recognizer().active_language().unwrap().to_owned()
    };
    assert_eq!(run(None), "en");
    for rel in ["tinyasr-en-es-it-pt", "tinyasr-en-es-it-pt/v1", "tinyasr-vad/v1/silero_vad.onnx"] {
        assert_eq!(run(Some(rel)), "zh", "{rel} was followed");
    }
}

/// A short first word that the last language does not understand comes back once the right
/// language is found.
#[test]
#[ignore = "requires TinyASR test data (KEYTAO_TINYASR_DIR)"]
fn tinyasr_short_first_word_survives_the_language_change() {
    let Some(data_dir) = tinyasr_data_dir() else {
        return;
    };
    let (zh, en) = (FIVE_LANGS[0], FIVE_LANGS[2]);
    let open = |langs: &[(&str, &str, &str, &str)]| {
        let (tmp, cfg_path) = build_tinyasr_layout(&data_dir, langs, true);
        fs::write(tmp.path().join("tinyasr/last-language"), langs[0].0).unwrap();
        (Recognizer::open_with_threads(&cfg_path, 2).expect("open"), tmp)
    };
    let dictate = |langs: &[(&str, &str, &str, &str)], pcm: &[i16]| {
        let (rec, _tmp) = open(langs);
        let mut sess = Session::new(rec);
        for chunk in pcm.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        sess.finish().expect("finish")
    };
    let ((mut zh_rec, _a), (mut en_rec, _b)) = (open(&[zh]), open(&[en]));
    let cancel = AtomicBool::new(false);
    let wavs: Vec<_> = sorted_wavs(&data_dir.join("fleurs/en/dev"))
        .iter()
        .take(6)
        .map(|p| read_wav_pcm16(p))
        .collect();
    let mut cases = 0;
    for clip in &wavs {
        for start_ms in (0..3000).step_by(100) {
            for dur_ms in [220, 260, 320] {
                let (from, len) = (SAMPLE_RATE * start_ms / 1000, SAMPLE_RATE * dur_ms / 1000);
                if from + len > clip.len() || cases == 6 {
                    continue;
                }
                let mut pcm = vec![0i16; SAMPLE_RATE / 5];
                pcm.extend_from_slice(&clip[from..from + len]);
                pcm.extend(std::iter::repeat_n(0i16, SAMPLE_RATE));
                if en_rec.transcribe(&pcm, &cancel).unwrap().trim().is_empty()
                    || !zh_rec.transcribe(&pcm, &cancel).unwrap().trim().is_empty()
                {
                    continue;
                }
                cases += 1;
                pcm.extend_from_slice(&wavs[0]);
                let (got, want) = (dictate(&[zh, en], &pcm), dictate(&[en], &pcm));
                println!("SHORT_FIRST_WORD | {start_ms} ms + {dur_ms} ms: {got}");
                assert_eq!(got, want);
            }
        }
    }
    assert!(cases > 0, "no short word that only one language understands");
}

/// More than a minute of room noise before the first word does not use up what is kept for a
/// language change, and brings no invented words.
#[test]
#[ignore = "requires TinyASR test data (KEYTAO_TINYASR_DIR)"]
fn tinyasr_long_noise_before_the_first_word_keeps_the_language_change() {
    let Some(data_dir) = tinyasr_data_dir() else {
        return;
    };
    let en = read_wav_pcm16(&sorted_wavs(&data_dir.join("fleurs/en/dev"))[0]);
    let mut seed = 0xA1B2_C3D4_u32;
    let mut pcm: Vec<i16> = (0..SAMPLE_RATE * 75)
        .map(|_| {
            seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            (seed >> 8) as i16 % 700
        })
        .collect();
    pcm.extend(std::iter::repeat_n(0i16, SAMPLE_RATE / 2));
    let dictate = |pcm: &[i16]| {
        let (tmp, cfg_path) = build_tinyasr_layout(&data_dir, &[FIVE_LANGS[0], FIVE_LANGS[2]], true);
        fs::write(tmp.path().join("tinyasr/last-language"), "zh").unwrap();
        let mut sess = Session::new(Recognizer::open_with_threads(&cfg_path, 2).expect("open"));
        for chunk in pcm.chunks(FRAME_SAMPLES) {
            sess.push(chunk);
        }
        let text = sess.finish().expect("finish");
        (text, sess.into_recognizer().active_language().unwrap().to_owned())
    };
    pcm.extend_from_slice(&en);
    let (got, active) = dictate(&pcm);
    println!("LONG_NOISE_FIRST | {active}: {got}");
    assert_eq!((got, active), dictate(&en));
}
