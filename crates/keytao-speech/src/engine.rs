use std::ffi::{CStr, CString, c_char};
use std::fs::File;
use std::io::Read;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::SystemTime;

use memmap2::Mmap;

use crate::audio::{
    FRAME_SAMPLES, MIN_TRANSCRIBE_SAMPLES, SAMPLE_RATE, has_audible_signal,
    is_speech_like_frame_with_ratio, join_segments, rms_level, split_long_audio,
};
use crate::error::Error;
use crate::gguf::{ModelInfo, parse_model_header_from_file};
use crate::tinyasr_backend::TinyAsrBackend;

#[repr(C)]
struct KeytaoSvHandle {
    _private: [u8; 0],
}

#[repr(C)]
struct KeytaoSvConfig {
    input_size: i32,
    output_size: i32,
    n_head: i32,
    num_blocks: i32,
    tp_blocks: i32,
    kernel_size: i32,
    vocab_size: i32,
    blank_id: i32,
    n_threads: i32,
}

#[repr(C)]
struct KeytaoSvTensorDesc {
    name: *const c_char,
    ggml_type: i32,
    n_dims: i32,
    ne: [i64; 4],
    data_offset: usize,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy)]
pub(crate) struct KeytaoSvDecodeStats {
    pub total_audio_frames: i32,
    pub blank_frames: i32,
    pub written_tokens: i32,
    pub mean_token_prob: f32,
    pub lang_id: i32,
    pub emo_id: i32,
    pub event_id: i32,
    pub nospeech_prob: f32,
    pub speech_event_prob: f32,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy)]
pub(crate) struct KeytaoSvFrameToken {
    pub frame: i32,
    pub token_id: i32,
    pub prob: f32,
}

#[derive(Debug, Default, Clone, Copy)]
pub(crate) struct ContentDecodeStats {
    pub total_audio_frames: i32,
    pub blank_frames: i32,
    pub written_tokens: i32,
    pub mean_token_prob: f32,
    pub first_content_frame: Option<i32>,
    pub last_content_frame: Option<i32>,
    pub lang_id: i32,
    pub nospeech_prob: f32,
}

pub(crate) fn is_punctuation_char(c: char) -> bool {
    matches!(
        c,
        '.' | ','
            | '?'
            | '!'
            | ':'
            | ';'
            | '-'
            | '—'
            | '–'
            | '…'
            | '"'
            | '\''
            | '('
            | ')'
            | '['
            | ']'
            | '{'
            | '}'
            | '。'
            | '，'
            | '？'
            | '！'
            | '、'
            | '：'
            | '；'
            | '“'
            | '”'
            | '‘'
            | '’'
            | '（'
            | '）'
            | '《'
            | '》'
            | '「'
            | '」'
            | '·'
            | '~'
            | '～'
    )
}

pub(crate) fn is_content_piece(piece: &str) -> bool {
    if piece.is_empty() || (piece.starts_with("<|") && piece.ends_with("|>")) {
        return false;
    }
    piece
        .chars()
        .any(|c| c != '\u{2581}' && !c.is_whitespace() && !is_punctuation_char(c))
}

pub(crate) fn compute_content_stats(
    raw: &KeytaoSvDecodeStats,
    frame_tokens: &[KeytaoSvFrameToken],
    vocab: &[String],
) -> ContentDecodeStats {
    const TOKEN_SPECIAL_START: i32 = 24884;
    let mut content_frames = 0i32;
    let mut written_tokens = 0i32;
    let mut prob_sum = 0.0f64;
    let mut first_content_frame: Option<i32> = None;
    let mut last_content_frame: Option<i32> = None;

    for ft in frame_tokens {
        if ft.token_id <= 2 || ft.token_id >= TOKEN_SPECIAL_START {
            continue;
        }
        let Some(piece) = vocab.get(ft.token_id as usize) else {
            continue;
        };
        if !is_content_piece(piece) {
            continue;
        }
        content_frames += 1;
        first_content_frame = Some(first_content_frame.map_or(ft.frame, |f| f.min(ft.frame)));
        last_content_frame = Some(last_content_frame.map_or(ft.frame, |f| f.max(ft.frame)));
        if ft.prob >= 0.0 {
            prob_sum += f64::from(ft.prob);
            written_tokens += 1;
        }
    }

    let blank_frames = (raw.total_audio_frames - content_frames).max(0);
    let mean_token_prob = if written_tokens > 0 {
        (prob_sum / f64::from(written_tokens)) as f32
    } else {
        0.0
    };
    ContentDecodeStats {
        total_audio_frames: raw.total_audio_frames,
        blank_frames,
        written_tokens,
        mean_token_prob,
        first_content_frame,
        last_content_frame,
        lang_id: raw.lang_id,
        nospeech_prob: raw.nospeech_prob,
    }
}

const KEYTAO_SV_OK: i32 = 0;
const KEYTAO_SV_CANCELLED: i32 = 4;

unsafe extern "C" {
    fn keytao_sv_compute_fbank(
        pcm: *const i16,
        n_samples: usize,
        out: *mut f32,
        out_cap: usize,
        out_frames: *mut i32,
    ) -> i32;

    fn keytao_sv_open(
        mmap_base: *const u8,
        mmap_len: usize,
        cfg: *const KeytaoSvConfig,
        query_tokens: *const i32,
        n_query_tokens: usize,
        tensors: *const KeytaoSvTensorDesc,
        n_tensors: usize,
        out_handle: *mut *mut KeytaoSvHandle,
        err_buf: *mut c_char,
        err_cap: usize,
    ) -> i32;

    fn keytao_sv_transcribe_ids_frames(
        handle: *mut KeytaoSvHandle,
        pcm: *const i16,
        n_samples: usize,
        cancel_flag: *const u8,
        out_ids: *mut i32,
        out_ids_cap: usize,
        out_len: *mut usize,
        out_stats: *mut KeytaoSvDecodeStats,
        out_frames: *mut KeytaoSvFrameToken,
        out_frames_cap: usize,
        out_frames_len: *mut usize,
        err_buf: *mut c_char,
        err_cap: usize,
    ) -> i32;

    fn keytao_sv_close(handle: *mut KeytaoSvHandle);
    fn keytao_sv_simd_variant() -> *const c_char;
}

