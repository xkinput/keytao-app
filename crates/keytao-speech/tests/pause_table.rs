//! Measurement & regression table for streaming pause detection (`silence_ms`).
//!
//! Two halves:
//! - **Speaking**: largest `silence_ms` until the last spoken word must stay <= 1800 ms and the
//!   way-out must never fire (whispering is measured and reported explicitly).
//! - **Finished**: reaches `silence_ms >= 2000` after the last word within 2.0..=3.2 s for quiet
//!   and ordinary room sound (>= 12 dB below the voice, including +12 dB AGC), and at the latest
//!   at the way-out for louder sound without words (music / loud noise within 12 dB of voice).
//!
//! Split into **Tuned (dev)** and **Untouched (held-out)** voice/seed partitions, and into ~1 min
//! ignored model test functions so at most two model runs execute at once.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use keytao_speech::audio::{FRAME_SAMPLES, SAMPLE_RATE, rms_level};
use keytao_speech::{Recognizer, Session, Update};
use tempfile::TempDir;

const SPEAKING_MAX_SIL_MS: u32 = 1800;
const ORDINARY_MIN_HIT_MS: usize = 2000;
const ORDINARY_MAX_HIT_MS: usize = 3200;
/// Maximum allowed hit time for louder non-speech (music / loud noise within 12 dB of voice).
/// Matches the decoded way-out ceiling plus live-pass cadence margin.
const LOUD_NONSPEECH_MAX_HIT_MS: usize = 10_500;

fn report_only() -> bool {
    std::env::var("KEYTAO_PAUSE_TABLE_REPORT_ONLY")
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        .unwrap_or(false)
}

fn model_path() -> PathBuf {
    PathBuf::from(
        std::env::var("KEYTAO_SPEECH_MODEL")
            .expect("set KEYTAO_SPEECH_MODEL to run ignored model tests"),
    )
}

fn samples_dir() -> PathBuf {
    if let Ok(d) = std::env::var("KEYTAO_SPEECH_SAMPLES_DIR") {
        return PathBuf::from(d);
    }
    model_path()
        .parent()
        .expect("model parent dir")
        .to_path_buf()
}

fn read_wav_pcm16(path: &Path) -> Vec<i16> {
    let bytes = fs::read(path).expect("read wav");
    assert!(bytes.len() > 44 && &bytes[0..4] == b"RIFF", "not RIFF wav");
    let mut pos = 12usize;
    while pos + 8 <= bytes.len() {
        let tag = &bytes[pos..pos + 4];
        let size = u32::from_le_bytes(bytes[pos + 4..pos + 8].try_into().unwrap()) as usize;
        pos += 8;
        if tag == b"data" {
            let end = (pos + size).min(bytes.len());
            let mut out = Vec::with_capacity((end - pos) / 2);
            for &ch in bytes[pos..end].as_chunks::<2>().0 {
                out.push(i16::from_le_bytes(ch));
            }
            return out;
        }
        pos = pos.saturating_add(size + (size & 1));
    }
    panic!("missing data chunk in {}", path.display());
}

fn trim_edges(pcm: &[i16], rms_thresh: f32, pad_ms: usize) -> Vec<i16> {
    let pad = SAMPLE_RATE * pad_ms / 1000;
    let n_frames = pcm.len() / FRAME_SAMPLES;
    let mut first = None;
    let mut last = None;
    for i in 0..n_frames {
        let s = i * FRAME_SAMPLES;
        if rms_level(&pcm[s..s + FRAME_SAMPLES]) >= rms_thresh {
            if first.is_none() {
                first = Some(s);
            }
            last = Some(s + FRAME_SAMPLES);
        }
    }
    let Some(f) = first else {
        return pcm.to_vec();
    };
    let l = last.unwrap_or(pcm.len());
    let start = f.saturating_sub(pad);
    let end = (l + pad).min(pcm.len());
    pcm[start..end].to_vec()
}

fn say_pcm(dir: &TempDir, voice: &str, text: &str, rate: Option<u32>, tag: &str) -> Vec<i16> {
    let path = dir.path().join(format!("{tag}.wav"));
    let mut cmd = Command::new("say");
    cmd.arg("-v").arg(voice);
    if let Some(r) = rate {
        cmd.arg("-r").arg(r.to_string());
    }
    cmd.arg("-o")
        .arg(&path)
        .arg("--data-format=LEI16@16000")
        .arg(text);
    let status = cmd.status().expect("run macOS say");
    assert!(status.success(), "say failed for voice={voice} text={text}");
    let raw = read_wav_pcm16(&path);
    trim_edges(&raw, 0.004, 40)
}

fn dbfs_to_rms(dbfs: f32) -> f32 {
    10.0f32.powf(dbfs / 20.0)
}

fn rms_to_dbfs(rms: f32) -> f32 {
    20.0 * rms.max(1e-6).log10()
}

fn active_rms(pcm: &[i16]) -> f32 {
    let mut vals: Vec<f32> = pcm
        .as_chunks::<FRAME_SAMPLES>()
        .0
        .iter()
        .map(|c| rms_level(c))
        .filter(|&r| r >= 0.005)
        .collect();
    if vals.is_empty() {
        return rms_level(pcm);
    }
    vals.sort_by(|a, b| a.total_cmp(b));
    vals[vals.len() / 2]
}

fn scale_pcm_to_rms(pcm: &[i16], target_rms: f32) -> Vec<i16> {
    let cur = active_rms(pcm);
    let g = if cur > 1e-6 { target_rms / cur } else { 1.0 };
    pcm.iter()
        .map(|&s| (s as f32 * g).round().clamp(-32768.0, 32767.0) as i16)
        .collect()
}

fn scale_f32_to_rms(v: &[f32], target_rms: f32) -> Vec<i16> {
    let sq: f64 = v.iter().map(|&x| f64::from(x) * f64::from(x)).sum();
    let cur = (sq / v.len().max(1) as f64).sqrt() as f32;
    let g = if cur > 1e-9 { target_rms / cur } else { 0.0 };
    v.iter()
        .map(|&x| (x * g * 32767.0).round().clamp(-32768.0, 32767.0) as i16)
        .collect()
}

fn scale_pcm_db(pcm: &[i16], delta_db: f32) -> Vec<i16> {
    let g = 10.0f32.powf(delta_db / 20.0);
    pcm.iter()
        .map(|&s| (s as f32 * g).round().clamp(-32768.0, 32767.0) as i16)
        .collect()
}

fn mix_add(a: &[i16], b: &[i16]) -> Vec<i16> {
    a.iter()
        .enumerate()
        .map(|(i, &x)| x.saturating_add(b[i % b.len()]))
        .collect()
}

fn silence_pcm(ms: usize) -> Vec<i16> {
    vec![0i16; SAMPLE_RATE * ms / 1000]
}

/// Extends the voiced vowel core of `src` by overlap-adding a steady pitch-periodic segment
/// to `target_ms`, mimicking a drawn-out hesitation filler like "嗯————" or "那个————".
fn stretch_voiced_core(src: &[i16], target_ms: usize) -> Vec<i16> {
    let target_len = SAMPLE_RATE * target_ms / 1000;
    if src.len() < FRAME_SAMPLES * 8 {
        return src.to_vec();
    }
    // Find loudest frame in the middle 60% of the syllable.
    let lo = src.len() / 5;
    let hi = (src.len() * 4 / 5).max(lo + FRAME_SAMPLES);
    let mut best_pos = lo;
    let mut best_rms = 0.0f32;
    let mut pos = lo;
    while pos + FRAME_SAMPLES <= hi {
        let r = rms_level(&src[pos..pos + FRAME_SAMPLES]);
        if r > best_rms {
            best_rms = r;
            best_pos = pos;
        }
        pos += FRAME_SAMPLES / 2;
    }
    // Extract a ~120 ms core around the loudest vowel and find its pitch period via autocorr.
    let core_len = (SAMPLE_RATE * 12 / 100).min(src.len().saturating_sub(best_pos));
    let core = &src[best_pos..best_pos + core_len];
    let mut best_lag = 80usize;
    let mut best_corr = -1.0f32;
    for lag in 40..=180 {
        if lag + 240 >= core.len() {
            break;
        }
        let mut dot = 0.0f32;
        let mut e0 = 0.0f32;
        let mut e1 = 0.0f32;
        for i in 0..240 {
            let a = core[i] as f32;
            let b = core[i + lag] as f32;
            dot += a * b;
            e0 += a * a;
            e1 += b * b;
        }
        if e0 > 1.0 && e1 > 1.0 {
            let r = dot / (e0 * e1).sqrt();
            if r > best_corr {
                best_corr = r;
                best_lag = lag;
            }
        }
    }
    let period = &core[..best_lag];
    let mut out = Vec::with_capacity(target_len + src.len());
    let attack_end = (best_pos + best_lag).min(src.len());
    out.extend_from_slice(&src[..attack_end]);
    while out.len() < target_len {
        // Gentle natural pitch/amplitude breath modulation (+/- 8%).
        let t = out.len() as f32 / SAMPLE_RATE as f32;
        let mod_amp = 0.92 + 0.08 * (2.0 * std::f32::consts::PI * 1.1 * t).sin();
        for &s in period {
            out.push((s as f32 * mod_amp).round().clamp(-32768.0, 32767.0) as i16);
        }
    }
    // Smooth 40 ms fade out.
    let fade = (SAMPLE_RATE * 40 / 1000).min(out.len());
    let n = out.len();
    for k in 0..fade {
        let g = (fade - k) as f32 / fade as f32;
        out[n - fade + k] = (out[n - fade + k] as f32 * g) as i16;
    }
    out
}

