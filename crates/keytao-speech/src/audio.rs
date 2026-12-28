/// Sample rate expected by SenseVoice (16 kHz mono PCM16).
pub const SAMPLE_RATE: usize = 16_000;

/// Minimum audio length (0.3 s = 4800 samples) below which transcribe returns empty text.
pub const MIN_TRANSCRIBE_SAMPLES: usize = SAMPLE_RATE * 3 / 10; // 4800

/// Maximum single-pass audio length (30 s).
pub const MAX_CHUNK_SAMPLES: usize = SAMPLE_RATE * 30; // 480_000

/// Lower bound of the quietest-cut search window for >30 s audio (20 s).
pub const CUT_WINDOW_START_SAMPLES: usize = SAMPLE_RATE * 20; // 320_000

/// Frame size used for speech-activity & energy calculations (20 ms = 320 samples).
pub const FRAME_SAMPLES: usize = SAMPLE_RATE / 50; // 320

/// Very low absolute floor (normalized RMS, ~ -64.4 dBFS) so quiet speech down to 2%
/// passes while digital silence stays rejected. Steady noise is rejected relative to the
/// tracked noise floor and by SenseVoice's own no-speech / confidence filter.
pub const SPEECH_FRAME_RMS_MIN: f32 = 0.0006;

/// Multiplier above the tracked noise floor required for a frame to trigger speech onset.
pub const NOISE_FLOOR_RATIO: f32 = 1.65;

/// Lower multiplier used while already inside an utterance (hysteresis) so quiet trailing
/// syllables stay inside the utterance instead of triggering a premature pause cut.
pub const NOISE_FLOOR_HOLD_RATIO: f32 = 1.35;

/// Upper cap for the tracked noise floor so steady noise/hum up to RMS 0.06 raises the
/// floor above itself while loud sustained speech tones (> 0.12 RMS) remain active.
pub const NOISE_FLOOR_MAX: f32 = 0.072;

/// Minimum sustained active frames (each 20 ms) required within a window to distinguish
/// real speech from isolated impulsive keyboard clicks (10-40 ms).
const MIN_SUSTAINED_SPEECH_FRAMES: usize = 5; // 100 ms

/// Compute normalized RMS energy in `0.0..=1.0` for a slice of PCM16 samples.
pub fn rms_level(samples: &[i16]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let mut sum_sq = 0.0f64;
    for &s in samples {
        let v = f64::from(s) / 32768.0;
        sum_sq += v * v;
    }
    let rms = (sum_sq / samples.len() as f64).sqrt() as f32;
    rms.clamp(0.0, 1.0)
}

/// Returns true if any 20 ms frame exceeds `SPEECH_FRAME_RMS_MIN`, skipping pure digital
/// silence without dropping quiet speech over music or steady background noise.
pub(crate) fn has_audible_signal(samples: &[i16]) -> bool {
    samples
        .chunks(FRAME_SAMPLES)
        .any(|frame| rms_level(frame) >= SPEECH_FRAME_RMS_MIN)
}

/// Returns true when a 20 ms frame is a periodic vocal/harmonic tone in ~82..800 Hz
/// (such as a held vowel), while returning false for broadband noise (white/fan/breathing)
/// and 50/60 Hz mains hum (whose periods exceed 266 samples).
pub(crate) fn is_tonal_voice_frame(frame: &[i16]) -> bool {
    const WIN: usize = 120;
    const MAX_LAG: usize = 196; // 16000 / 196 = 81.6 Hz (above 50/60 Hz mains hum)
    if frame.len() < WIN + MAX_LAG {
        return false;
    }
    let mean = frame.iter().map(|&s| f32::from(s)).sum::<f32>() / frame.len() as f32;
    let mut x = [0.0f32; FRAME_SAMPLES];
    for (dst, &s) in x.iter_mut().zip(frame.iter()) {
        *dst = f32::from(s) - mean;
    }
    let e0: f32 = x[..WIN].iter().map(|&v| v * v).sum();
    if e0 < 1.0 {
        return false;
    }
    let mut saw_zero_crossing = false;
    let mut lag = 2usize;
    while lag <= MAX_LAG {
        let mut dot = 0.0f32;
        let mut e1 = 0.0f32;
        for i in 0..WIN {
            let a = x[i];
            let b = x[i + lag];
            dot += a * b;
            e1 += b * b;
        }
        if e1 > 1.0 {
            let r = dot / (e0 * e1).sqrt();
            if r <= 0.0 {
                saw_zero_crossing = true;
            } else if saw_zero_crossing && r >= 0.65 {
                return true;
            }
        }
        lag += 2;
    }
    false
}

/// Returns true if a single 20 ms frame looks like a speech-bearing frame rather than
/// silence, steady noise at or near the tracked floor, or an isolated sharp click transient.
pub fn is_speech_like_frame(frame: &[i16], noise_floor: f32) -> bool {
    is_speech_like_frame_with_ratio(frame, noise_floor, NOISE_FLOOR_RATIO)
}