/// Returns the active runtime SIMD path selected for Q8_0 / F32 matmul kernels.
pub fn simd_variant() -> &'static str {
    // SAFETY: returns a static null-terminated ASCII string from C++.
    unsafe {
        let ptr = keytao_sv_simd_variant();
        if ptr.is_null() {
            "unknown"
        } else {
            CStr::from_ptr(ptr).to_str().unwrap_or("unknown")
        }
    }
}

/// Computes SenseVoice's 560-dim LFR log-mel filterbank features from 16 kHz mono PCM16.
/// Returns `(num_frames, features)` where `features.len() == num_frames * 560`.
pub fn compute_fbank(samples: &[i16]) -> Result<(usize, Vec<f32>), Error> {
    let mut frames: i32 = 0;
    let status = unsafe {
        keytao_sv_compute_fbank(
            samples.as_ptr(),
            samples.len(),
            std::ptr::null_mut(),
            0,
            &mut frames,
        )
    };
    if status != KEYTAO_SV_OK {
        return Err(Error::Engine("failed to query fbank frame count".into()));
    }
    if frames <= 0 {
        return Ok((0, Vec::new()));
    }
    let frames_usize = frames as usize;
    let mut out = vec![0.0f32; frames_usize * 560];
    let status = unsafe {
        keytao_sv_compute_fbank(
            samples.as_ptr(),
            samples.len(),
            out.as_mut_ptr(),
            out.len(),
            &mut frames,
        )
    };
    if status != KEYTAO_SV_OK {
        return Err(Error::Engine("failed to compute fbank features".into()));
    }
    Ok((frames as usize, out))
}

fn recommended_threads_for(
    fast_cores: Option<usize>,
    total_cpus: usize,
    is_android: bool,
) -> usize {
    let detected = fast_cores.unwrap_or(total_cpus);
    if is_android {
        let cap = (total_cpus / 2).clamp(1, 2);
        detected.clamp(1, cap)
    } else {
        detected.clamp(1, 4)
    }
}

/// Detects the number of fast (performance) CPU cores, clamped to `1..=4`
/// (on Android: at most 2 and never more than half of available processors, at least 1).
pub fn recommended_threads() -> usize {
    let total_cpus = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(2);
    recommended_threads_for(fast_core_count(), total_cpus, cfg!(target_os = "android"))
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
fn fast_core_count() -> Option<usize> {
    use std::ffi::CString;
    let name = CString::new("hw.perflevel0.physicalcpu").ok()?;
    let mut val: i32 = 0;
    let mut size = std::mem::size_of::<i32>();
    let rc = unsafe {
        libc::sysctlbyname(
            name.as_ptr(),
            (&mut val as *mut i32).cast(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    };
    if rc == 0 && val > 0 {
        Some(val as usize)
    } else {
        None
    }
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn fast_core_count() -> Option<usize> {
    // On heterogeneous mobile ARM SoCs (big.LITTLE / prime+big+little), read
    // cpuinfo_max_freq per core and count cores in the upper frequency tier (>= 80% of max).
    let entries = std::fs::read_dir("/sys/devices/system/cpu").ok()?;
    let mut freqs = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if !name_str.starts_with("cpu")
            || name_str.len() <= 3
            || !name_str[3..].bytes().all(|b| b.is_ascii_digit())
        {
            continue;
        }
        let freq_path = entry.path().join("cpufreq/cpuinfo_max_freq");
        if let Ok(text) = std::fs::read_to_string(freq_path) {
            if let Ok(khz) = text.trim().parse::<u64>() {
                if khz > 0 {
                    freqs.push(khz);
                }
            }
        }
    }
    let &max_freq = freqs.iter().max()?;
    let threshold = max_freq * 80 / 100;
    let fast = freqs.iter().filter(|&&f| f >= threshold).count();
    if fast > 0 { Some(fast) } else { None }
}

#[cfg(not(any(
    target_os = "macos",
    target_os = "ios",
    target_os = "linux",
    target_os = "android"
)))]
fn fast_core_count() -> Option<usize> {
    None
}

fn open_model_file(path: &Path) -> Result<File, Error> {
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        // FILE_SHARE_READ (1): allow concurrent readers while preventing other processes
        // from overwriting or deleting the mapped model file while this recognizer is open.
        let file = std::fs::OpenOptions::new()
            .read(true)
            .share_mode(1)
            .open(path)?;
        Ok(file)
    }
    #[cfg(not(windows))]
    {
        Ok(File::open(path)?)
    }
}

fn c_err_string(buf: &[c_char]) -> String {
    // SAFETY: buf is always zero-initialized and null-terminated by vsnprintf.
    unsafe { CStr::from_ptr(buf.as_ptr()) }
        .to_string_lossy()
        .into_owned()
}

struct SenseVoiceBackend {
    vocab: Vec<String>,
    // Kept open alongside the mmap so we can fstat the mapped inode before each run
    // to detect in-place truncation or modification (preventing SIGBUS on Unix).
    file: File,
    expected_len: u64,
    expected_mtime: Option<SystemTime>,
    // Field drop order matters: `handle` borrows pointers into `_mmap`, so `handle` MUST
    // be dropped before `_mmap`! We also explicitly close `handle` in `Drop`.
    handle: *mut KeytaoSvHandle,
    _mmap: Mmap,
    id_scratch: Vec<i32>,
    frame_scratch: Vec<KeytaoSvFrameToken>,
}

// SAFETY: `SenseVoiceBackend` owns its ggml handle and mmap exclusively; `&mut self` is required
// for transcription, so moving it across threads (e.g. into a `Session` worker) is sound.
unsafe impl Send for SenseVoiceBackend {}

impl Drop for SenseVoiceBackend {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                keytao_sv_close(self.handle);
            }
            self.handle = std::ptr::null_mut();
        }
    }
}

enum Backend {
    SenseVoice(Box<SenseVoiceBackend>),
    TinyAsr(Box<TinyAsrBackend>),
}

/// Offline speech recognizer supporting both SenseVoiceSmall (GGUF) and TinyASR (`tinyasr-config-1`).
pub struct Recognizer {
    info: ModelInfo,
    threads: usize,
    backend: Backend,
}

/// One SenseVoice LFR frame = 6 STFT hops of 160 samples = 960 samples (60 ms).
const LFR_FRAME_SAMPLES: usize = 960;
const LFR_WINDOW_TAIL_SAMPLES: usize = 400;

