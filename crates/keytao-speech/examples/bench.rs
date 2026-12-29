//! Benchmark & memory-stability harness for keytao-speech (SenseVoice GGUF and TinyASR config).
//!
//! Usage:
//!   cargo run --release -p keytao-speech --example bench -- <mode> <model.gguf|tinyasr.json> <samples_dir|audio.wav> [threads]
//! Modes:
//!   table      - 2, 5, 10, 30 s timing with 1, 2, 4 threads
//!   loop200    - 200 runs of varying lengths + RSS report (for leak/memory proof)
//!   session5m  - 5-minute streaming session (memory & per-run time stability)
//!   live       - live real-time streaming latency, CPU load, and finish time (works on samples_dir or a single .wav)
//!   mem        - open/run/drop memory probe (run under `footprint` or `/usr/bin/time -l`)

use std::env;
use std::fs;
use std::path::Path;
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use keytao_speech::audio::{FRAME_SAMPLES, SAMPLE_RATE};
use keytao_speech::{Recognizer, Session, simd_variant};

fn read_wav_pcm16(path: &Path) -> Vec<i16> {
    let bytes = fs::read(path).expect("read wav");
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
    panic!("wav missing data chunk");
}

fn repeat_to_len(src: &[i16], target_len: usize) -> Vec<i16> {
    let mut out = Vec::with_capacity(target_len);
    while out.len() < target_len {
        let take = (target_len - out.len()).min(src.len());
        out.extend_from_slice(&src[..take]);
    }
    out
}

#[cfg(unix)]
fn current_rss_mib() -> f64 {
    #[cfg(target_os = "macos")]
    {
        // Use mach task_info for current resident memory (not peak maxrss).
        let out = std::process::Command::new("ps")
            .args(["-o", "rss=", "-p", &std::process::id().to_string()])
            .output()
            .ok();
        if let Some(o) = out
            && let Ok(kb) = String::from_utf8_lossy(&o.stdout).trim().parse::<f64>()
        {
            return kb / 1024.0;
        }
        0.0
    }
    #[cfg(not(target_os = "macos"))]
    {
        if let Ok(s) = fs::read_to_string("/proc/self/statm") {
            let pages: f64 = s.split_whitespace().nth(1).and_then(|v| v.parse().ok()).unwrap_or(0.0);
            return pages * 4096.0 / (1024.0 * 1024.0);
        }
        0.0
    }
}