/// Synthetic formant vowel (fundamental + 2nd..5th harmonics with formant weighting).
fn make_formant_vowel(ms: usize, f0_hz: f32, dbfs: f32) -> Vec<i16> {
    let n = SAMPLE_RATE * ms / 1000;
    let v: Vec<f32> = (0..n)
        .map(|i| {
            let t = i as f32 / SAMPLE_RATE as f32;
            let f0 = f0_hz * (1.0 + 0.012 * (2.0 * std::f32::consts::PI * 3.5 * t).sin());
            let p = 2.0 * std::f32::consts::PI * f0 * t;
            let sig = 0.55 * p.sin()
                + 0.85 * (2.0 * p).sin()
                + 0.70 * (3.0 * p).sin()
                + 0.45 * (4.0 * p).sin()
                + 0.25 * (5.0 * p).sin();
            let env = (t * 25.0).min(1.0) * (((n - 1 - i) as f32 / SAMPLE_RATE as f32) * 25.0).min(1.0);
            sig * env
        })
        .collect();
    scale_f32_to_rms(&v, dbfs_to_rms(dbfs))
}

fn next_rand(seed: &mut u32) -> f32 {
    *seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
    (*seed >> 8) as f32 / 16777216.0
}

/// Pink-colored room noise with Poisson-spaced 40..400 ms bursts.
fn make_pink_poisson_room(secs: f32, dbfs: f32, mut seed: u32) -> Vec<i16> {
    let n = (secs * SAMPLE_RATE as f32) as usize;
    let (mut b0, mut b1, mut b2) = (0.0f32, 0.0f32, 0.0f32);
    let mut raw = Vec::with_capacity(n);
    for _ in 0..n {
        let w = next_rand(&mut seed) * 2.0 - 1.0;
        b0 = 0.997 * b0 + w * 0.029;
        b1 = 0.985 * b1 + w * 0.032;
        b2 = 0.950 * b2 + w * 0.048;
        raw.push(b0 + b1 + b2 + w * 0.02);
    }
    let mut env = vec![0.18f32; n];
    let mut pos = (0.20 * SAMPLE_RATE as f32) as usize;
    let edge = SAMPLE_RATE / 100;
    while pos < n {
        let dur_ms = 40.0 + next_rand(&mut seed) * 360.0;
        let dur = ((dur_ms / 1000.0) * SAMPLE_RATE as f32) as usize;
        let end = (pos + dur).min(n);
        let gain = 0.75 + next_rand(&mut seed) * 0.50;
        for (k, slot) in env[pos..end].iter_mut().enumerate() {
            let rem = end - pos - 1 - k;
            let f_in = if k < edge { k as f32 / edge as f32 } else { 1.0 };
            let f_out = if rem < edge { rem as f32 / edge as f32 } else { 1.0 };
            *slot = slot.max(gain * f_in.min(f_out));
        }
        let u = next_rand(&mut seed).clamp(0.05, 0.99);
        let gap_s = (0.25 + (-u.ln() * 0.45)).min(1.4);
        pos = end + (gap_s * SAMPLE_RATE as f32) as usize;
    }
    let shaped: Vec<f32> = raw.iter().zip(env.iter()).map(|(&r, &e)| r * e).collect();
    scale_f32_to_rms(&shaped, dbfs_to_rms(dbfs))
}

/// Dual-formant microphone breathing (inhale/exhale broadband puffs, no glottal pitch).
fn make_breathing(secs: f32, dbfs: f32, mut seed: u32) -> Vec<i16> {
    let n = (secs * SAMPLE_RATE as f32) as usize;
    let mut y1 = 0.0f32;
    let mut y2 = 0.0f32;
    let mut v = Vec::with_capacity(n);
    for i in 0..n {
        let u = next_rand(&mut seed) * 2.0 - 1.0;
        y1 = 0.86 * y1 + 0.14 * u;
        y2 = 0.60 * y2 + 0.40 * (u - y1);
        let t = i as f32 / SAMPLE_RATE as f32;
        let cyc = (0.5 - 0.5 * (2.0 * std::f32::consts::PI * 0.40 * t).cos()).powf(2.2);
        v.push((y1 * 0.7 + y2 * 0.4) * (0.05 + 0.95 * cyc));
    }
    scale_f32_to_rms(&v, dbfs_to_rms(dbfs))
}

/// Clothes rustle: irregular band-passed friction sweeps (150..450 ms bursts).
fn make_clothes_rustle(secs: f32, dbfs: f32, mut seed: u32) -> Vec<i16> {
    let n = (secs * SAMPLE_RATE as f32) as usize;
    let mut prev = 0.0f32;
    let mut lp = 0.0f32;
    let mut v = vec![0.0f32; n];
    for slot in &mut v {
        let u = next_rand(&mut seed) * 2.0 - 1.0;
        let hp = u - prev;
        prev = u;
        lp = 0.55 * lp + 0.45 * hp;
        *slot = lp * 0.08;
    }
    let mut pos = SAMPLE_RATE / 4;
    while pos < n {
        let len = (SAMPLE_RATE * (150 + (next_rand(&mut seed) * 300.0) as usize) / 1000).min(n - pos);
        for k in 0..len {
            let x = k as f32 / len.max(1) as f32;
            let env = (std::f32::consts::PI * x).sin().powf(1.4);
            let u = next_rand(&mut seed) * 2.0 - 1.0;
            let hp = u - prev;
            prev = u;
            lp = 0.55 * lp + 0.45 * hp;
            v[pos + k] += lp * env * 1.4;
        }
        pos += len + (SAMPLE_RATE as f32 * (0.35 + next_rand(&mut seed) * 0.85)) as usize;
    }
    scale_f32_to_rms(&v, dbfs_to_rms(dbfs))
}

/// Desk / phone handling taps (short damped broadband + low thump bursts).
fn make_taps(secs: f32, dbfs: f32, mut seed: u32) -> Vec<i16> {
    let n = (secs * SAMPLE_RATE as f32) as usize;
    let mut v = vec![0.0f32; n];
    for slot in &mut v {
        *slot = (next_rand(&mut seed) * 2.0 - 1.0) * 0.03;
    }
    let mut pos = SAMPLE_RATE / 5;
    while pos < n {
        let len = (SAMPLE_RATE * (70 + (next_rand(&mut seed) * 50.0) as usize) / 1000).min(n - pos);
        for k in 0..len {
            let t = k as f32 / SAMPLE_RATE as f32;
            let env = (1.0 - (-t * 160.0).exp()) * (-(t * 26.0)).exp();
            let u = next_rand(&mut seed) * 2.0 - 1.0;
            let body = (2.0 * std::f32::consts::PI * 165.0 * t).sin() * 0.55 + u * 0.55;
            v[pos + k] += body * env;
        }
        pos += (SAMPLE_RATE as f32 * (0.30 + next_rand(&mut seed) * 0.65)) as usize;
    }
    scale_f32_to_rms(&v, dbfs_to_rms(dbfs))
}

/// Mechanical keyboard typing clicks (sharp 15 ms clicks every 120..320 ms).
fn make_keyboard_typing(secs: f32, dbfs: f32, mut seed: u32) -> Vec<i16> {
    let n = (secs * SAMPLE_RATE as f32) as usize;
    let mut v = vec![0.0f32; n];
    for slot in &mut v {
        *slot = (next_rand(&mut seed) * 2.0 - 1.0) * 0.025;
    }
    let mut pos = SAMPLE_RATE / 6;
    while pos < n {
        let len = (SAMPLE_RATE * 55 / 1000).min(n - pos);
        for k in 0..len {
            let t = k as f32 / SAMPLE_RATE as f32;
            let click = (-(t * 110.0)).exp() * ((t * 3200.0).sin() + 0.5 * (t * 5300.0).cos());
            let u = next_rand(&mut seed) * 2.0 - 1.0;
            v[pos + k] += click + u * (-(t * 70.0)).exp() * 0.4;
        }
        pos += (SAMPLE_RATE as f32 * (0.14 + next_rand(&mut seed) * 0.24)) as usize;
    }
    scale_f32_to_rms(&v, dbfs_to_rms(dbfs))
}