/// Context margin kept on each side of the detected word span for second-pass decoding (0.40 s).
const SECOND_PASS_MARGIN_SAMPLES: usize = SAMPLE_RATE * 4 / 10;

/// Maximum cropped span length eligible for second-pass re-decoding (6 s).
/// Prevents long multi-sentence chunks from incurring a costly redundant full-length second pass.
const MAX_SECOND_PASS_SPAN_SAMPLES: usize = SAMPLE_RATE * 6;

/// SenseVoiceSmall pinned `<|nospeech|>` language token ID.
const TOKEN_NOSPEECH: i32 = 24992;

/// Minimum content-token probability for single-token or sparse (`blank_ratio >= 0.90`) outputs.
/// Measured on Tuning Half (0.40 s span margin):
///   hard non-speech (plucked music / formant hum, tok=1): <= 0.615 (8/9), 1 outlier at 0.700
///   real short answers (tok=1): >= 0.654 (ko/en/zh/yue)
const MIN_CONTENT_PROB_SPARSE: f32 = 0.64;

/// Minimum content-token probability for multi-token dense (`written_tokens >= 2 && blank < 0.90`)
/// spans (e.g. 20%-volume short cuts in -50/-45 dBFS room noise).
const MIN_CONTENT_PROB_DENSE: f32 = 0.36;

/// First-pass high-confidence fallback threshold when a tight second-pass crop confuses language
/// on a single very short syllable (e.g. Cantonese "好。" at p1 = 0.948..0.996 vs non-speech <= 0.915).
const FIRST_PASS_HIGH_CONF_FALLBACK: f32 = 0.94;

/// Returns true when an already-accepted Pass 1 should be kept after Pass 2 is rejected:
/// - Pass 2 came back empty (e.g. crop clipped a boundary word),
/// - Pass 1 already had multiple content tokens (e.g. two short words spanning an inner pause
///   that stays sparse in Pass 2; single-token music hallucinations have `written_tokens == 1`), or
/// - Pass 1 was unmistakably high-confidence (`>= 0.94`, above all single-token non-speech <= 0.915).
pub(crate) fn should_keep_accepted_pass1(
    pass1_stats: &ContentDecodeStats,
    pass2_text: &str,
) -> bool {
    pass2_text.is_empty()
        || pass1_stats.written_tokens >= 2
        || pass1_stats.mean_token_prob >= FIRST_PASS_HIGH_CONF_FALLBACK
}

/// Decoded single-segment result carrying metadata used for cross-piece repetition filtering.
#[derive(Debug, Clone, Default)]
pub(crate) struct SegmentDecode {
    pub text: String,
    pub sparse_single_word: Option<String>,
}

/// Computes the sample slice `[start, end)` around `[first_frame, last_frame]` with `0.40 s` margin
/// on both sides. Returns `None` if the piece is not substantially longer than the span (< 25% trimmed).
pub(crate) fn compute_second_pass_span(
    chunk_len: usize,
    first_frame: i32,
    last_frame: i32,
) -> Option<(usize, usize)> {
    if chunk_len < MIN_TRANSCRIBE_SAMPLES || first_frame < 0 || last_frame < first_frame {
        return None;
    }
    let mut start = (first_frame as usize * LFR_FRAME_SAMPLES)
        .saturating_sub(SECOND_PASS_MARGIN_SAMPLES);
    let mut end = ((last_frame as usize + 1) * LFR_FRAME_SAMPLES
        + LFR_WINDOW_TAIL_SAMPLES
        + SECOND_PASS_MARGIN_SAMPLES)
        .min(chunk_len);
    if end.saturating_sub(start) < MIN_TRANSCRIBE_SAMPLES {
        let mid = (start + end) / 2;
        start = mid.saturating_sub(MIN_TRANSCRIBE_SAMPLES / 2);
        end = (start + MIN_TRANSCRIBE_SAMPLES).min(chunk_len);
        start = end.saturating_sub(MIN_TRANSCRIBE_SAMPLES);
    }
    let span_len = end.saturating_sub(start);
    // Only re-decode when the full piece is much longer than the word span plus margins (>= 25% trimmed)
    // and the word span itself is compact (<= 6 s).
    if (MIN_TRANSCRIBE_SAMPLES..=MAX_SECOND_PASS_SPAN_SAMPLES).contains(&span_len)
        && span_len * 4 <= chunk_len * 3
    {
        Some((start, end))
    } else {
        None
    }
}

/// Returns true when a first-pass result with content tokens is doubtful enough to justify a
/// second pass on the cropped word span (ordinary clear sentences return false and cost nothing).
pub(crate) fn is_doubtful_first_pass(stats: &ContentDecodeStats) -> bool {
    if stats.total_audio_frames <= 0 || stats.written_tokens <= 0 {
        return false;
    }
    let blank_ratio = stats.blank_frames as f32 / stats.total_audio_frames as f32;
    blank_ratio >= 0.94
        || stats.mean_token_prob < 0.78
        || stats.lang_id == TOKEN_NOSPEECH
        || stats.nospeech_prob >= 0.5
}

/// Normalizes a single short word (1..=6 non-punctuation chars, no internal spaces) emitted from
/// a long sparse piece (`>= 5 s`, `blank_ratio >= 0.96`, `mean_token_prob < 0.85`).
pub(crate) fn sparse_single_word_key(
    text: &str,
    chunk_len: usize,
    pass1_stats: &ContentDecodeStats,
    final_stats: &ContentDecodeStats,
) -> Option<String> {
    if chunk_len < SAMPLE_RATE * 5
        || final_stats.written_tokens != 1
        || final_stats.mean_token_prob >= 0.85
        || pass1_stats.total_audio_frames <= 0
    {
        return None;
    }
    let br1 = pass1_stats.blank_frames as f32 / pass1_stats.total_audio_frames as f32;
    if br1 < 0.96 {
        return None;
    }
    let trimmed = text.trim();
    let mut norm = String::new();
    for c in trimmed.chars() {
        if c.is_whitespace() {
            if !norm.is_empty() {
                return None;
            }
            continue;
        }
        if is_punctuation_char(c) {
            continue;
        }
        for lc in c.to_lowercase() {
            norm.push(lc);
        }
    }
    let n_chars = norm.chars().count();
    if (1..=6).contains(&n_chars) {
        Some(norm)
    } else {
        None
    }
}