#[cfg(not(unix))]
fn current_rss_mib() -> f64 {
    0.0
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

fn main() {
    let args: Vec<String> = env::args().collect();
    if args.len() < 4 {
        eprintln!(
            "usage: bench <table|loop200|session5m|live|mem> <model.gguf|tinyasr.json> <samples_dir|audio.wav> [threads]"
        );
        std::process::exit(2);
    }
    let mode = args[1].as_str();
    let model = Path::new(&args[2]);
    let input_path = Path::new(&args[3]);
    let threads_arg: Option<usize> = args.get(4).and_then(|s| s.parse().ok());

    println!("simd_variant = {}", simd_variant());

    if mode == "live" && input_path.is_file() {
        let pcm = read_wav_pcm16(input_path);
        let audio_s = pcm.len() as f64 / SAMPLE_RATE as f64;
        let threads = threads_arg.unwrap_or_else(keytao_speech::recommended_threads);
        let t_open = Instant::now();
        let rec = Recognizer::open_with_threads(model, threads).expect("open");
        let open_ms = t_open.elapsed().as_secs_f64() * 1000.0;
        let first_text = Arc::new(Mutex::new(None::<f64>));
        let last_update = Arc::new(Mutex::new(Instant::now()));
        let max_gap_ms = Arc::new(Mutex::new(0.0f64));
        let ft_cb = Arc::clone(&first_text);
        let lu_cb = Arc::clone(&last_update);
        let mg_cb = Arc::clone(&max_gap_ms);
        let wall0 = Instant::now();
        let cpu0 = process_cpu_seconds();
        let mut sess = Session::with_callback(rec, move |u| {
            let now = Instant::now();
            let mut prev = lu_cb.lock().unwrap();
            let gap = now.duration_since(*prev).as_secs_f64() * 1000.0;
            *prev = now;
            let mut mg = mg_cb.lock().unwrap();
            if gap > *mg {
                *mg = gap;
            }
            if !u.fixed.is_empty() || !u.open.is_empty() {
                let mut ft = ft_cb.lock().unwrap();
                if ft.is_none() {
                    *ft = Some(wall0.elapsed().as_secs_f64());
                }
            }
        });
        *last_update.lock().unwrap() = Instant::now();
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
        let wall_s = wall0.elapsed().as_secs_f64();
        let cpu_s = process_cpu_seconds() - cpu0;
        let rec = sess.into_recognizer();
        let first_s = first_text.lock().unwrap().unwrap_or(f64::NAN);
        let worst_gap_ms = *max_gap_ms.lock().unwrap();
        println!(
            "live file={} threads={} lang={:?} open={open_ms:.0}ms audio={audio_s:.2}s wall={wall_s:.2}s cpu={cpu_s:.3}s cpu/s={:.4} first_text={first_s:.3}s worst_gap={worst_gap_ms:.0}ms finish={finish_ms:.0}ms",
            input_path.display(),
            threads,
            rec.active_language(),
            cpu_s / audio_s.max(1e-6),
        );
        println!("text={text}");
        return;
    }

    let samples_dir = input_path;
    let zh = read_wav_pcm16(&samples_dir.join("zh.wav"));
    let en = read_wav_pcm16(&samples_dir.join("en.wav"));

    match mode {
        "table" => {
            let cancel = AtomicBool::new(false);
            let mut combined = zh.clone();
            combined.extend_from_slice(&en);
            for threads in [1usize, 2, 4] {
                let mut rec = Recognizer::open_with_threads(model, threads).expect("open");
                // Warmup once
                let _ = rec.transcribe(&zh, &cancel).unwrap();
                print!("threads={threads}:");
                for secs in [2usize, 5, 10, 30] {
                    let clip = repeat_to_len(&combined, secs * SAMPLE_RATE);
                    let mut best = Duration::MAX;
                    for _ in 0..3 {
                        let t0 = Instant::now();
                        let _ = rec.transcribe(&clip, &cancel).unwrap();
                        best = best.min(t0.elapsed());
                    }
                    print!("  {secs}s={:.3}s", best.as_secs_f64());
                }
                println!();
            }
        }
        "loop200" => {
            let cancel = AtomicBool::new(false);
            let mut rec = Recognizer::open(model).expect("open");
            // Trim leading 700 ms silence from zh.wav so even the shortest 500 ms slice has speech.
            let zh_body = &zh[SAMPLE_RATE * 7 / 10..SAMPLE_RATE * 5 + SAMPLE_RATE / 10];
            let lengths_ms = [500usize, 1200, 2500, 4000, 5600, 8000, 10000, 1500, 3200, 6000];
            let rss_start = current_rss_mib();
            let mut rss_after_10 = 0.0;
            for i in 0..200 {
                let len = lengths_ms[i % lengths_ms.len()] * SAMPLE_RATE / 1000;
                let clip = repeat_to_len(zh_body, len);
                let text = rec.transcribe(&clip, &cancel).expect("transcribe");
                assert!(!text.is_empty(), "empty text at run {i} (len={len})");
                if i == 9 {
                    rss_after_10 = current_rss_mib();
                }
                if (i + 1) % 50 == 0 {
                    println!("run {:3}/200 rss={:.1} MiB", i + 1, current_rss_mib());
                }
            }
            let rss_end = current_rss_mib();
            println!(
                "loop200 summary: start={rss_start:.1} MiB, after10={rss_after_10:.1} MiB, end={rss_end:.1} MiB, delta(10->200)={:.1} MiB",
                rss_end - rss_after_10
            );
            drop(rec);
            println!("after drop: rss={:.1} MiB", current_rss_mib());
        }
        "session5m" => {
            // 5 minutes = 300 s of speech + 0.8 s pauses (~45 utterances), paced per utterance
            // so the worker processes each cut in turn and we observe steady-state RSS and per-cut latency.
            let pause = vec![0i16; SAMPLE_RATE * 8 / 10];
            let rec = Recognizer::open(model).expect("open");
            let cuts_done = Arc::new(Mutex::new((0usize, Vec::<f64>::new(), Vec::<f64>::new())));
            let cb_state = Arc::clone(&cuts_done);
            let mut sess = Session::with_callback(rec, move |u| {
                if !u.fixed.is_empty() && u.open.is_empty() {
                    let mut g = cb_state.lock().unwrap();
                    g.0 += 1;
                }
            });

            let mut total_samples = 0usize;
            let target_samples = 300 * SAMPLE_RATE;
            let mut utt_idx = 0usize;
            while total_samples < target_samples {
                let seg = if utt_idx.is_multiple_of(2) { &zh } else { &en };
                let expected_cuts = utt_idx + 1;
                let t0 = Instant::now();
                for chunk in seg.chunks(FRAME_SAMPLES) {
                    sess.push(chunk);
                    total_samples += chunk.len();
                }
                for chunk in pause.chunks(FRAME_SAMPLES) {
                    sess.push(chunk);
                    total_samples += chunk.len();
                }
                // Wait for this utterance's cut to finish so queue stays realistic (not 5 min buffered at once).
                while cuts_done.lock().unwrap().0 < expected_cuts {
                    thread::sleep(Duration::from_millis(5));
                }
                let dt_ms = t0.elapsed().as_secs_f64() * 1000.0;
                let rss = current_rss_mib();
                {
                    let mut g = cuts_done.lock().unwrap();
                    g.1.push(dt_ms);
                    g.2.push(rss);
                }
                utt_idx += 1;
                if utt_idx.is_multiple_of(9) {
                    println!(
                        "utterance {:2} ({:3}s pushed): cut_time={:.0} ms, rss={:.1} MiB",
                        utt_idx,
                        total_samples / SAMPLE_RATE,
                        dt_ms,
                        rss
                    );
                }
            }
            let text = sess.finish().expect("finish 5m");
            let rec = sess.into_recognizer();
            let g = cuts_done.lock().unwrap();
            let first5 = g.1.iter().take(5).sum::<f64>() / 5.0;
            let last5 = g.1.iter().rev().take(5).sum::<f64>() / 5.0;
            let rss_5 = g.2.get(4).copied().unwrap_or(0.0);
            let rss_end = *g.2.last().unwrap_or(&0.0);
            println!(
                "session5m summary: utterances={}, audio={}s, chars={}, cut_avg_first5={:.0} ms, cut_avg_last5={:.0} ms, rss_utt5={:.1} MiB, rss_end={:.1} MiB, delta={:.1} MiB",
                utt_idx,
                total_samples / SAMPLE_RATE,
                text.chars().count(),
                first5,
                last5,
                rss_5,
                rss_end,
                rss_end - rss_5
            );
            drop(rec);
        }
        "live" => {
            // Measure time from actual end of the last word (5.08 s in zh.wav, trimming the 540 ms trailing silence)
            // until it appears in `open`, plus CPU load during speech.
            let zh_speech = &zh[..SAMPLE_RATE * 5 + SAMPLE_RATE * 8 / 100]; // 5.08 s
            for threads in [1usize, 2, 4] {
                let rec = Recognizer::open_with_threads(model, threads).expect("open");
                // Target keyword at the very end of zh_speech ("下午5点")
                let first_seen = Arc::new(Mutex::new(None::<Instant>));
                let seen_cb = Arc::clone(&first_seen);
                let mut sess = Session::with_callback(rec, move |u| {
                    if u.open.contains("下午5点") || u.fixed.contains("下午5点") {
                        let mut g = seen_cb.lock().unwrap();
                        if g.is_none() {
                            *g = Some(Instant::now());
                        }
                    }
                });
                let cpu0 = process_cpu_seconds();
                let wall0 = Instant::now();
                for chunk in zh_speech.chunks(FRAME_SAMPLES) {
                    sess.push(chunk);
                    thread::sleep(Duration::from_millis(20));
                }
                let word_end = Instant::now();
                // Push up to 1.0 s trailing silence in real time until the final word appears.
                let tail = vec![0i16; SAMPLE_RATE];
                for chunk in tail.chunks(FRAME_SAMPLES) {
                    sess.push(chunk);
                    thread::sleep(Duration::from_millis(20));
                    if first_seen.lock().unwrap().is_some() {
                        break;
                    }
                }
                let wall_dt = wall0.elapsed().as_secs_f64();
                let cpu_dt = process_cpu_seconds() - cpu0;
                let _ = sess.finish().unwrap();
                let latency_ms = first_seen
                    .lock()
                    .unwrap()
                    .map(|t| {
                        if t >= word_end {
                            t.duration_since(word_end).as_secs_f64() * 1000.0
                        } else {
                            -(word_end.duration_since(t).as_secs_f64() * 1000.0)
                        }
                    })
                    .unwrap_or(f64::NAN);
                println!(
                    "live threads={threads}: word_end_to_open={latency_ms:.0} ms, cpu_load={:.1}% (cpu={cpu_dt:.2}s / wall={wall_dt:.2}s)",
                    (cpu_dt / wall_dt) * 100.0
                );
            }
        }
        "mem" => {
            let cancel = AtomicBool::new(false);
            println!("before open: rss={:.1} MiB", current_rss_mib());
            let mut rec = Recognizer::open(model).expect("open");
            println!("after open:  rss={:.1} MiB", current_rss_mib());
            let text = rec.transcribe(&zh, &cancel).expect("transcribe");
            println!("after run 1: rss={:.1} MiB text={text}", current_rss_mib());
            let text2 = rec.transcribe(&en, &cancel).expect("transcribe");
            println!("after run 2: rss={:.1} MiB text={text2}", current_rss_mib());
            drop(rec);
            println!("after drop:  rss={:.1} MiB", current_rss_mib());
        }
        other => {
            eprintln!("unknown mode: {other}");
            std::process::exit(2);
        }
    }
}