/// Footsteps: low-frequency thuds (50..90 Hz + floor creak) every 0.48..0.65 s.
fn make_footsteps(secs: f32, dbfs: f32, mut seed: u32) -> Vec<i16> {
    let n = (secs * SAMPLE_RATE as f32) as usize;
    let mut v = vec![0.0f32; n];
    for slot in &mut v {
        *slot = (next_rand(&mut seed) * 2.0 - 1.0) * 0.03;
    }
    let mut pos = SAMPLE_RATE / 4;
    while pos < n {
        let len = (SAMPLE_RATE * 140 / 1000).min(n - pos);
        for k in 0..len {
            let t = k as f32 / SAMPLE_RATE as f32;
            let env = (1.0 - (-t * 100.0).exp()) * (-(t * 18.0)).exp();
            let u = next_rand(&mut seed) * 2.0 - 1.0;
            let thud = (2.0 * std::f32::consts::PI * 62.0 * t).sin() * 0.75 + u * 0.35;
            v[pos + k] += thud * env;
        }
        pos += (SAMPLE_RATE as f32 * (0.48 + next_rand(&mut seed) * 0.18)) as usize;
    }
    scale_f32_to_rms(&v, dbfs_to_rms(dbfs))
}

/// Rhodes-style instrumental chord music (strongly tonal, no singing).
fn make_music(secs: f32, dbfs: f32) -> Vec<i16> {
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
            let ch = &chords[((t / 1.4) as usize) % 4];
            let beat = 0.65 + 0.35 * (2.0 * std::f32::consts::PI * 2.0 * t).sin().abs();
            let mut s = 0.0f32;
            for &f in ch {
                let p = 2.0 * std::f32::consts::PI * f * t;
                s += p.sin() + 0.35 * (2.0 * p).sin() + 0.15 * (3.0 * p).sin();
            }
            let mel = ch[2] * if ((t * 4.0) as usize).is_multiple_of(2) { 2.0 } else { 1.5 };
            s += 0.5 * (2.0 * std::f32::consts::PI * mel * t).sin();
            s * beat
        })
        .collect();
    scale_f32_to_rms(&v, dbfs_to_rms(dbfs))
}

/// Linear-in-dB AGC gain ramp over `ramp_secs`, capped so final level stays <= `cap_dbfs`.
fn apply_agc_ramp(pcm: &[i16], boost_db: f32, ramp_secs: f32) -> Vec<i16> {
    let ramp = (ramp_secs * SAMPLE_RATE as f32).max(1.0);
    pcm.iter()
        .enumerate()
        .map(|(i, &s)| {
            let frac = (i as f32 / ramp).min(1.0);
            let gain = 10.0f32.powf((boost_db * frac) / 20.0);
            (s as f32 * gain).round().clamp(-32768.0, 32767.0) as i16
        })
        .collect()
}

fn content_char_count(fixed: &str, open: &str) -> usize {
    fixed
        .chars()
        .chain(open.chars())
        .filter(|c| !c.is_whitespace() && !c.is_ascii_punctuation() && !"。，？！、；：“”‘’（）【】《》".contains(*c))
        .count()
}

struct SpeakingRow {
    group: &'static str,
    name: String,
    mode: &'static str,
    max_sil_ms: u32,
    max_no_word_ms: usize,
    hit_at_ms: Option<usize>,
    heard: bool,
    text_len: usize,
    exempt: bool,
}

fn run_speaking_case(
    rec: Recognizer,
    group: &'static str,
    name: &str,
    pcm: &[i16],
    realtime: bool,
    exempt: bool,
) -> (Recognizer, SpeakingRow) {
    let updates = Arc::new(Mutex::new(Vec::<(usize, Update)>::new()));
    let u_cb = Arc::clone(&updates);
    let pushed_ms_shared = Arc::new(Mutex::new(0usize));
    let pm_cb = Arc::clone(&pushed_ms_shared);
    let mut sess = Session::with_callback(rec, move |u| {
        let pm = *pm_cb.lock().unwrap();
        u_cb.lock().unwrap().push((pm, u));
    });

    let mut max_sil = 0u32;
    let mut hit_at = None;
    let mut heard_any = false;
    let mut last_word_ms: Option<usize> = None;
    let mut max_no_word_ms = 0usize;
    let mut best_chars = 0usize;

    let mut process_new = |from_idx: usize, cur_ms: usize| {
        let guard = updates.lock().unwrap();
        for &(at_ms, ref u) in &guard[from_idx..] {
            if u.heard {
                heard_any = true;
                max_sil = max_sil.max(u.silence_ms);
                if hit_at.is_none() && u.silence_ms >= 2000 {
                    hit_at = Some(at_ms);
                }
                let chars = content_char_count(&u.fixed, &u.open);
                if last_word_ms.is_none() || chars > best_chars {
                    best_chars = best_chars.max(chars);
                    last_word_ms = Some(cur_ms);
                } else if let Some(lw) = last_word_ms {
                    max_no_word_ms = max_no_word_ms.max(cur_ms.saturating_sub(lw));
                }
            }
        }
        guard.len()
    };

    let mut seen = 0usize;
    if realtime {
        for (i, chunk) in pcm.chunks(FRAME_SAMPLES).enumerate() {
            let at_ms = ((i + 1) * FRAME_SAMPLES).min(pcm.len()) * 1000 / SAMPLE_RATE;
            *pushed_ms_shared.lock().unwrap() = at_ms;
            sess.push(chunk);
            thread::sleep(Duration::from_millis(20));
            seen = process_new(seen, at_ms);
        }
    } else {
        let step = SAMPLE_RATE / 5; // 200 ms
        for (i, chunk) in pcm.chunks(step).enumerate() {
            let prev = updates.lock().unwrap().len();
            let at_ms = ((i + 1) * step).min(pcm.len()) * 1000 / SAMPLE_RATE;
            *pushed_ms_shared.lock().unwrap() = at_ms;
            sess.push(chunk);
            let w0 = Instant::now();
            while updates.lock().unwrap().len() == prev && w0.elapsed() < Duration::from_secs(5) {
                thread::sleep(Duration::from_millis(2));
            }
            seen = process_new(seen, at_ms);
        }
    }

    let final_text = sess.finish().unwrap();
    let rec = sess.into_recognizer();
    let row = SpeakingRow {
        group,
        name: name.to_string(),
        mode: if realtime { "rt20" } else { "p200" },
        max_sil_ms: max_sil,
        max_no_word_ms,
        hit_at_ms: hit_at,
        heard: heard_any,
        text_len: final_text.chars().count(),
        exempt,
    };
    println!(
        "SPK | {:14} | {:36} | {:4} | max_sil={:4}ms | no_word={:4}ms | hit={:?} | heard={} | chars={}",
        row.group, row.name, row.mode, row.max_sil_ms, row.max_no_word_ms, row.hit_at_ms, row.heard, row.text_len
    );
    (rec, row)
}

struct FinishedRow {
    group: &'static str,
    name: String,
    mode: &'static str,
    max_during_speech_ms: u32,
    hit_after_word_ms: Option<usize>,
    loud_nonspeech: bool,
}