/// Fallback energy-burst locator used only when Pass 1 emitted zero content tokens on a `>= 3 s`
/// chunk (e.g. a very quiet 20%-volume monosyllable after 8 s of -45 dBFS room noise).
/// Returns `None` for steady noise, tones, clicks, or music spanning the full chunk.
pub(crate) fn find_localized_speech_span(chunk: &[i16]) -> Option<(usize, usize)> {
    if chunk.len() < SAMPLE_RATE * 3 {
        return None;
    }
    let frames = chunk.as_chunks::<FRAME_SAMPLES>().0;
    if frames.len() < 150 {
        return None;
    }
    let mut levels: Vec<f32> = frames.iter().map(|f| rms_level(f)).collect();
    levels.sort_by(|a, b| a.total_cmp(b));
    let floor = levels[levels.len() * 15 / 100];

    let mut run = 0usize;
    let mut dip = 0usize;
    let mut run_start = 0usize;
    let mut first_burst: Option<usize> = None;
    let mut last_burst: Option<usize> = None;

    for (idx, frame) in frames.iter().enumerate() {
        if is_speech_like_frame_with_ratio(frame, floor, 1.8) {
            if run == 0 {
                run_start = idx;
            }
            run += 1;
            dip = 0;
            if run >= 4 {
                first_burst = Some(first_burst.map_or(run_start, |f| f.min(run_start)));
                last_burst = Some(idx);
            }
        } else if run > 0 && dip == 0 {
            dip = 1;
        } else {
            run = 0;
            dip = 0;
        }
    }

    let (f0, f1) = (first_burst?, last_burst?);
    let start = (f0 * FRAME_SAMPLES).saturating_sub(SECOND_PASS_MARGIN_SAMPLES);
    let end = ((f1 + 1) * FRAME_SAMPLES + SECOND_PASS_MARGIN_SAMPLES).min(chunk.len());
    let span_len = end.saturating_sub(start);
    if span_len >= MIN_TRANSCRIBE_SAMPLES && span_len * 4 <= chunk.len() * 3 {
        Some((start, end))
    } else {
        None
    }
}

impl SenseVoiceBackend {
    fn open(path: &Path, threads: usize) -> Result<(Self, ModelInfo), Error> {
        let file = open_model_file(path)?;
        let meta = file.metadata()?;
        let expected_len = meta.len();
        let expected_mtime = meta.modified().ok();

        let parsed = parse_model_header_from_file(&file, true)?;

        // SAFETY: The file is kept open and we verify file length + mtime via fstat before
        // every run; on Windows FILE_SHARE_READ prevents concurrent writes/truncation.
        let mmap = unsafe { Mmap::map(&file)? };
        if (mmap.len() as u64) != expected_len {
            return Err(Error::ModelFileChanged(
                "file size changed while mapping model".into(),
            ));
        }

        let cfg = KeytaoSvConfig {
            input_size: parsed.info.input_size as i32,
            output_size: parsed.info.output_size as i32,
            n_head: parsed.info.attention_heads as i32,
            num_blocks: parsed.info.num_blocks as i32,
            tp_blocks: parsed.info.tp_blocks as i32,
            kernel_size: parsed.info.kernel_size as i32,
            vocab_size: parsed.info.vocab_size as i32,
            blank_id: parsed.info.blank_id as i32,
            n_threads: threads as i32,
        };

        let c_names: Vec<CString> = parsed
            .tensors
            .iter()
            .map(|t| {
                CString::new(t.name.as_str())
                    .map_err(|_| Error::InvalidModel(format!("nul byte in tensor name {}", t.name)))
            })
            .collect::<Result<_, _>>()?;

        let mut descs = Vec::with_capacity(parsed.tensors.len());
        for (t, cname) in parsed.tensors.iter().zip(c_names.iter()) {
            let mut ne = [1i64; 4];
            for (idx, &d) in t.dims.iter().enumerate() {
                ne[idx] = i64::try_from(d)
                    .map_err(|_| Error::InvalidModel("tensor dimension overflow".into()))?;
            }
            let data_offset = usize::try_from(t.abs_offset)
                .map_err(|_| Error::InvalidModel("tensor offset exceeds address space".into()))?;
            descs.push(KeytaoSvTensorDesc {
                name: cname.as_ptr(),
                ggml_type: t.ggml_type as i32,
                n_dims: t.dims.len() as i32,
                ne,
                data_offset,
            });
        }

        let mut handle: *mut KeytaoSvHandle = std::ptr::null_mut();
        let mut err_buf = [0 as c_char; 512];
        let status = unsafe {
            keytao_sv_open(
                mmap.as_ptr(),
                mmap.len(),
                &cfg,
                parsed.query_tokens.as_ptr(),
                parsed.query_tokens.len(),
                descs.as_ptr(),
                descs.len(),
                &mut handle,
                err_buf.as_mut_ptr(),
                err_buf.len(),
            )
        };
        if status != KEYTAO_SV_OK || handle.is_null() {
            return Err(Error::Engine(c_err_string(&err_buf)));
        }

        Ok((
            Self {
                vocab: parsed.vocab,
                file,
                expected_len,
                expected_mtime,
                handle,
                _mmap: mmap,
                id_scratch: vec![0i32; 2048],
                frame_scratch: vec![KeytaoSvFrameToken::default(); 1024],
            },
            parsed.info,
        ))
    }

    fn verify_mapping_intact(&self) -> Result<(), Error> {
        let meta = self.file.metadata()?;
        if meta.len() != self.expected_len {
            return Err(Error::ModelFileChanged(format!(
                "size changed from {} to {}",
                self.expected_len,
                meta.len()
            )));
        }
        if let (Some(orig), Ok(now)) = (self.expected_mtime, meta.modified())
            && now != orig
        {
            return Err(Error::ModelFileChanged(
                "file modification time changed while mapped".into(),
            ));
        }
        Ok(())
    }

