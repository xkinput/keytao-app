use std::ffi::{CStr, CString, c_char};
use std::fs::File;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::SystemTime;

use memmap2::Mmap;

use crate::audio::{
    MIN_TRANSCRIBE_SAMPLES, has_audible_signal, join_segments, split_long_audio,
};
use crate::error::Error;
use crate::gguf::{ModelInfo, parse_model_header_from_file};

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

    fn keytao_sv_transcribe_ids_ex(
        handle: *mut KeytaoSvHandle,
        pcm: *const i16,
        n_samples: usize,
        cancel_flag: *const u8,
        out_ids: *mut i32,
        out_ids_cap: usize,
        out_len: *mut usize,
        out_stats: *mut KeytaoSvDecodeStats,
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

/// Detects the number of fast (performance) CPU cores, clamped to `1..=4`.
pub fn recommended_threads() -> usize {
    let detected = fast_core_count().unwrap_or_else(|| {
        std::thread::available_parallelism()
            .map(|n| n.get())
            .unwrap_or(2)
    });
    detected.clamp(1, 4)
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

/// Offline SenseVoiceSmall speech recognizer backed by a zero-copy mmap'd GGUF model.
pub struct Recognizer {
    info: ModelInfo,
    vocab: Vec<String>,
    threads: usize,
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
}

// SAFETY: `Recognizer` owns its ggml handle and mmap exclusively; `&mut self` is required
// for transcription, so moving a `Recognizer` across threads (e.g. into a `Session` worker)
// is sound.
unsafe impl Send for Recognizer {}

impl Drop for Recognizer {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                keytao_sv_close(self.handle);
            }
            self.handle = std::ptr::null_mut();
        }
    }
}

impl Recognizer {
    /// Opens a validated SenseVoiceSmall GGUF model using `recommended_threads()` threads.
    pub fn open(path: impl AsRef<Path>) -> Result<Self, Error> {
        Self::open_with_threads(path, recommended_threads())
    }

    /// Opens a validated SenseVoiceSmall GGUF model with an explicit thread count (`>= 1`).
    pub fn open_with_threads(path: impl AsRef<Path>, threads: usize) -> Result<Self, Error> {
        let threads = threads.max(1);
        let file = open_model_file(path.as_ref())?;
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

        Ok(Self {
            info: parsed.info,
            vocab: parsed.vocab,
            threads,
            file,
            expected_len,
            expected_mtime,
            handle,
            _mmap: mmap,
            id_scratch: vec![0i32; 2048],
        })
    }

    pub fn model_info(&self) -> &ModelInfo {
        &self.info
    }

    pub fn threads(&self) -> usize {
        self.threads
    }

    /// Checks that the open mapped inode has not been truncated or modified in place.
    /// Note: on Unix, unlinking the path leaves the open inode intact and continues working;
    /// truncating or overwriting the open inode is detected here before touching mapped pages
    /// so we return a clean error instead of taking SIGBUS.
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