fn run_finished_case(
    rec: Recognizer,
    group: &'static str,
    name: &str,
    speech: &[i16],
    tail: &[i16],
    realtime: bool,
    loud_nonspeech: bool,
) -> (Recognizer, FinishedRow) {
    let updates = Arc::new(Mutex::new(Vec::<(usize, Update)>::new()));
    let u_cb = Arc::clone(&updates);
    let pushed_ms_shared = Arc::new(Mutex::new(0usize));
    let pm_cb = Arc::clone(&pushed_ms_shared);
    let mut sess = Session::with_callback(rec, move |u| {
        let pm = *pm_cb.lock().unwrap();
        u_cb.lock().unwrap().push((pm, u));
    });

    let speech_ms = speech.len() * 1000 / SAMPLE_RATE;
    let mut clip = Vec::with_capacity(speech.len() + tail.len());
    clip.extend_from_slice(speech);
    clip.extend_from_slice(tail);

    let mut max_during_speech = 0u32;
    let mut hit_after: Option<usize> = None;
    let mut seen = 0usize;

    let mut inspect = |from_idx: usize| -> (usize, bool) {
        let guard = updates.lock().unwrap();
        let mut done = false;
        for &(at_ms, ref u) in &guard[from_idx..] {
            if u.heard {
                if at_ms <= speech_ms {
                    max_during_speech = max_during_speech.max(u.silence_ms);
                } else if hit_after.is_none() && u.silence_ms >= 2000 {
                    hit_after = Some(at_ms - speech_ms);
                    done = true;
                }
            }
        }
        (guard.len(), done)
    };

    if realtime {
        for (i, chunk) in clip.chunks(FRAME_SAMPLES).enumerate() {
            let at_ms = ((i + 1) * FRAME_SAMPLES).min(clip.len()) * 1000 / SAMPLE_RATE;
            *pushed_ms_shared.lock().unwrap() = at_ms;
            sess.push(chunk);
            thread::sleep(Duration::from_millis(20));
            let (next_seen, done) = inspect(seen);
            seen = next_seen;
            if done {
                break;
            }
        }
    } else {
        let step = SAMPLE_RATE / 5; // 200 ms
        for (i, chunk) in clip.chunks(step).enumerate() {
            let prev = updates.lock().unwrap().len();
            let at_ms = ((i + 1) * step).min(clip.len()) * 1000 / SAMPLE_RATE;
            *pushed_ms_shared.lock().unwrap() = at_ms;
            sess.push(chunk);
            let w0 = Instant::now();
            while updates.lock().unwrap().len() == prev && w0.elapsed() < Duration::from_secs(5) {
                thread::sleep(Duration::from_millis(2));
            }
            let (next_seen, done) = inspect(seen);
            seen = next_seen;
            if done {
                break;
            }
        }
    }

    let _ = sess.finish().unwrap();
    let rec = sess.into_recognizer();
    let row = FinishedRow {
        group,
        name: name.to_string(),
        mode: if realtime { "rt20" } else { "p200" },
        max_during_speech_ms: max_during_speech,
        hit_after_word_ms: hit_after,
        loud_nonspeech,
    };
    println!(
        "FIN | {:14} | {:36} | {:4} | spk_max={:4}ms | hit_after={:?}ms | loud={}",
        row.group, row.name, row.mode, row.max_during_speech_ms, row.hit_after_word_ms, row.loud_nonspeech
    );
    (rec, row)
}

fn summarize_speaking(split: &str, rows: &[SpeakingRow]) {
    let mut by_group: BTreeMap<&str, (u32, usize, usize, usize)> = BTreeMap::new();
    let mut fails = Vec::new();
    for r in rows {
        let e = by_group.entry(r.group).or_insert((0, 0, 0, 0));
        e.0 = e.0.max(r.max_sil_ms);
        e.1 = e.1.max(r.max_no_word_ms);
        e.2 += 1;
        let bad = !r.exempt && (r.max_sil_ms > SPEAKING_MAX_SIL_MS || r.hit_at_ms.is_some());
        if bad {
            e.3 += 1;
            fails.push(format!(
                "{}/{} ({}): max_sil={}ms no_word={}ms hit={:?}",
                r.group, r.name, r.mode, r.max_sil_ms, r.max_no_word_ms, r.hit_at_ms
            ));
        }
    }
    println!("=== SPEAKING SUMMARY ({split}) ===");
    for (g, (worst_sil, worst_nw, n, n_bad)) in &by_group {
        println!("GROUP | {split} | {g:16} | n={n:2} | worst_sil={worst_sil:4}ms | worst_no_word={worst_nw:4}ms | fail={n_bad}");
    }
    if !report_only() {
        assert!(
            fails.is_empty(),
            "{split}: speaking failures ({}):\n{}",
            fails.len(),
            fails.join("\n")
        );
    }
}

fn summarize_finished(split: &str, rows: &[FinishedRow]) {
    let mut by_group: BTreeMap<&str, (usize, usize, u32, usize, usize)> = BTreeMap::new();
    let mut fails = Vec::new();
    for r in rows {
        let e = by_group.entry(r.group).or_insert((usize::MAX, 0, 0, 0, 0));
        if let Some(h) = r.hit_after_word_ms {
            e.0 = e.0.min(h);
            e.1 = e.1.max(h);
        } else {
            e.1 = usize::MAX;
        }
        e.2 = e.2.max(r.max_during_speech_ms);
        e.3 += 1;
        let ok = if r.loud_nonspeech {
            r.max_during_speech_ms <= SPEAKING_MAX_SIL_MS
                && r.hit_after_word_ms.is_some_and(|h| h <= LOUD_NONSPEECH_MAX_HIT_MS)
        } else {
            r.max_during_speech_ms <= SPEAKING_MAX_SIL_MS
                && r.hit_after_word_ms
                    .is_some_and(|h| (ORDINARY_MIN_HIT_MS..=ORDINARY_MAX_HIT_MS).contains(&h))
        };
        if !ok {
            e.4 += 1;
            fails.push(format!(
                "{}/{} ({}): spk_max={}ms hit_after={:?}ms loud={}",
                r.group, r.name, r.mode, r.max_during_speech_ms, r.hit_after_word_ms, r.loud_nonspeech
            ));
        }
    }
    println!("=== FINISHED SUMMARY ({split}) ===");
    for (g, (min_h, max_h, spk_max, n, n_bad)) in &by_group {
        println!(
            "GROUP | {split} | {g:16} | n={n:2} | hit_range={}..{}ms | spk_max={spk_max}ms | fail={n_bad}",
            if *min_h == usize::MAX { "NONE".to_string() } else { min_h.to_string() },
            if *max_h == usize::MAX { "NONE".to_string() } else { max_h.to_string() },
        );
    }
    if !report_only() {
        assert!(
            fails.is_empty(),
            "{split}: finished failures ({}):\n{}",
            fails.len(),
            fails.join("\n")
        );
    }
}

fn stitch_with_gap(parts: &[Vec<i16>], gap_ms: usize) -> Vec<i16> {
    let gap = silence_pcm(gap_ms);
    let mut out = Vec::new();
    for (i, p) in parts.iter().enumerate() {
        if i > 0 {
            out.extend_from_slice(&gap);
        }
        out.extend_from_slice(p);
    }
    out
}

/// Dev split A (~1 min): Mid-sentence 1.0/1.5 s pauses (quiet, noisy, breath, 15 s cut)
/// rebuilding every review pause case >= 1500 ms.
#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_pause_table_speaking_dev_a() {
    let dir = TempDir::new().unwrap();
    let sdir = samples_dir();
    let zh_full = read_wav_pcm16(&sdir.join("zh.wav"));
    let en_full = read_wav_pcm16(&sdir.join("en.wav"));
    let zh_body = trim_edges(&zh_full, 0.006, 30);
    let en_body = trim_edges(&en_full, 0.006, 30);
    let zh_p1 = zh_body[..SAMPLE_RATE * 114 / 100].to_vec();
    let zh_p2 = zh_body[SAMPLE_RATE * 114 / 100..].to_vec();
    let en_p1 = en_body[..SAMPLE_RATE * 23 / 10].to_vec();
    let en_p2 = en_body[SAMPLE_RATE * 27 / 10..].to_vec();

    let tt1 = say_pcm(&dir, "Tingting", "明天上午十点我们一起去机场接客户", None, "tt1");
    let tt2 = say_pcm(&dir, "Tingting", "然后直接去公司吃午饭。", None, "tt2");
    let sam1 = say_pcm(&dir, "Samantha", "Please check the quarterly report before noon.", None, "sam1");
    let sam2 = say_pcm(&dir, "Samantha", "We will update the schedule and notify the team.", None, "sam2");

    let mut rec = Some(Recognizer::open(model_path()).expect("open"));
    let mut rows = Vec::new();

    let mut run = |group: &'static str, name: &str, pcm: &[i16], rt: bool| {
        let (r, row) = run_speaking_case(rec.take().unwrap(), group, name, pcm, rt, false);
        rec = Some(r);
        rows.push(row);
    };

    // Quiet 1.0 s & 1.5 s pauses
    run("pause_quiet", "en_sample_pause_1000ms_quiet", &stitch_with_gap(&[en_p1.clone(), en_p2.clone()], 1000), false);
    run("pause_quiet", "en_sample_pause_1500ms_quiet", &stitch_with_gap(&[en_p1.clone(), en_p2.clone()], 1500), false);
    run("pause_quiet", "zh_sample_pause_1500ms_quiet", &stitch_with_gap(&[zh_p1.clone(), zh_p2.clone()], 1500), false);
    run("pause_quiet", "tingting_zh_pause_1500ms_quiet", &stitch_with_gap(&[tt1.clone(), tt2.clone()], 1500), false);

    // Noisy 1.0 s & 1.5 s pauses (pink-Poisson room & breathing)
    {
        let mut c = zh_p1.clone();
        c.extend(make_pink_poisson_room(1.0, -40.0, 0x1101_0001));
        c.extend(&zh_p2);
        run("pause_noisy", "zh_sample_pause_1000ms_noisy", &c, false);
    }
    {
        let mut c = zh_p1.clone();
        c.extend(make_pink_poisson_room(1.5, -40.0, 0x1101_0002));
        c.extend(&zh_p2);
        run("pause_noisy", "zh_sample_pause_1500ms_noisy", &c, false);
    }
    {
        let mut c = en_p1.clone();
        c.extend(make_pink_poisson_room(1.5, -40.0, 0x1101_0003));
        c.extend(&en_p2);
        run("pause_noisy", "en_sample_pause_1500ms_noisy", &c, false);
    }
    {
        // Exact review RT repro: trimmed en.wav + 1.0 s -40 dBFS room + Samantha clause 2.
        let mut c = en_body.clone();
        c.extend(make_pink_poisson_room(1.0, -40.0, 0x1101_0004));
        c.extend(&sam2);
        run("pause_noisy", "mid_pause_1000ms_en_sample_noisy", &c, true);
    }
    {
        let mut c = tt1.clone();
        c.extend(make_pink_poisson_room(1.5, -40.0, 0x1101_0005));
        c.extend(&tt2);
        run("pause_noisy", "tingting_zh_pause_1500ms_pink_40", &c, false);
    }
    {
        let mut c = tt1.clone();
        c.extend(make_breathing(1.5, -38.0, 0x1101_0006));
        c.extend(&tt2);
        run("pause_noisy", "tingting_zh_pause_1500ms_breath_38", &c, false);
    }
    {
        let mut c = sam1.clone();
        c.extend(make_breathing(1.5, -38.0, 0x1101_0007));
        c.extend(&sam2);
        run("pause_noisy", "samantha_en_pause_1500ms_breath_38", &c, false);
    }
    {
        // 15 s MaxOpen cut pause: 14.3 s continuous speech + 1.5 s AGC room noise + resumed speech
        let mut lead = Vec::new();
        while lead.len() < SAMPLE_RATE * 143 / 10 {
            lead.extend_from_slice(&tt1);
        }
        lead.truncate(SAMPLE_RATE * 143 / 10);
        let pause = apply_agc_ramp(&make_pink_poisson_room(1.5, -44.0, 0x1101_0008), 12.0, 1.5);
        let mut c = lead;
        c.extend(pause);
        c.extend(&tt2);
        run("pause_15s_cut", "cut_14_3s_pause_1500ms_agc12_44", &c, false);
    }

    summarize_speaking("DEV_A", &rows);
}