    fn transcribe_chunk_with_content_stats(
        &mut self,
        samples: &[i16],
        cancel: &AtomicBool,
    ) -> Result<(Vec<i32>, ContentDecodeStats, KeytaoSvDecodeStats), Error> {
        if cancel.load(Ordering::Relaxed) {
            return Err(Error::Cancelled);
        }
        self.verify_mapping_intact()?;
        if samples.is_empty() {
            return Ok((
                Vec::new(),
                ContentDecodeStats::default(),
                KeytaoSvDecodeStats::default(),
            ));
        }
        let mut out_len: usize = 0;
        let mut out_frames_len: usize = 0;
        let mut stats = KeytaoSvDecodeStats::default();
        let mut err_buf = [0 as c_char; 512];
        // SAFETY: AtomicBool has the exact size and alignment of u8/bool; C++ reads it
        // atomically with relaxed ordering.
        let cancel_ptr = (cancel as *const AtomicBool).cast::<u8>();
        let status = unsafe {
            keytao_sv_transcribe_ids_frames(
                self.handle,
                samples.as_ptr(),
                samples.len(),
                cancel_ptr,
                self.id_scratch.as_mut_ptr(),
                self.id_scratch.len(),
                &mut out_len,
                &mut stats,
                self.frame_scratch.as_mut_ptr(),
                self.frame_scratch.len(),
                &mut out_frames_len,
                err_buf.as_mut_ptr(),
                err_buf.len(),
            )
        };
        if status == KEYTAO_SV_CANCELLED {
            return Err(Error::Cancelled);
        }
        if status != KEYTAO_SV_OK {
            return Err(Error::Engine(c_err_string(&err_buf)));
        }
        let content = compute_content_stats(
            &stats,
            &self.frame_scratch[..out_frames_len],
            &self.vocab,
        );
        Ok((self.id_scratch[..out_len].to_vec(), content, stats))
    }

    fn detokenize(&self, ids: &[i32]) -> String {
        let mut s = String::new();
        for &id in ids {
            if id < 0 || (id as usize) >= self.vocab.len() {
                continue;
            }
            let piece = &self.vocab[id as usize];
            if piece.starts_with("<|") && piece.ends_with("|>") {
                if piece == "<|nospeech|>" {
                    return String::new();
                }
                continue;
            }
            s.push_str(piece);
        }
        let replaced = s.replace('\u{2581}', " ");
        replaced.trim().to_string()
    }

    fn decode_single_chunk(
        &mut self,
        chunk: &[i16],
        cancel: &AtomicBool,
    ) -> Result<SegmentDecode, Error> {
        if chunk.len() < MIN_TRANSCRIBE_SAMPLES || !has_audible_signal(chunk) {
            return Ok(SegmentDecode::default());
        }

        let (ids1, stats1, _raw1) = self.transcribe_chunk_with_content_stats(chunk, cancel)?;
        let text1 = self.detokenize(&ids1);

        if stats1.written_tokens == 0 {
            if let Some((s0, s1)) = find_localized_speech_span(chunk) {
                let (ids2, stats2, _raw2) =
                    self.transcribe_chunk_with_content_stats(&chunk[s0..s1], cancel)?;
                let text2 = self.detokenize(&ids2);
                if Recognizer::accept_decoded_speech(&stats2, &text2) {
                    let key = sparse_single_word_key(&text2, chunk.len(), &stats1, &stats2);
                    return Ok(SegmentDecode {
                        text: text2,
                        sparse_single_word: key,
                    });
                }
            }
            return Ok(SegmentDecode::default());
        }

        if !is_doubtful_first_pass(&stats1) {
            return Ok(SegmentDecode {
                text: text1,
                sparse_single_word: None,
            });
        }

        let p1_accepted = Recognizer::accept_decoded_speech(&stats1, &text1);
        let allow_second_pass = !p1_accepted || chunk.len() >= SAMPLE_RATE * 2;
        if allow_second_pass
            && let (Some(f0), Some(f1)) = (stats1.first_content_frame, stats1.last_content_frame)
            && let Some((s0, s1)) = compute_second_pass_span(chunk.len(), f0, f1)
        {
            let (ids2, stats2, _raw2) =
                self.transcribe_chunk_with_content_stats(&chunk[s0..s1], cancel)?;
            let text2 = self.detokenize(&ids2);
            if Recognizer::accept_decoded_speech(&stats2, &text2) {
                let key = sparse_single_word_key(&text2, chunk.len(), &stats1, &stats2);
                return Ok(SegmentDecode {
                    text: text2,
                    sparse_single_word: key,
                });
            }
            if p1_accepted && should_keep_accepted_pass1(&stats1, &text2) {
                let key = sparse_single_word_key(&text1, chunk.len(), &stats1, &stats1);
                return Ok(SegmentDecode {
                    text: text1,
                    sparse_single_word: key,
                });
            }
            return Ok(SegmentDecode::default());
        }

        if p1_accepted {
            let key = sparse_single_word_key(&text1, chunk.len(), &stats1, &stats1);
            Ok(SegmentDecode {
                text: text1,
                sparse_single_word: key,
            })
        } else {
            Ok(SegmentDecode::default())
        }
    }

    fn transcribe_segment(
        &mut self,
        samples: &[i16],
        cancel: &AtomicBool,
    ) -> Result<SegmentDecode, Error> {
        if cancel.load(Ordering::Relaxed) {
            return Err(Error::Cancelled);
        }
        self.verify_mapping_intact()?;
        if samples.len() < MIN_TRANSCRIBE_SAMPLES || !has_audible_signal(samples) {
            return Ok(SegmentDecode::default());
        }
        let chunks = split_long_audio(samples);
        let mut results: Vec<SegmentDecode> = Vec::with_capacity(chunks.len());
        for chunk in chunks {
            if cancel.load(Ordering::Relaxed) {
                return Err(Error::Cancelled);
            }
            let seg = self.decode_single_chunk(chunk, cancel)?;
            if !seg.text.is_empty() {
                results.push(seg);
            }
        }
        if results.is_empty() {
            return Ok(SegmentDecode::default());
        }
        if results.len() >= 2
            && let Some(first_key) = results[0].sparse_single_word.as_deref()
            && results
                .iter()
                .all(|r| r.sparse_single_word.as_deref() == Some(first_key))
        {
            return Ok(SegmentDecode::default());
        }
        if results.len() == 1 {
            return Ok(results.pop().unwrap());
        }
        let mut combined = String::new();
        for r in results {
            combined = join_segments(&combined, &r.text);
        }
        Ok(SegmentDecode {
            text: combined,
            sparse_single_word: None,
        })
    }
}