    pub(crate) fn transcribe_chunk_with_stats(
        &mut self,
        samples: &[i16],
        cancel: &AtomicBool,
    ) -> Result<(Vec<i32>, KeytaoSvDecodeStats), Error> {
        if cancel.load(Ordering::Relaxed) {
            return Err(Error::Cancelled);
        }
        self.verify_mapping_intact()?;
        if samples.is_empty() {
            return Ok((Vec::new(), KeytaoSvDecodeStats::default()));
        }
        let mut out_len: usize = 0;
        let mut stats = KeytaoSvDecodeStats::default();
        let mut err_buf = [0 as c_char; 512];
        // SAFETY: AtomicBool has the exact size and alignment of u8/bool; C++ reads it
        // atomically with relaxed ordering.
        let cancel_ptr = (cancel as *const AtomicBool).cast::<u8>();
        let status = unsafe {
            keytao_sv_transcribe_ids_ex(
                self.handle,
                samples.as_ptr(),
                samples.len(),
                cancel_ptr,
                self.id_scratch.as_mut_ptr(),
                self.id_scratch.len(),
                &mut out_len,
                &mut stats,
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
        Ok((self.id_scratch[..out_len].to_vec(), stats))
    }

    /// Runs a single <= 30 s chunk through SenseVoice and returns the raw greedy CTC token IDs
    /// (including leading `<|lang|>`, `<|emo|>`, `<|event|>`, `<|itn|>` tags, matching `reference-cli --ids`).
    pub fn transcribe_chunk_ids(
        &mut self,
        samples: &[i16],
        cancel: &AtomicBool,
    ) -> Result<Vec<i32>, Error> {
        let (ids, _stats) = self.transcribe_chunk_with_stats(samples, cancel)?;
        Ok(ids)
    }

    /// Converts raw CTC token IDs into UTF-8 text with `<|...|>` metadata tags stripped.
    pub fn detokenize(&self, ids: &[i32]) -> String {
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

    /// Evaluates SenseVoice's own language tag (`<|nospeech|>`), blank-frame share, and mean
    /// written-token probability to reject noise/hum/breathing hallucinations while preserving
    /// quiet speech and speech over background music, singing, TV, or applause.
    /// Acoustic event tags (`<|BGM|>`, `<|Applause|>`, etc.) do not reject speech.
    pub(crate) fn accept_decoded_speech(stats: &KeytaoSvDecodeStats, text: &str) -> bool {
        const TOKEN_NOSPEECH: i32 = 24992;

        if text.is_empty() {
            return false;
        }
        let has_content = text.chars().any(|c| {
            !c.is_whitespace()
                && !matches!(
                    c,
                    '.' | ','
                        | '?'
                        | '!'
                        | ':'
                        | ';'
                        | '-'
                        | '—'
                        | '…'
                        | '"'
                        | '\''
                        | '('
                        | ')'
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
                )
        });
        if !has_content || stats.written_tokens <= 0 || stats.total_audio_frames <= 0 {
            return false;
        }
        if stats.lang_id == TOKEN_NOSPEECH || stats.nospeech_prob >= 0.5 {
            return false;
        }
        // Measured gap across 4 samples (clean/music/singing/applause/fan/room noise) vs
        // pure non-speech (music/singing/hum/white/breathing/clicks/applause):
        //   non-speech with content: mean_token_prob <= 0.547 (<= 0.479 at >= 3 s, blank >= 0.960)
        //   audible speech:          mean_token_prob >= 0.696 (blank <= 0.896)
        if stats.mean_token_prob < 0.62 {
            return false;
        }
        let blank_ratio = stats.blank_frames as f32 / stats.total_audio_frames as f32;
        if blank_ratio >= 0.94 && stats.mean_token_prob < 0.78 {
            return false;
        }
        true
    }

    /// Transcribes 16 kHz mono PCM16 audio into text with metadata tags removed.
    ///
    /// - Audio shorter than 0.3 s or containing only silence/noise/clicks returns `Ok("")`.
    /// - Audio longer than 30 s is split at the quietest point between 20 s and 30 s and joined.
    pub fn transcribe(&mut self, samples: &[i16], cancel: &AtomicBool) -> Result<String, Error> {
        if cancel.load(Ordering::Relaxed) {
            return Err(Error::Cancelled);
        }
        self.verify_mapping_intact()?;
        if samples.len() < MIN_TRANSCRIBE_SAMPLES || !has_audible_signal(samples) {
            return Ok(String::new());
        }
        let chunks = split_long_audio(samples);
        let mut combined = String::new();
        for chunk in chunks {
            if cancel.load(Ordering::Relaxed) {
                return Err(Error::Cancelled);
            }
            if chunk.len() < MIN_TRANSCRIBE_SAMPLES || !has_audible_signal(chunk) {
                continue;
            }
            let (ids, stats) = self.transcribe_chunk_with_stats(chunk, cancel)?;
            let text = self.detokenize(&ids);
            if Self::accept_decoded_speech(&stats, &text) {
                combined = join_segments(&combined, &text);
            }
        }
        Ok(combined)
    }

    /// Transcribes a streaming utterance segment using the exact same model acceptance rules as
    /// [`Self::transcribe`].
    pub(crate) fn transcribe_segment(
        &mut self,
        samples: &[i16],
        cancel: &AtomicBool,
    ) -> Result<String, Error> {
        self.transcribe(samples, cancel)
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
        let base = KeytaoSvDecodeStats {
            total_audio_frames: 94,
            blank_frames: 80,
            written_tokens: 14,
            mean_token_prob: 0.96,
            lang_id: 24884, // <|zh|>
            emo_id: 25004,
            event_id: 24995, // <|BGM|>
            nospeech_prob: 0.001,
            speech_event_prob: 0.004,
        };
        assert!(
            Recognizer::accept_decoded_speech(&base, "开饭时间早上9点至下午5点。"),
            "BGM/Applause/event tags must not reject confident speech"
        );

        let mut nospeech_lang = base;
        nospeech_lang.lang_id = 24992;
        assert!(!Recognizer::accept_decoded_speech(&nospeech_lang, "开饭时间"));

        let mut nospeech_prob = base;
        nospeech_prob.nospeech_prob = 0.55;
        assert!(!Recognizer::accept_decoded_speech(&nospeech_prob, "开饭时间"));

        let mut low_prob = base;
        low_prob.mean_token_prob = 0.54;
        assert!(!Recognizer::accept_decoded_speech(&low_prob, "我."));

        let mut high_blank = base;
        high_blank.blank_frames = 90; // 95.7%
        high_blank.mean_token_prob = 0.72;
        assert!(!Recognizer::accept_decoded_speech(&high_blank, "我."));

        let mut punct_only = base;
        punct_only.mean_token_prob = 0.99;
        assert!(!Recognizer::accept_decoded_speech(&punct_only, "。"));
    }
}