/// Same as [`is_speech_like_frame`] with an explicit noise-floor multiplier (used for
/// onset vs in-utterance hold hysteresis).
pub(crate) fn is_speech_like_frame_with_ratio(
    frame: &[i16],
    noise_floor: f32,
    ratio: f32,
) -> bool {
    if frame.is_empty() {
        return false;
    }
    let rms = rms_level(frame);
    let threshold = SPEECH_FRAME_RMS_MIN.max(noise_floor * ratio);
    if rms < threshold {
        return false;
    }

    // Reject single-sample / ultra-sharp impulsive spikes (high crest factor + very short duty cycle).
    let mut peak = 0i32;
    let mut above_half_rms = 0usize;
    let half_rms_i16 = (rms * 32768.0 * 0.5) as i32;
    for &s in frame {
        let a = i32::from(s).abs();
        if a > peak {
            peak = a;
        }
        if a >= half_rms_i16 {
            above_half_rms += 1;
        }
    }
    let peak_f = peak as f32 / 32768.0;
    let crest = if rms > 1e-6 { peak_f / rms } else { 0.0 };
    // Pure impulsive clicks concentrate energy in <15% of the 20 ms frame with crest > 6.5.
    if crest > 6.5 && above_half_rms * 7 < frame.len() {
        return false;
    }
    true
}

/// Returns true when the audio clip contains sustained speech-like energy above its
/// ambient noise floor (rejecting silence, steady noise/hum, and isolated keyboard clicks).
pub fn contains_speech(samples: &[i16]) -> bool {
    if samples.len() < MIN_TRANSCRIBE_SAMPLES {
        return false;
    }
    let frames: Vec<f32> = samples
        .as_chunks::<FRAME_SAMPLES>()
        .0
        .iter()
        .map(|chunk| rms_level(chunk))
        .collect();
    if frames.is_empty() {
        return false;
    }

    // Estimate ambient floor from the 15th percentile of frame RMS, capped at NOISE_FLOOR_MAX
    // so steady noise/hum up to RMS 0.06 raises the floor above itself while quiet speech
    // (which has leading/inter-syllable valleys) and loud sustained speech pass cleanly.
    let mut sorted = frames.clone();
    sorted.sort_by(|a, b| a.total_cmp(b));
    let p15 = sorted[sorted.len() * 15 / 100];
    let noise_floor = p15.min(NOISE_FLOOR_MAX);

    // Count longest run of active frames allowing 1-frame (20 ms) micro-dips inside speech.
    let mut active_run = 0usize;
    let mut best_run = 0usize;
    let mut dip = 0usize;

    for chunk in samples.as_chunks::<FRAME_SAMPLES>().0 {
        if is_speech_like_frame(chunk, noise_floor) {
            active_run += 1;
            dip = 0;
            if active_run > best_run {
                best_run = active_run;
            }
        } else if active_run > 0 && dip == 0 {
            dip = 1;
        } else {
            active_run = 0;
            dip = 0;
        }
    }

    best_run >= MIN_SUSTAINED_SPEECH_FRAMES
}

/// Finds the sample index of the quietest window center within `[search_start, search_end]`.
/// Uses a 100 ms sliding RMS window stepped by 20 ms.
pub fn find_quietest_cut(samples: &[i16], search_start: usize, search_end: usize) -> usize {
    let end = search_end.min(samples.len());
    let start = search_start.min(end);
    let win = SAMPLE_RATE / 10; // 100 ms = 1600 samples
    let step = FRAME_SAMPLES; // 20 ms = 320 samples

    if end <= start + win {
        return end;
    }

    let mut best_energy = f64::INFINITY;
    let mut best_center = end;
    let mut pos = start;
    while pos + win <= end {
        let slice = &samples[pos..pos + win];
        let mut sum_sq = 0.0f64;
        for &s in slice {
            let v = f64::from(s);
            sum_sq += v * v;
        }
        if sum_sq < best_energy {
            best_energy = sum_sq;
            best_center = pos + win / 2;
        }
        pos += step;
    }
    best_center
}

/// Splits audio longer than 30 s into chunks, each cut at the quietest point between 20 s and 30 s.
pub fn split_long_audio(samples: &[i16]) -> Vec<&[i16]> {
    if samples.len() <= MAX_CHUNK_SAMPLES {
        return vec![samples];
    }
    let mut chunks = Vec::new();
    let mut offset = 0usize;
    while offset < samples.len() {
        let remaining = samples.len() - offset;
        if remaining <= MAX_CHUNK_SAMPLES {
            chunks.push(&samples[offset..]);
            break;
        }
        let slice = &samples[offset..offset + MAX_CHUNK_SAMPLES];
        let cut = find_quietest_cut(slice, CUT_WINDOW_START_SAMPLES, MAX_CHUNK_SAMPLES);
        let cut = cut.clamp(CUT_WINDOW_START_SAMPLES, MAX_CHUNK_SAMPLES);
        chunks.push(&samples[offset..offset + cut]);
        offset += cut;
    }
    chunks
}

/// Removes trailing CJK closing punctuation from an in-progress `open` hypothesis to keep it calm.
pub fn calm_open_text(text: &str) -> String {
    text.trim_end_matches(['。', '，', '？', '！']).to_string()
}

/// Joins two recognized text segments cleanly without introducing stray spaces inside CJK
/// or gluing adjacent Latin words together.
pub fn join_segments(fixed: &str, next: &str) -> String {
    let a = fixed.trim();
    let b = next.trim();
    if a.is_empty() {
        return b.to_string();
    }
    if b.is_empty() {
        return a.to_string();
    }
    let last = a.chars().next_back().unwrap();
    let first = b.chars().next().unwrap();
    let needs_space = last.is_ascii_alphanumeric() && first.is_ascii_alphanumeric()
        || (matches!(last, '.' | ',' | '?' | '!' | ':' | ';') && first.is_ascii_alphanumeric());
    if needs_space {
        format!("{a} {b}")
    } else {
        format!("{a}{b}")
    }
}