/// The content tells the two engines apart. A config behind a link (the file, its version folder
/// or the `tinyasr` folder) is not opened for that: its own check refuses it.
pub(crate) fn looks_like_json_config(path: &Path) -> Result<bool, Error> {
    if path.extension().is_some_and(|ext| ext.eq_ignore_ascii_case("json")) {
        for part in std::path::absolute(path)?.ancestors().take(3) {
            if std::fs::symlink_metadata(part)?.file_type().is_symlink() {
                return Ok(true);
            }
        }
    }
    let mut file = File::open(path)?;
    let mut head = [0u8; 64];
    let n = file.read(&mut head)?;
    if n >= 4 && &head[..4] == b"GGUF" {
        return Ok(false);
    }
    Ok(head[..n]
        .iter()
        .find(|b| !b.is_ascii_whitespace())
        .is_some_and(|&b| b == b'{'))
}

impl Recognizer {
    /// Opens a validated SenseVoiceSmall GGUF model or TinyASR JSON config using
    /// `recommended_threads()` threads.
    pub fn open(path: impl AsRef<Path>) -> Result<Self, Error> {
        Self::open_with_threads(path, recommended_threads())
    }

    /// Opens a validated SenseVoiceSmall GGUF model or TinyASR JSON config with an explicit
    /// thread count (`>= 1`).
    pub fn open_with_threads(path: impl AsRef<Path>, threads: usize) -> Result<Self, Error> {
        let threads = threads.max(1);
        let path = path.as_ref();
        if looks_like_json_config(path)? {
            let (ta, info) = TinyAsrBackend::open(path, threads)?;
            Ok(Self {
                info,
                threads,
                backend: Backend::TinyAsr(Box::new(ta)),
            })
        } else {
            let (sv, info) = SenseVoiceBackend::open(path, threads)?;
            Ok(Self {
                info,
                threads,
                backend: Backend::SenseVoice(Box::new(sv)),
            })
        }
    }

    pub fn model_info(&self) -> &ModelInfo {
        &self.info
    }

    pub fn threads(&self) -> usize {
        self.threads
    }

    /// Returns the active language id for TinyASR recognizers, or `None` for SenseVoice.
    pub fn active_language(&self) -> Option<&str> {
        match &self.backend {
            Backend::SenseVoice(_) => None,
            Backend::TinyAsr(ta) => Some(ta.active_language_id()),
        }
    }

    pub(crate) fn prepare_dictation_language(&mut self) -> bool {
        match &mut self.backend {
            Backend::SenseVoice(_) => false,
            Backend::TinyAsr(ta) => {
                ta.reset_for_new_dictation();
                ta.has_multi_language()
            }
        }
    }

    pub(crate) fn tinyasr_backend_mut(&mut self) -> Option<&mut TinyAsrBackend> {
        match &mut self.backend {
            Backend::SenseVoice(_) => None,
            Backend::TinyAsr(ta) => Some(ta),
        }
    }

    /// Returns the number of language packs currently loaded in memory (TinyASR only, `<= 2`).
    #[doc(hidden)]
    pub fn loaded_pack_count(&self) -> usize {
        match &self.backend {
            Backend::SenseVoice(_) => 0,
            Backend::TinyAsr(ta) => ta.loaded_pack_count(),
        }
    }

    /// Runs a single <= 30 s chunk through SenseVoice and returns the raw greedy CTC token IDs
    /// (including leading `<|lang|>`, `<|emo|>`, `<|event|>`, `<|itn|>` tags, matching `reference-cli --ids`).
    pub fn transcribe_chunk_ids(
        &mut self,
        samples: &[i16],
        cancel: &AtomicBool,
    ) -> Result<Vec<i32>, Error> {
        match &mut self.backend {
            Backend::SenseVoice(sv) => {
                let (ids, _content, _raw) = sv.transcribe_chunk_with_content_stats(samples, cancel)?;
                Ok(ids)
            }
            Backend::TinyAsr(_) => Err(Error::Engine(
                "transcribe_chunk_ids is only supported by SenseVoice".into(),
            )),
        }
    }

    /// Converts raw CTC token IDs into UTF-8 text with `<|...|>` metadata tags stripped.
    pub fn detokenize(&self, ids: &[i32]) -> String {
        match &self.backend {
            Backend::SenseVoice(sv) => sv.detokenize(ids),
            Backend::TinyAsr(_) => String::new(),
        }
    }

    /// Evaluates SenseVoice's own language tag (`<|nospeech|>`), content-only blank-frame share,
    /// and content-only mean written-token probability to reject noise/hum/music hallucinations
    /// while preserving quiet speech and speech over background music, singing, TV, or applause.
    /// Punctuation tokens count neither for `mean_token_prob` nor as non-blank frames.
    /// Acoustic event tags (`<|BGM|>`, `<|Applause|>`, etc.) do not reject speech.
    pub(crate) fn accept_decoded_speech(stats: &ContentDecodeStats, text: &str) -> bool {
        if text.is_empty() {
            return false;
        }
        let has_content = text
            .chars()
            .any(|c| !c.is_whitespace() && !is_punctuation_char(c));
        if !has_content || stats.written_tokens <= 0 || stats.total_audio_frames <= 0 {
            return false;
        }
        if stats.lang_id == TOKEN_NOSPEECH || stats.nospeech_prob >= 0.5 {
            return false;
        }
        let blank_ratio = stats.blank_frames as f32 / stats.total_audio_frames as f32;
        if stats.written_tokens >= 2 && blank_ratio < 0.90 {
            return stats.mean_token_prob >= MIN_CONTENT_PROB_DENSE;
        }
        if stats.mean_token_prob < MIN_CONTENT_PROB_SPARSE {
            return false;
        }
        if blank_ratio >= 0.94 && stats.mean_token_prob < 0.78 {
            return false;
        }
        true
    }

    /// Transcribes a segment (possibly > 30 s) and returns both text and whether the entire
    /// segment reduced to a single sparse short-word candidate (used by `Session` for cross-cut
    /// repetition suppression).
    pub(crate) fn transcribe_segment(
        &mut self,
        samples: &[i16],
        cancel: &AtomicBool,
    ) -> Result<SegmentDecode, Error> {
        match &mut self.backend {
            Backend::SenseVoice(sv) => sv.transcribe_segment(samples, cancel),
            Backend::TinyAsr(ta) => ta.transcribe_segment(samples, cancel),
        }
    }