/// Dev split B (~1 min): Vowels (1.5..4 s start/mid/end), hesitation, digits & letters
/// (0.4/0.9/1.3 s zh/en), language switch zh/en/yue, quiet (-35/-40 dBFS) & -10 dB drop,
/// ITN rewrite, and 40 s continuous.
#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_pause_table_speaking_dev_b() {
    let dir = TempDir::new().unwrap();
    let tt1 = say_pcm(&dir, "Tingting", "明天上午十点我们一起去机场接客户", None, "tt1");
    let tt2 = say_pcm(&dir, "Tingting", "然后直接去公司吃午饭。", None, "tt2");
    let tt_en = say_pcm(&dir, "Tingting", "嗯", None, "tt_en");
    let tt_nage = say_pcm(&dir, "Tingting", "那个", None, "tt_nage");
    let tt_hao = say_pcm(&dir, "Tingting", "好", None, "tt_hao");

    let mut rec = Some(Recognizer::open(model_path()).expect("open"));
    let mut rows = Vec::new();
    let mut run = |group: &'static str, name: &str, pcm: &[i16], rt: bool| {
        let (r, row) = run_speaking_case(rec.take().unwrap(), group, name, pcm, rt, false);
        rec = Some(r);
        rows.push(row);
    };

    // Drawn-out vowels: start, middle (including 4.0 s & RT), end
    {
        let mut c = stretch_voiced_core(&tt_hao, 2600);
        c.extend(&tt2);
        run("vowel_drawn", "drawn_hao_2600ms_start", &c, false);
    }
    {
        let mut c = tt1.clone();
        c.extend(stretch_voiced_core(&tt_en, 2800));
        c.extend(&tt2);
        run("vowel_drawn", "drawn_en_2800ms_mid_rt", &c, true);
    }
    {
        let mut c = tt1.clone();
        c.extend(stretch_voiced_core(&tt_nage, 2600));
        c.extend(&tt2);
        run("vowel_drawn", "drawn_nage_2600ms_mid", &c, false);
    }
    {
        let mut c = tt1.clone();
        c.extend(make_formant_vowel(2500, 195.0, rms_to_dbfs(active_rms(&tt1)) - 2.0));
        c.extend(&tt2);
        run("vowel_drawn", "drawn_formant_vowel_2500ms", &c, false);
    }
    {
        let mut c = tt1.clone();
        c.extend(stretch_voiced_core(&tt_en, 4000));
        c.extend(&tt2);
        run("vowel_drawn", "drawn_en_4000ms_mid", &c, false);
    }
    {
        let mut c = tt1.clone();
        c.extend(stretch_voiced_core(&tt_hao, 2200));
        run("vowel_drawn", "drawn_hao_2200ms_end", &c, false);
    }

    // Hesitating speech with fillers
    {
        let f1 = stretch_voiced_core(&tt_en, 1100);
        let f2 = stretch_voiced_core(&tt_nage, 1100);
        let p1 = say_pcm(&dir, "Tingting", "我想一下", None, "hes1");
        let p2 = say_pcm(&dir, "Tingting", "下午三点开会", None, "hes2");
        let mut c = p1;
        c.extend(silence_pcm(400));
        c.extend(&f1);
        c.extend(silence_pcm(500));
        c.extend(&f2);
        c.extend(silence_pcm(400));
        c.extend(&p2);
        run("hesitating", "hesitating_zh_fillers_1100ms", &c, false);
    }

    // Digits & letters one by one (0.4, 0.9, 1.3 s) in English and Chinese
    let en_digits: Vec<Vec<i16>> = ["one", "two", "three", "four", "five", "six"]
        .iter()
        .enumerate()
        .map(|(i, w)| say_pcm(&dir, "Samantha", w, None, &format!("ed{i}")))
        .collect();
    let zh_digits: Vec<Vec<i16>> = ["一", "二", "三", "四", "五", "六"]
        .iter()
        .enumerate()
        .map(|(i, w)| say_pcm(&dir, "Tingting", w, None, &format!("zd{i}")))
        .collect();
    let en_letters: Vec<Vec<i16>> = ["a", "b", "c", "d", "f", "s"]
        .iter()
        .enumerate()
        .map(|(i, w)| say_pcm(&dir, "Samantha", w, None, &format!("el{i}")))
        .collect();

    run("digits_letters", "digits_en_400ms", &stitch_with_gap(&en_digits, 400), false);
    run("digits_letters", "digits_en_900ms_rt", &stitch_with_gap(&en_digits, 900), true);
    run("digits_letters", "digits_en_1300ms", &stitch_with_gap(&en_digits, 1300), false);
    run("digits_letters", "digits_zh_400ms", &stitch_with_gap(&zh_digits, 400), false);
    run("digits_letters", "digits_zh_900ms", &stitch_with_gap(&zh_digits, 900), false);
    run("digits_letters", "digits_zh_1300ms", &stitch_with_gap(&zh_digits, 1300), false);
    run("digits_letters", "spell_letters_400ms", &stitch_with_gap(&en_letters, 400), false);
    run("digits_letters", "spell_letters_900ms", &stitch_with_gap(&en_letters, 900), false);
    run("digits_letters", "spell_letters_1300ms", &stitch_with_gap(&en_letters, 1300), false);

    summarize_speaking("DEV_B", &rows);
}

/// Dev split C (~1 min): Language switch zh/en/yue (paced & RT), ITN rewrite,
/// quiet voice (-35/-40 dBFS), -10 dB drop mid-sentence, and 40 s continuous.
#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_pause_table_speaking_dev_c() {
    let dir = TempDir::new().unwrap();
    let sdir = samples_dir();
    let zh_body = trim_edges(&read_wav_pcm16(&sdir.join("zh.wav")), 0.006, 30);
    let en_body = trim_edges(&read_wav_pcm16(&sdir.join("en.wav")), 0.006, 30);
    let yue_body = trim_edges(&read_wav_pcm16(&sdir.join("yue.wav")), 0.004, 30);
    let tt1 = say_pcm(&dir, "Tingting", "明天上午十点我们一起去机场接客户", None, "tt1");
    let tt2 = say_pcm(&dir, "Tingting", "然后直接去公司吃午饭。", None, "tt2");

    let mut rec = Some(Recognizer::open(model_path()).expect("open"));
    let mut rows = Vec::new();
    let mut run = |group: &'static str, name: &str, pcm: &[i16], rt: bool| {
        let (r, row) = run_speaking_case(rec.take().unwrap(), group, name, pcm, rt, false);
        rec = Some(r);
        rows.push(row);
    };

    // Language switch zh -> en -> yue (paced & RT)
    let cs = stitch_with_gap(&[zh_body.clone(), en_body.clone(), yue_body.clone()], 150);
    run("code_switch", "code_switch_zh_en_yue_p200", &cs, false);
    run("code_switch", "code_switch_zh_en_yue_rt", &cs, true);

    // ITN rewrite English
    {
        let itn = say_pcm(
            &dir,
            "Samantha",
            "twenty twenty six dollars and fifty cents on January twenty fifth",
            None,
            "itn_en",
        );
        run("itn_rewrite", "itn_rewrite_en", &itn, false);
    }

    // Quiet voice (-35, -40 dBFS) & -10 dB drop mid-sentence
    run("quiet_voice", "zh_quiet_-35dBFS", &scale_pcm_to_rms(&zh_body, dbfs_to_rms(-35.0)), false);
    run("quiet_voice", "tingting_quiet_-40dBFS", &scale_pcm_to_rms(&tt1, dbfs_to_rms(-40.0)), false);
    {
        let mut c = tt1.clone();
        c.extend(silence_pcm(1200));
        c.extend(scale_pcm_db(&tt2, -10.0));
        run("drop_10db", "tingting_drop_10db_pause_1200ms", &c, false);
    }

    // 40 s continuous speech without a pause
    {
        let mut c = Vec::with_capacity(SAMPLE_RATE * 44);
        while c.len() < SAMPLE_RATE * 41 {
            c.extend_from_slice(&zh_body);
        }
        run("long_40s", "zh_40s_continuous", &c, false);
    }

    summarize_speaking("DEV_C", &rows);
}

/// Dev split Finished (~1 min): Quiet & ordinary room (>= 12 dB below voice, incl. +12 dB AGC)
/// plus louder non-speech (music & loud noise within 12 dB of voice), paced & RT.
#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_pause_table_finished_dev() {
    let dir = TempDir::new().unwrap();
    let sdir = samples_dir();
    let zh_sp = trim_edges(&read_wav_pcm16(&sdir.join("zh.wav")), 0.006, 20);
    let en_sp = trim_edges(&read_wav_pcm16(&sdir.join("en.wav")), 0.006, 20);
    let tt_sp = say_pcm(&dir, "Tingting", "明天上午十点我们一起去机场接客户", None, "tt_f");
    let sam_sp = say_pcm(&dir, "Samantha", "We will update the schedule and notify the team.", None, "sam_f");

    let mut rec = Some(Recognizer::open(model_path()).expect("open"));
    let mut rows = Vec::new();
    let mut run = |group: &'static str, name: &str, sp: &[i16], tail: &[i16], rt: bool, loud: bool| {
        let (r, row) = run_finished_case(rec.take().unwrap(), group, name, sp, tail, rt, loud);
        rec = Some(r);
        rows.push(row);
    };

    // Reference voice levels in dBFS (all ordinary tails kept >= 12 dB below voice RMS).
    let zh_db = rms_to_dbfs(active_rms(&zh_sp));
    let en_db = rms_to_dbfs(active_rms(&en_sp));
    let tt_db = rms_to_dbfs(active_rms(&tt_sp));
    let sam_db = rms_to_dbfs(active_rms(&sam_sp));

    // Ordinary room tails (5 s, >= 12 dB below voice even after +12 dB AGC)
    run("fin_quiet", "zh_quiet_p200", &zh_sp, &silence_pcm(5000), false, false);
    run("fin_quiet", "sam_quiet_rt", &sam_sp, &silence_pcm(5000), true, false);
    run("fin_uneven", "zh_pink_-14dB_rel", &zh_sp, &make_pink_poisson_room(5.0, zh_db - 14.0, 0x1102_0001), false, false);
    run("fin_uneven", "tt_pink_agc12_rt", &tt_sp, &apply_agc_ramp(&make_pink_poisson_room(5.0, tt_db - 26.0, 0x1102_0002), 12.0, 2.0), true, false);
    run("fin_breath", "en_breath_-14dB_rel", &en_sp, &make_breathing(5.0, en_db - 14.0, 0x1102_0003), false, false);
    run("fin_breath", "tt_breath_agc12", &tt_sp, &apply_agc_ramp(&make_breathing(5.0, tt_db - 26.0, 0x1102_0004), 12.0, 2.0), false, false);
    run("fin_clothes", "sam_clothes_-14dB_rel", &sam_sp, &make_clothes_rustle(5.0, sam_db - 14.0, 0x1102_0005), false, false);
    run("fin_clothes", "zh_clothes_agc12", &zh_sp, &apply_agc_ramp(&make_clothes_rustle(5.0, zh_db - 26.0, 0x1102_0006), 12.0, 2.0), false, false);
    run("fin_taps", "tt_taps_-14dB_rel", &tt_sp, &make_taps(5.0, tt_db - 14.0, 0x1102_0007), false, false);
    run("fin_taps", "en_taps_agc12", &en_sp, &apply_agc_ramp(&make_taps(5.0, en_db - 26.0, 0x1102_0008), 12.0, 2.0), false, false);
    run("fin_keys", "sam_keys_-14dB_rel", &sam_sp, &make_keyboard_typing(5.0, sam_db - 14.0, 0x1102_0009), false, false);
    run("fin_steps", "zh_steps_-14dB_rel", &zh_sp, &make_footsteps(5.0, zh_db - 14.0, 0x1102_000A), false, false);
    run("fin_steps", "tt_steps_agc12", &tt_sp, &apply_agc_ramp(&make_footsteps(5.0, tt_db - 26.0, 0x1102_000B), 12.0, 2.0), false, false);

    // Louder sound without words (music & loud noise within 12 dB of voice -> way out)
    run("fin_loud_music", "zh_music_-6dB_rel", &zh_sp, &make_music(14.0, zh_db - 6.0), false, true);
    run("fin_loud_music", "sam_music_-4dB_rel_rt", &sam_sp, &make_music(14.0, sam_db - 4.0), true, true);
    run("fin_loud_noise", "tt_pink_-6dB_rel", &tt_sp, &make_pink_poisson_room(14.0, tt_db - 6.0, 0x1102_000C), false, true);

    summarize_finished("DEV_FIN", &rows);
}

/// Untouched (held-out) split Speaking A (~1 min): pauses (quiet, noisy, 15 s cut), vowels,
/// and digits/letters on held-out voices (Meijia, Daniel).
#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_pause_table_speaking_heldout_a() {
    let dir = TempDir::new().unwrap();
    let mj1 = say_pcm(&dir, "Meijia", "今天下午三点我们在会议室讨论新方案", None, "mj1");
    let mj2 = say_pcm(&dir, "Meijia", "然后再把进度同步给所有同事。", None, "mj2");
    let mj_en = say_pcm(&dir, "Meijia", "嗯", None, "mj_en");
    let dn1 = say_pcm(&dir, "Daniel", "The weather forecast says it will rain tomorrow morning.", None, "dn1");
    let dn2 = say_pcm(&dir, "Daniel", "Please bring an umbrella before leaving the office.", None, "dn2");

    let mut rec = Some(Recognizer::open(model_path()).expect("open"));
    let mut rows = Vec::new();
    let mut run = |group: &'static str, name: &str, pcm: &[i16], rt: bool, exempt: bool| {
        let (r, row) = run_speaking_case(rec.take().unwrap(), group, name, pcm, rt, exempt);
        rec = Some(r);
        rows.push(row);
    };

    // 1.0 & 1.5 s pauses (quiet, noisy, 15 s cut)
    run("pause_quiet", "meijia_pause_1500ms_quiet", &stitch_with_gap(&[mj1.clone(), mj2.clone()], 1500), false, false);
    {
        let mut c = dn1.clone();
        c.extend(make_pink_poisson_room(1.0, -40.0, 0x2201_0001));
        c.extend(&dn2);
        run("pause_noisy", "daniel_pause_1000ms_noisy_rt", &c, true, false);
    }
    {
        let mut c = mj1.clone();
        c.extend(make_breathing(1.5, -38.0, 0x2201_0002));
        c.extend(&mj2);
        run("pause_noisy", "meijia_pause_1500ms_breath_38", &c, false, false);
    }
    {
        let mut lead = Vec::new();
        while lead.len() < SAMPLE_RATE * 143 / 10 {
            lead.extend_from_slice(&dn1);
        }
        lead.truncate(SAMPLE_RATE * 143 / 10);
        let pause = apply_agc_ramp(&make_pink_poisson_room(1.5, -44.0, 0x2201_0003), 12.0, 1.5);
        let mut c = lead;
        c.extend(pause);
        c.extend(&dn2);
        run("pause_15s_cut", "daniel_14_3s_pause_1500ms_agc12", &c, false, false);
    }

    // Vowels (1.8 s start, 3.0 s mid)
    {
        let mut c = stretch_voiced_core(&mj_en, 1800);
        c.extend(&mj2);
        run("vowel_drawn", "meijia_en_1800ms_start", &c, false, false);
    }
    {
        let mut c = mj1.clone();
        c.extend(stretch_voiced_core(&mj_en, 3000));
        c.extend(&mj2);
        run("vowel_drawn", "meijia_en_3000ms_mid", &c, false, false);
    }

    // Digits & letters on held-out voices
    let dn_digits: Vec<Vec<i16>> = ["one", "two", "three", "four", "five", "six"]
        .iter()
        .enumerate()
        .map(|(i, w)| say_pcm(&dir, "Daniel", w, None, &format!("dd{i}")))
        .collect();
    let mj_digits: Vec<Vec<i16>> = ["一", "二", "三", "四", "五", "六"]
        .iter()
        .enumerate()
        .map(|(i, w)| say_pcm(&dir, "Meijia", w, None, &format!("md{i}")))
        .collect();
    let dn_letters: Vec<Vec<i16>> = ["a", "c", "e", "m", "p", "t"]
        .iter()
        .enumerate()
        .map(|(i, w)| say_pcm(&dir, "Daniel", w, None, &format!("dl{i}")))
        .collect();
    run("digits_letters", "daniel_digits_400ms", &stitch_with_gap(&dn_digits, 400), false, false);
    run("digits_letters", "daniel_digits_900ms_rt", &stitch_with_gap(&dn_digits, 900), true, false);
    run("digits_letters", "meijia_digits_1300ms", &stitch_with_gap(&mj_digits, 1300), false, false);
    run("digits_letters", "daniel_letters_1300ms", &stitch_with_gap(&dn_letters, 1300), false, false);

    summarize_speaking("HELDOUT_SPK_A", &rows);
}