    /// Transcribes 16 kHz mono PCM16 audio into text with metadata tags removed.
    ///
    /// - Audio shorter than 0.3 s or containing only silence/noise/clicks returns `Ok("")`.
    /// - Audio longer than 30 s is split at the quietest point between 20 s and 30 s and joined.
    pub fn transcribe(&mut self, samples: &[i16], cancel: &AtomicBool) -> Result<String, Error> {
        match &mut self.backend {
            Backend::SenseVoice(sv) => Ok(sv.transcribe_segment(samples, cancel)?.text),
            Backend::TinyAsr(ta) => ta.transcribe(samples, cancel),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cpp_extern_c_catches_stl_exceptions_without_abort() {
        let dummy_mmap = [0u8; 64];
        let cfg = KeytaoSvConfig {
            input_size: 560,
            output_size: 512,
            n_head: 4,
            num_blocks: 50,
            tp_blocks: 20,
            kernel_size: 11,
            vocab_size: 25055,
            blank_id: 0,
            n_threads: 1,
        };
        let cname = CString::new("cmvn.shift").unwrap();
        let td = KeytaoSvTensorDesc {
            name: cname.as_ptr(),
            ggml_type: 0,
            n_dims: 1,
            ne: [1, 1, 1, 1],
            data_offset: 0,
        };
        let q = [0i32; 4];
        let mut handle: *mut KeytaoSvHandle = std::ptr::null_mut();
        let mut err_buf = [0 as c_char; 256];
        // Passing an impossibly huge n_query_tokens triggers std::length_error / std::bad_alloc
        // inside std::vector::assign if not caught across extern "C".
        let status = unsafe {
            keytao_sv_open(
                dummy_mmap.as_ptr(),
                dummy_mmap.len(),
                &cfg,
                q.as_ptr(),
                usize::MAX / 2,
                &td,
                1,
                &mut handle,
                err_buf.as_mut_ptr(),
                err_buf.len(),
            )
        };
        assert_ne!(status, KEYTAO_SV_OK, "huge query_tokens must return an error");
        assert!(handle.is_null(), "handle must remain null on error");
        assert!(!c_err_string(&err_buf).is_empty(), "error buffer must be populated");
    }

    #[test]
    fn accept_decoded_speech_ignores_event_tags_and_uses_nospeech_and_certainty() {
        let base = ContentDecodeStats {
            total_audio_frames: 94,
            blank_frames: 80,
            written_tokens: 14,
            mean_token_prob: 0.96,
            first_content_frame: Some(10),
            last_content_frame: Some(80),
            lang_id: 24884, // <|zh|>
            nospeech_prob: 0.001,
        };
        assert!(
            Recognizer::accept_decoded_speech(&base, "开饭时间早上9点至下午5点。"),
            "confident speech must be accepted"
        );

        let mut nospeech_lang = base;
        nospeech_lang.lang_id = 24992;
        assert!(!Recognizer::accept_decoded_speech(&nospeech_lang, "开饭时间"));

        let mut nospeech_prob = base;
        nospeech_prob.nospeech_prob = 0.55;
        assert!(!Recognizer::accept_decoded_speech(&nospeech_prob, "开饭时间"));

        let mut low_prob_single = ContentDecodeStats {
            total_audio_frames: 15,
            blank_frames: 14,
            written_tokens: 1,
            mean_token_prob: 0.61,
            first_content_frame: Some(7),
            last_content_frame: Some(7),
            lang_id: 24885,
            nospeech_prob: 0.01,
        };
        assert!(!Recognizer::accept_decoded_speech(&low_prob_single, "The."));
        low_prob_single.mean_token_prob = 0.68;
        assert!(Recognizer::accept_decoded_speech(&low_prob_single, "No."));

        let mut high_blank = base;
        high_blank.blank_frames = 90; // 95.7%
        high_blank.written_tokens = 1;
        high_blank.mean_token_prob = 0.72;
        assert!(!Recognizer::accept_decoded_speech(&high_blank, "我."));

        let mut multi_token_dense = ContentDecodeStats {
            total_audio_frames: 24,
            blank_frames: 21, // 87.5% < 90%
            written_tokens: 3,
            mean_token_prob: 0.50,
            first_content_frame: Some(8),
            last_content_frame: Some(16),
            lang_id: 24884,
            nospeech_prob: 0.0,
        };
        assert!(Recognizer::accept_decoded_speech(&multi_token_dense, "开饭时。"));
        multi_token_dense.mean_token_prob = 0.30;
        assert!(!Recognizer::accept_decoded_speech(&multi_token_dense, "开饭时。"));

        let mut punct_only = base;
        punct_only.mean_token_prob = 0.99;
        assert!(!Recognizer::accept_decoded_speech(&punct_only, "。"));
    }

    #[test]
    fn compute_content_stats_excludes_punctuation_from_prob_and_non_blank_frames() {
        let vocab = vec![
            "<blank>".to_string(),
            "<s>".to_string(),
            "</s>".to_string(),
            "▁W".to_string(),
            ",".to_string(),
            ".".to_string(),
            "▁The".to_string(),
        ];
        // Simulate Round-3 "W,,,." on 83 frames: 1 content token 'W' (prob 0.20) + 4 punct tokens (prob 0.95).
        let raw = KeytaoSvDecodeStats {
            total_audio_frames: 83,
            blank_frames: 78,
            written_tokens: 5,
            mean_token_prob: 0.80,
            lang_id: 24885,
            emo_id: 25004,
            event_id: 24993,
            nospeech_prob: 0.01,
            speech_event_prob: 0.5,
        };
        let frames = vec![
            KeytaoSvFrameToken { frame: 20, token_id: 3, prob: 0.20 }, // 'W'
            KeytaoSvFrameToken { frame: 25, token_id: 4, prob: 0.95 }, // ','
            KeytaoSvFrameToken { frame: 30, token_id: 4, prob: 0.95 }, // ','
            KeytaoSvFrameToken { frame: 35, token_id: 4, prob: 0.95 }, // ','
            KeytaoSvFrameToken { frame: 40, token_id: 5, prob: 0.95 }, // '.'
        ];
        let stats = compute_content_stats(&raw, &frames, &vocab);
        assert_eq!(stats.written_tokens, 1, "punctuation must not count as written tokens");
        assert_eq!(stats.blank_frames, 82, "punctuation frames must count as blank");
        assert!((stats.mean_token_prob - 0.20).abs() < 1e-5, "punctuation must not inflate prob");
        assert_eq!(stats.first_content_frame, Some(20));
        assert_eq!(stats.last_content_frame, Some(20));
        assert!(!Recognizer::accept_decoded_speech(&stats, "W,,,."));
    }

    #[test]
    fn second_pass_span_and_sparse_single_word_rules() {
        // 6 s chunk with word at frame 85 (~5.1 s): span ~[4.7 s .. 5.6 s] (< 75% of 6 s).
        let span = compute_second_pass_span(SAMPLE_RATE * 6, 85, 86).expect("long piece crops");
        assert!(span.0 >= SAMPLE_RATE * 4 && span.1 <= SAMPLE_RATE * 6);
        assert!(span.1 - span.0 < SAMPLE_RATE * 2);

        // Compact 1.0 s chunk with word in middle: span covers full chunk -> no second pass.
        assert!(compute_second_pass_span(SAMPLE_RATE, 5, 10).is_none());

        // Ordinary sentence is not doubtful; sparse/low-prob is doubtful.
        let clear = ContentDecodeStats {
            total_audio_frames: 80,
            blank_frames: 65,
            written_tokens: 15,
            mean_token_prob: 0.92,
            first_content_frame: Some(5),
            last_content_frame: Some(75),
            lang_id: 24884,
            nospeech_prob: 0.0,
        };
        assert!(!is_doubtful_first_pass(&clear));
        let sparse = ContentDecodeStats {
            total_audio_frames: 100,
            blank_frames: 98,
            written_tokens: 1,
            mean_token_prob: 0.85,
            first_content_frame: Some(50),
            last_content_frame: Some(50),
            lang_id: 24885,
            nospeech_prob: 0.01,
        };
        assert!(is_doubtful_first_pass(&sparse));

        // Sparse single short word key catches long-piece "The." at p=0.70, ignores high-conf or multi-word.
        let p2_low = ContentDecodeStats {
            total_audio_frames: 15,
            blank_frames: 14,
            written_tokens: 1,
            mean_token_prob: 0.70,
            first_content_frame: Some(7),
            last_content_frame: Some(7),
            lang_id: 24885,
            nospeech_prob: 0.02,
        };
        assert_eq!(
            sparse_single_word_key("The.", SAMPLE_RATE * 15, &sparse, &p2_low).as_deref(),
            Some("the")
        );
        let mut p2_high = p2_low;
        p2_high.mean_token_prob = 0.95;
        assert!(sparse_single_word_key("好。", SAMPLE_RATE * 15, &sparse, &p2_high).is_none());
        assert!(sparse_single_word_key("The.", SAMPLE_RATE * 2, &sparse, &p2_low).is_none());

        // Accepted Pass 1 fallback rules:
        // - Multi-token accepted Pass 1 (e.g. two words separated by 3 s pause) is kept.
        let multi_p1 = ContentDecodeStats {
            total_audio_frames: 95,
            blank_frames: 92,
            written_tokens: 3,
            mean_token_prob: 0.821,
            first_content_frame: Some(15),
            last_content_frame: Some(74),
            lang_id: 24884,
            nospeech_prob: 0.001,
        };
        assert!(
            should_keep_accepted_pass1(&multi_p1, "明白。"),
            "multi-token accepted Pass 1 must be kept when Pass 2 is rejected"
        );
        // - Single-token Pass 1 below 0.94 with non-empty Pass 2 stays rejected (plucked music).
        let music_p1 = ContentDecodeStats {
            total_audio_frames: 83,
            blank_frames: 82,
            written_tokens: 1,
            mean_token_prob: 0.915,
            first_content_frame: Some(40),
            last_content_frame: Some(40),
            lang_id: 24885,
            nospeech_prob: 0.016,
        };
        assert!(
            !should_keep_accepted_pass1(&music_p1, "The."),
            "single-token < 0.94 music hallucination must not bypass Pass 2 rejection"
        );
        // - Empty Pass 2 or >= 0.94 Pass 1 keeps Pass 1.
        assert!(should_keep_accepted_pass1(&music_p1, ""));
        let mut high_p1 = music_p1;
        high_p1.mean_token_prob = 0.95;
        assert!(should_keep_accepted_pass1(&high_p1, "系。"));
    }

    #[test]
    fn recommended_threads_caps_android_and_keeps_other_platforms() {
        // Android: at most 2, never more than half of processors, at least 1.
        assert_eq!(recommended_threads_for(None, 0, true), 1);
        assert_eq!(recommended_threads_for(None, 1, true), 1);
        assert_eq!(recommended_threads_for(Some(1), 1, true), 1);
        assert_eq!(recommended_threads_for(None, 2, true), 1);
        assert_eq!(recommended_threads_for(Some(2), 2, true), 1);
        assert_eq!(recommended_threads_for(None, 3, true), 1);
        assert_eq!(recommended_threads_for(Some(3), 3, true), 1);
        assert_eq!(recommended_threads_for(None, 4, true), 2);
        assert_eq!(recommended_threads_for(Some(4), 4, true), 2);
        assert_eq!(recommended_threads_for(Some(1), 4, true), 1);
        assert_eq!(recommended_threads_for(None, 8, true), 2);
        assert_eq!(recommended_threads_for(Some(4), 8, true), 2);
        assert_eq!(recommended_threads_for(Some(2), 8, true), 2);
        assert_eq!(recommended_threads_for(Some(1), 8, true), 1);
        assert_eq!(recommended_threads_for(Some(6), 12, true), 2);

        // Other platforms: unchanged (fast cores or total CPUs, clamped to 1..=4).
        assert_eq!(recommended_threads_for(None, 0, false), 1);
        assert_eq!(recommended_threads_for(None, 1, false), 1);
        assert_eq!(recommended_threads_for(None, 2, false), 2);
        assert_eq!(recommended_threads_for(None, 3, false), 3);
        assert_eq!(recommended_threads_for(None, 4, false), 4);
        assert_eq!(recommended_threads_for(None, 8, false), 4);
        assert_eq!(recommended_threads_for(Some(2), 8, false), 2);
        assert_eq!(recommended_threads_for(Some(6), 10, false), 4);
    }
}