/// Untouched (held-out) split Speaking B (~1 min): code switch, quiet/-10 dB drop, deep & high
/// voices, Whisper (continuous & 1.2/1.5 s pauses), and 40 s continuous.
#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_pause_table_speaking_heldout_b() {
    let dir = TempDir::new().unwrap();
    let mj1 = say_pcm(&dir, "Meijia", "今天下午三点我们在会议室讨论新方案", None, "mj1");
    let sj1 = say_pcm(&dir, "Sinji", "听日朝早九点我哋一齐去公司开会", None, "sj1");
    let dn1 = say_pcm(&dir, "Daniel", "The weather forecast says it will rain tomorrow morning.", None, "dn1");
    let dn2 = say_pcm(&dir, "Daniel", "Please bring an umbrella before leaving the office.", None, "dn2");
    let deep1 = say_pcm(&dir, "Grandpa (Chinese (China mainland))", "今天下午三点我们在会议室讨论新方案", None, "dp1");
    let deep2 = say_pcm(&dir, "Grandpa (Chinese (China mainland))", "然后再把进度同步给所有同事。", None, "dp2");
    let high1 = say_pcm(&dir, "Junior", "The weather forecast says it will rain tomorrow morning.", None, "hi1");
    let high2 = say_pcm(&dir, "Junior", "Please bring an umbrella before leaving the office.", None, "hi2");
    let whisp1 = say_pcm(&dir, "Whisper", "Please check the quarterly report before noon.", None, "wh1");
    let whisp2 = say_pcm(&dir, "Whisper", "We will update the schedule and notify the team.", None, "wh2");

    let mut rec = Some(Recognizer::open(model_path()).expect("open"));
    let mut rows = Vec::new();
    let mut run = |group: &'static str, name: &str, pcm: &[i16], rt: bool, exempt: bool| {
        let (r, row) = run_speaking_case(rec.take().unwrap(), group, name, pcm, rt, exempt);
        rec = Some(r);
        rows.push(row);
    };

    // Language switch zh -> en -> yue on held-out say voices
    run("code_switch", "switch_meijia_daniel_sinji", &stitch_with_gap(&[mj1.clone(), dn1.clone(), sj1.clone()], 150), false, false);

    // Quiet voice (-35, -40 dBFS) & -10 dB drop
    run("quiet_voice", "meijia_quiet_-35dBFS", &scale_pcm_to_rms(&mj1, dbfs_to_rms(-35.0)), false, false);
    run("quiet_voice", "daniel_quiet_-40dBFS", &scale_pcm_to_rms(&dn1, dbfs_to_rms(-40.0)), false, false);
    {
        let mut c = dn1.clone();
        c.extend(silence_pcm(1200));
        c.extend(scale_pcm_db(&dn2, -10.0));
        run("drop_10db", "daniel_drop_10db_pause_1200ms", &c, false, false);
    }

    // Deep voice (Grandpa) & high voice (Junior) with 1.5 s noisy pause
    {
        let mut c = deep1.clone();
        c.extend(make_pink_poisson_room(1.5, rms_to_dbfs(active_rms(&deep1)) - 16.0, 0x2201_0004));
        c.extend(&deep2);
        run("deep_voice", "grandpa_deep_pause_1500ms_noisy", &c, false, false);
    }
    {
        let mut c = high1.clone();
        c.extend(make_pink_poisson_room(1.5, rms_to_dbfs(active_rms(&high1)) - 16.0, 0x2201_0005));
        c.extend(&high2);
        run("high_voice", "junior_high_pause_1500ms_noisy", &c, false, false);
    }

    // Whispering: continuous and with 1.2/1.5 s pauses (measured & named explicitly).
    run("whisper", "whisper_continuous", &stitch_with_gap(&[whisp1.clone(), whisp2.clone()], 150), false, true);
    run("whisper", "whisper_pause_1200ms", &stitch_with_gap(&[whisp1.clone(), whisp2.clone()], 1200), false, true);
    run("whisper", "whisper_pause_1500ms", &stitch_with_gap(&[whisp1.clone(), whisp2.clone()], 1500), false, true);

    // 40 s continuous on held-out voice
    {
        let mut c = Vec::with_capacity(SAMPLE_RATE * 44);
        while c.len() < SAMPLE_RATE * 41 {
            c.extend_from_slice(&mj1);
        }
        run("long_40s", "meijia_40s_continuous", &c, false, false);
    }

    summarize_speaking("HELDOUT_SPK_B", &rows);
}

/// Regression for review finding F8: omitting `note_verified_quiet(total_ingested)` at the end of
/// `process_cuts` under-reports `silence_ms` on the cut `Update` itself by `open_pcm.len()`.
#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_pause_f8_post_cut_verified_quiet() {
    let sdir = samples_dir();
    let zh_sp = trim_edges(&read_wav_pcm16(&sdir.join("zh.wav")), 0.006, 20);
    let rec = Recognizer::open(model_path()).expect("open");

    let updates = Arc::new(Mutex::new(Vec::<Update>::new()));
    let u_cb = Arc::clone(&updates);
    let mut sess = Session::with_callback(rec, move |u| u_cb.lock().unwrap().push(u));

    let push_wait = |sess: &Session, pcm: &[i16]| {
        for chunk in pcm.chunks(SAMPLE_RATE / 5) {
            let prev = updates.lock().unwrap().len();
            sess.push(chunk);
            let w0 = Instant::now();
            while updates.lock().unwrap().len() == prev && w0.elapsed() < Duration::from_secs(5) {
                thread::sleep(Duration::from_millis(2));
            }
        }
    };

    // 1. Speak zh.wav, then 1.5 s quiet (triggers first pause cut so speech_in_open = false).
    push_wait(&sess, &zh_sp);
    push_wait(&sess, &silence_pcm(1500));

    // 2. Push a 200 ms non-tonal noise burst (loud enough to re-open speech_in_open and reset
    //    loudness silence_ms to 0, without triggering a voice hold), followed by 680 ms of quiet
    //    in one push: worker emits 3 cadence updates (200/400/600 ms) then the pause-cut Update
    //    at 660..680 ms where `cut_seg.end_sample` is ~350 ms behind `total_ingested`.
    let burst = make_pink_poisson_room(0.20, -26.0, 0xF8F8_0001);
    push_wait(&sess, &burst);
    let before_cut_updates = updates.lock().unwrap().len();
    let tail_q = silence_pcm(680);
    sess.push(&tail_q);
    let w0 = Instant::now();
    while updates.lock().unwrap().len() < before_cut_updates + 4
        && w0.elapsed() < Duration::from_secs(5)
    {
        thread::sleep(Duration::from_millis(5));
    }
    // Wait briefly to confirm no extra post-cut cadence update is pending.
    thread::sleep(Duration::from_millis(50));
    let u = updates
        .lock()
        .unwrap()
        .last()
        .cloned()
        .expect("expected pause-cut update after noise burst");
    let count_delta = updates.lock().unwrap().len() - before_cut_updates;
    let _ = sess.finish().unwrap();

    println!(
        "F8_CHECK | delta_updates={count_delta} cut_update silence_ms={}ms (fixed={:?})",
        u.silence_ms, u.fixed
    );
    assert_eq!(count_delta, 4, "expected 3 cadence updates + 1 pause-cut update");
    assert!(
        u.silence_ms >= 2000,
        "F8 regression: cut update itself must include post-cut verified quiet tail (got {} ms < 2000 ms)",
        u.silence_ms
    );
}

/// Untouched (held-out) split Finished (~1 min): Meijia, Sinji, Daniel with held-out seeds.
#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_pause_table_finished_heldout() {
    let dir = TempDir::new().unwrap();
    let mj_sp = say_pcm(&dir, "Meijia", "今天下午三点我们在会议室讨论新方案", None, "mj_f");
    let sj_sp = say_pcm(&dir, "Sinji", "听日朝早九点我哋一齐去公司开会", None, "sj_f");
    let dn_sp = say_pcm(&dir, "Daniel", "The weather forecast says it will rain tomorrow morning.", None, "dn_f");

    let mj_db = rms_to_dbfs(active_rms(&mj_sp));
    let sj_db = rms_to_dbfs(active_rms(&sj_sp));
    let dn_db = rms_to_dbfs(active_rms(&dn_sp));

    let mut rec = Some(Recognizer::open(model_path()).expect("open"));
    let mut rows = Vec::new();
    let mut run = |group: &'static str, name: &str, sp: &[i16], tail: &[i16], rt: bool, loud: bool| {
        let (r, row) = run_finished_case(rec.take().unwrap(), group, name, sp, tail, rt, loud);
        rec = Some(r);
        rows.push(row);
    };

    run("fin_quiet", "mj_quiet_p200", &mj_sp, &silence_pcm(5000), false, false);
    run("fin_quiet", "dn_quiet_rt", &dn_sp, &silence_pcm(5000), true, false);
    run("fin_uneven", "mj_pink_-14dB_rel", &mj_sp, &make_pink_poisson_room(5.0, mj_db - 14.0, 0x2202_0001), false, false);
    run("fin_uneven", "dn_pink_agc12_rt", &dn_sp, &apply_agc_ramp(&make_pink_poisson_room(5.0, dn_db - 26.0, 0x2202_0002), 12.0, 2.0), true, false);
    run("fin_breath", "sj_breath_-14dB_rel", &sj_sp, &make_breathing(5.0, sj_db - 14.0, 0x2202_0003), false, false);
    run("fin_breath", "dn_breath_agc12", &dn_sp, &apply_agc_ramp(&make_breathing(5.0, dn_db - 26.0, 0x2202_0004), 12.0, 2.0), false, false);
    run("fin_clothes", "mj_clothes_-14dB_rel", &mj_sp, &make_clothes_rustle(5.0, mj_db - 14.0, 0x2202_0005), false, false);
    run("fin_taps", "sj_taps_-14dB_rel", &sj_sp, &make_taps(5.0, sj_db - 14.0, 0x2202_0006), false, false);
    run("fin_keys", "dn_keys_-14dB_rel", &dn_sp, &make_keyboard_typing(5.0, dn_db - 14.0, 0x2202_0007), false, false);
    run("fin_steps", "mj_steps_-14dB_rel", &mj_sp, &make_footsteps(5.0, mj_db - 14.0, 0x2202_0008), false, false);
    run("fin_steps", "sj_steps_agc12", &sj_sp, &apply_agc_ramp(&make_footsteps(5.0, sj_db - 26.0, 0x2202_0009), 12.0, 2.0), false, false);

    // Louder sound without words (within 12 dB of voice -> way out)
    run("fin_loud_music", "mj_music_-6dB_rel", &mj_sp, &make_music(14.0, mj_db - 6.0), false, true);
    run("fin_loud_music", "dn_music_-4dB_rel_rt", &dn_sp, &make_music(14.0, dn_db - 4.0), true, true);
    run("fin_loud_noise", "sj_pink_-6dB_rel", &sj_sp, &make_pink_poisson_room(14.0, sj_db - 6.0, 0x2202_000A), false, true);

    summarize_finished("HELDOUT_FIN", &rows);
}

/// Byte-for-byte text parity probe across 8 inputs (`zh.wav`, `en.wav`, `yue.wav`,
/// `tingting_zh`, `samantha_en`, `itn_zh`, `pause_zh_1s`, `long_zh_22s`).
/// When `KEYTAO_PARITY_OUT` is set, writes `(heard_at, fixed_seq, open_seq, final)` for diffing
/// against baseline commit `d26a43ef`.
#[test]
#[ignore = "requires KEYTAO_SPEECH_MODEL"]
fn model_text_parity_8_inputs() {
    let dir = TempDir::new().unwrap();
    let sdir = samples_dir();
    let zh = read_wav_pcm16(&sdir.join("zh.wav"));
    let en = read_wav_pcm16(&sdir.join("en.wav"));
    let yue = read_wav_pcm16(&sdir.join("yue.wav"));
    let zh_body = trim_edges(&zh, 0.006, 20);
    let tt = say_pcm(&dir, "Tingting", "明天上午十点我们一起去机场接客户", None, "p_tt");
    let sam = say_pcm(&dir, "Samantha", "We will update the schedule and notify the team.", None, "p_sam");
    let itn_zh = say_pcm(&dir, "Tingting", "二零二六年三月十五日下午三点半一共两千五百元", None, "p_itn");
    let pause_zh_1s = stitch_with_gap(
        &[
            zh_body[..SAMPLE_RATE * 114 / 100].to_vec(),
            zh_body[SAMPLE_RATE * 114 / 100..].to_vec(),
        ],
        1000,
    );
    let mut long_zh_22s = Vec::new();
    while long_zh_22s.len() < SAMPLE_RATE * 22 {
        long_zh_22s.extend_from_slice(&zh_body);
    }

    let cases: [(&str, &[i16]); 8] = [
        ("zh.wav", &zh),
        ("en.wav", &en),
        ("yue.wav", &yue),
        ("tingting_zh", &tt),
        ("samantha_en", &sam),
        ("itn_zh", &itn_zh),
        ("pause_zh_1s", &pause_zh_1s),
        ("long_zh_22s", &long_zh_22s),
    ];

    let mut rec = Recognizer::open(model_path()).expect("open");
    let mut out = String::new();
    for (name, pcm) in cases {
        let updates = Arc::new(Mutex::new(Vec::<(usize, Update)>::new()));
        let u_cb = Arc::clone(&updates);
        let pm = Arc::new(Mutex::new(0usize));
        let pm_cb = Arc::clone(&pm);
        let mut sess = Session::with_callback(rec, move |u| {
            u_cb.lock().unwrap().push((*pm_cb.lock().unwrap(), u));
        });
        let step = SAMPLE_RATE / 5;
        for (i, chunk) in pcm.chunks(step).enumerate() {
            let prev = updates.lock().unwrap().len();
            *pm.lock().unwrap() = ((i + 1) * step).min(pcm.len()) * 1000 / SAMPLE_RATE;
            sess.push(chunk);
            let w0 = Instant::now();
            while updates.lock().unwrap().len() == prev && w0.elapsed() < Duration::from_secs(5) {
                thread::sleep(Duration::from_millis(2));
            }
        }
        let final_text = sess.finish().unwrap();
        rec = sess.into_recognizer();

        let guard = updates.lock().unwrap();
        let heard_at = guard.iter().find(|(_, u)| u.heard).map(|(ms, _)| *ms);
        let mut fixed_seq: Vec<String> = Vec::new();
        let mut open_seq: Vec<String> = Vec::new();
        for (_, u) in guard.iter() {
            if fixed_seq.last() != Some(&u.fixed) {
                fixed_seq.push(u.fixed.clone());
            }
            if open_seq.last() != Some(&u.open) {
                open_seq.push(u.open.clone());
            }
        }
        assert!(!final_text.is_empty(), "{name}: empty final text");
        let line = format!(
            "CASE={name}\nheard_at={heard_at:?}\nfixed_seq={fixed_seq:?}\nopen_seq={open_seq:?}\nfinal={final_text:?}\n---\n"
        );
        out.push_str(&line);
        println!("PARITY | {name:12} | heard_at={heard_at:?} | final={final_text}");
    }
    if let Ok(path) = std::env::var("KEYTAO_PARITY_OUT") {
        fs::write(&path, out).expect("write parity output");
    }
}

#[allow(dead_code)]
fn _unused_mix_guard() {
    let _ = mix_add(&[0], &[0]);
}
