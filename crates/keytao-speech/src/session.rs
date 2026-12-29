use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle, ThreadId};
use std::time::{Duration, Instant};

use crate::audio::{
    FRAME_SAMPLES, MIN_TRANSCRIBE_SAMPLES, NOISE_FLOOR_HOLD_RATIO, NOISE_FLOOR_MAX,
    NOISE_FLOOR_RATIO, SAMPLE_RATE, SPEECH_FRAME_RMS_MIN, calm_open_text, find_quietest_cut,
    is_speech_like_frame_with_ratio, is_tonal_voice_frame, join_segments, rms_level,
};
use crate::engine::{Recognizer, SegmentDecode, is_punctuation_char};
use crate::error::Error;
use crate::language::{LanguageDecision, LanguageDetector};

/// Pre-roll kept before speech onset for live passes only (200 ms).
/// Full contiguous audio remains in `open_pcm` for cuts and finish so no sound is ever lost.
const LIVE_PRE_ROLL_SAMPLES: usize = SAMPLE_RATE / 5; // 3200

/// Minimum new samples in the open buffer before starting another live recognition pass (300 ms).
const LIVE_STEP_SAMPLES: usize = SAMPLE_RATE * 3 / 10; // 4800

/// Pause length after speech that triggers a permanent cut into `fixed` (~660 ms).
const PAUSE_CUT_SAMPLES: usize = SAMPLE_RATE * 66 / 100; // 10_560

/// Maximum open utterance length before forcing a quietest-place cut (15 s).
const MAX_OPEN_SAMPLES: usize = SAMPLE_RATE * 15; // 240_000

/// Lower bound of the quietest-place cut window when open exceeds 15 s (10 s).
const MAX_OPEN_CUT_MIN_SAMPLES: usize = SAMPLE_RATE * 10; // 160_000

/// Uninterrupted sub-floor silence beyond which only the middle is omitted, keeping 0.5 s per side.
const LONG_QUIET_SAMPLES: usize = SAMPLE_RATE * 3; // 48_000
const LONG_QUIET_EDGE_SAMPLES: usize = SAMPLE_RATE / 2; // 8_000

/// Maximum pushed audio interval between status updates even when text has not changed (200 ms).
const UPDATE_CADENCE_SAMPLES: usize = SAMPLE_RATE * 2 / 10; // 3200

/// Consecutive speech-like 20 ms frames required to confirm speech onset after silence.
/// Rejects isolated 20-40 ms keyboard clicks while catching all real syllables (>= 80 ms).
const ONSET_FRAMES: usize = 4; // 80 ms

/// Consecutive speech-like 20 ms frames required to resume after a mid-utterance pause.
const RESUME_FRAMES: usize = 3; // 60 ms

/// Minimum trailing silence before requiring `RESUME_FRAMES` confirmation again.
const PAUSE_CONFIRM_GATE_SAMPLES: usize = FRAME_SAMPLES * 5; // 100 ms

/// Live status snapshot emitted by a streaming [`Session`].
#[derive(Debug, Clone, PartialEq)]
pub struct Update {
    /// Finalized text from completed cuts (never changes once appended).
    pub fixed: String,
    /// Current live hypothesis for the open utterance since the last cut.
    pub open: String,
    /// Normalized RMS level (`0.0..=1.0`) of the latest audio frame.
    pub level: f32,
    /// True once speech has been detected at least once in this session.
    pub heard: bool,
    /// Pushed audio duration (in ms) since the last confirmed speech, or since session start
    /// while `heard` is false. Counted in pushed samples, not wall-clock time.
    pub silence_ms: u32,
}

/// Maximum time `cancel` / `close` waits for a currently running update callback before
/// returning anyway so callers holding a lock also taken by the callback can never hang.
const CANCEL_CALLBACK_WAIT_MAX: Duration = Duration::from_millis(200);

/// Soft capacity cap kept on reusable worker buffers during a session (2 s = 64 KB).
const WORKER_BUF_SHRINK_CAP: usize = SAMPLE_RATE * 2;

struct SharedState {
    incoming: Vec<i16>,
    finishing: bool,
    cancelled: bool,
    closed_for_poll: bool,
    in_callback: bool,
    callback_thread: Option<ThreadId>,
    worker_done: bool,
    latest_update: Option<Update>,
    update_seq: u64,
    final_result: Option<Result<String, Error>>,
    recognizer: Option<Recognizer>,
}

/// Lock-free / short-lock control handle for an active [`Session`], safe to clone across threads
/// and safe to use from inside an update callback.
#[derive(Clone)]
pub(crate) struct SessionControl {
    shared: Arc<(Mutex<SharedState>, Condvar)>,
    cancel_flag: Arc<AtomicBool>,
    live_abort: Arc<AtomicBool>,
    worker_tid: ThreadId,
}

impl SessionControl {
    pub(crate) fn push(&self, samples: &[i16]) {
        if samples.is_empty() || self.cancel_flag.load(Ordering::Acquire) {
            return;
        }
        let (lock, cv) = &*self.shared;
        let mut st = lock.lock().unwrap_or_else(|e| e.into_inner());
        if st.finishing || st.cancelled || st.worker_done {
            return;
        }
        st.incoming.extend_from_slice(samples);
        cv.notify_one();
    }

    /// Cancels the session and waits for a currently executing callback at most 200 ms,
    /// without waiting for a recognition pass and without deadlocking if called from inside
    /// the callback itself or while holding a lock that the callback also acquires.
    /// Returns `true` if no callback is running on another thread when returning, or `false`
    /// if the 200 ms limit elapsed while a callback was still executing.
    pub(crate) fn cancel(&self) -> bool {
        self.cancel_flag.store(true, Ordering::Release);
        self.live_abort.store(true, Ordering::Release);
        let (lock, cv) = &*self.shared;
        let mut st = lock.lock().unwrap_or_else(|e| e.into_inner());
        st.cancelled = true;
        st.closed_for_poll = true;
        st.latest_update = None;
        cv.notify_all();
        let me = thread::current().id();
        let deadline = Instant::now() + CANCEL_CALLBACK_WAIT_MAX;
        while st.in_callback && st.callback_thread != Some(me) {
            let Some(rem) = deadline.checked_duration_since(Instant::now()) else {
                return false;
            };
            let (next_st, wait_res) = cv.wait_timeout(st, rem).unwrap_or_else(|e| e.into_inner());
            st = next_st;
            if wait_res.timed_out() {
                break;
            }
        }
        !st.in_callback || st.callback_thread == Some(me)
    }

    pub(crate) fn is_worker_thread(&self) -> bool {
        thread::current().id() == self.worker_tid
    }

    pub(crate) fn is_cancelled(&self) -> bool {
        self.cancel_flag.load(Ordering::Acquire)
    }
}

/// Cloneable, thread-safe handle to cancel a [`Session`] (including an in-flight `finish()`)
/// from another thread. Waits for a running update callback at most 200 ms, then returns.
/// Calling `cancel()` after the session has already ended does nothing.
#[derive(Clone)]
pub struct CancelHandle(SessionControl);

impl CancelHandle {
    /// Cancels the associated session (stopping active inference within < 100 ms) and waits
    /// for a currently running update callback at most 200 ms, then returns.
    /// Does nothing if the session has already ended.
    pub fn cancel(&self) {
        let _ = self.0.cancel();
    }
}

/// Streaming dictation session running recognition on one dedicated worker thread.
pub struct Session {
    control: SessionControl,
    worker: Option<JoinHandle<()>>,
    last_polled_seq: u64,
    cached_recognizer: Option<Recognizer>,
    cached_final: Option<Result<String, bool>>,
}

/// Recent stationary window for fast adaptation to quiet background noise after speech (240 ms).
const QUIET_FLOOR_WINDOW_FRAMES: usize = 12;

/// Sliding window length for upward noise-floor adaptation to loud steady noise (~0.8 s).
const FLOOR_WINDOW_FRAMES: usize = 40;

/// Minimum frames collected before the sliding window can raise the floor for loud noise (~0.5 s).
const FLOOR_RAISE_MIN_FRAMES: usize = 25;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CutReason {
    Pause,
    MaxOpen,
}

#[derive(Debug, Clone)]
pub(crate) struct CutSegment {
    pub(crate) pcm: Vec<i16>,
    pub(crate) live_start: usize,
    pub(crate) end_sample: u64,
    pub(crate) reason: CutReason,
}

/// Pure-Rust frame-level speech/pause tracker for `heard`, pause counting, and cut placement.
/// Never drops speech audio: segments handed to the model are contiguous (end of one == start
/// of the next), omitting only the middle of > 3 s stretches of sub-floor silence.
pub(crate) struct SpeechTracker {
    frame_buf: Vec<i16>,
    onset_frames: usize,
    noise_floor: f32,
    non_tonal_run: usize,
    rms_ring: [f32; FLOOR_WINDOW_FRAMES],
    rms_ring_pos: usize,
    rms_ring_len: usize,

    pub(crate) open_pcm: Vec<i16>,
    pub(crate) live_start: usize,
    pub(crate) speech_in_open: bool,
    utterance_silence_samples: usize,
    silent_run_samples: usize,
    session_silence_samples: u64,
    total_ingested_samples: u64,
    pub(crate) heard: bool,
    pub(crate) last_level: f32,
    pub(crate) samples_since_emit: usize,
    pub(crate) last_live_len: usize,
}

impl SpeechTracker {
    pub(crate) fn new() -> Self {
        Self {
            frame_buf: Vec::with_capacity(FRAME_SAMPLES),
            onset_frames: 0,
            noise_floor: 0.0015,
            non_tonal_run: 0,
            rms_ring: [0.0; FLOOR_WINDOW_FRAMES],
            rms_ring_pos: 0,
            rms_ring_len: 0,
            open_pcm: Vec::new(),
            live_start: 0,
            speech_in_open: false,
            utterance_silence_samples: 0,
            silent_run_samples: 0,
            session_silence_samples: 0,
            total_ingested_samples: 0,
            heard: false,
            last_level: 0.0,
            samples_since_emit: 0,
            last_live_len: 0,
        }
    }

    pub(crate) fn silence_ms(&self) -> u32 {
        let ms = self.session_silence_samples.saturating_mul(1000) / (SAMPLE_RATE as u64);
        u32::try_from(ms).unwrap_or(u32::MAX)
    }

    pub(crate) fn total_ms(&self) -> u32 {
        let ms = self.total_ingested_samples.saturating_mul(1000) / (SAMPLE_RATE as u64);
        u32::try_from(ms).unwrap_or(u32::MAX)
    }

    pub(crate) fn total_ingested_samples(&self) -> u64 {
        self.total_ingested_samples
    }

    /// True when no speech utterance is open and no onset frames are accumulating,
    /// meaning all prior speech has been cut and the open buffer holds only quiet audio.
    pub(crate) fn is_verified_quiet(&self) -> bool {
        !self.speech_in_open && self.onset_frames == 0
    }

    fn update_noise_floor(&mut self, level: f32, active: bool, tonal: bool) {
        if tonal {
            // Held vowels / vocal tones must not inflate the ambient noise floor.
            self.non_tonal_run = 0;
            return;
        }
        self.non_tonal_run = self.non_tonal_run.saturating_add(1);
        self.rms_ring[self.rms_ring_pos] = level;
        self.rms_ring_pos = (self.rms_ring_pos + 1) % FLOOR_WINDOW_FRAMES;
        if self.rms_ring_len < FLOOR_WINDOW_FRAMES {
            self.rms_ring_len += 1;
        }

        if !active {
            if level < self.noise_floor {
                // Fast release when audio drops to quiet room or silence (~150 ms).
                self.noise_floor = self.noise_floor * 0.80 + level * 0.20;
            } else {
                self.noise_floor = self.noise_floor * 0.94 + level * 0.06;
            }
        }

        // Fast adaptation to quiet steady background noise (e.g. room hiss after speech ends).
        if self.non_tonal_run >= QUIET_FLOOR_WINDOW_FRAMES
            && self.rms_ring_len >= QUIET_FLOOR_WINDOW_FRAMES
        {
            let mut recent = [0.0f32; QUIET_FLOOR_WINDOW_FRAMES];
            for (k, slot) in recent.iter_mut().enumerate() {
                let idx = (self.rms_ring_pos + FLOOR_WINDOW_FRAMES - 1 - k) % FLOOR_WINDOW_FRAMES;
                *slot = self.rms_ring[idx];
            }
            recent.sort_by(|a, b| a.total_cmp(b));
            let p15 = recent[QUIET_FLOOR_WINDOW_FRAMES * 15 / 100];
            let p50 = recent[QUIET_FLOOR_WINDOW_FRAMES / 2];
            let p90 = recent[QUIET_FLOOR_WINDOW_FRAMES * 90 / 100];
            if p50 > self.noise_floor && p15 <= 0.008 && p90 <= p15 * 1.35 {
                self.noise_floor = self.noise_floor * 0.45 + p50 * 0.55;
            }
        }

        // Steady loud non-tonal noise (white noise / fan / 50-60 Hz hum up to RMS 0.06)
        // raises the tracked floor within ~1 s so mid-session noise does not hold dictation open.
        if self.non_tonal_run >= FLOOR_RAISE_MIN_FRAMES
            && self.rms_ring_len >= FLOOR_RAISE_MIN_FRAMES
        {
            let n = self.non_tonal_run.min(self.rms_ring_len);
            let mut tmp = [0.0f32; FLOOR_WINDOW_FRAMES];
            for (k, slot) in tmp[..n].iter_mut().enumerate() {
                let idx = (self.rms_ring_pos + FLOOR_WINDOW_FRAMES - 1 - k) % FLOOR_WINDOW_FRAMES;
                *slot = self.rms_ring[idx];
            }
            tmp[..n].sort_by(|a, b| a.total_cmp(b));
            let p15 = tmp[n * 15 / 100];
            let p50 = tmp[n / 2];
            let p90 = tmp[n * 90 / 100];
            if p50 > self.noise_floor && p90 <= p15 * 1.6 {
                self.noise_floor = self.noise_floor * 0.78 + p50 * 0.22;
            }
        }

        self.noise_floor = self.noise_floor.clamp(0.0001, NOISE_FLOOR_MAX);
    }

    fn compress_long_quiet(&mut self) {
        if self.silent_run_samples <= LONG_QUIET_SAMPLES {
            return;
        }
        let run_start = self.open_pcm.len().saturating_sub(self.silent_run_samples);
        let keep_left = run_start + LONG_QUIET_EDGE_SAMPLES;
        let keep_right = self.open_pcm.len().saturating_sub(LONG_QUIET_EDGE_SAMPLES);
        if keep_right > keep_left {
            let dropped = keep_right - keep_left;
            self.open_pcm.drain(keep_left..keep_right);
            self.silent_run_samples -= dropped;
            self.last_live_len = self.last_live_len.min(self.open_pcm.len());
        }
    }

    #[cfg(test)]
    pub(crate) fn ingest(&mut self, samples: &[i16], cuts_out: &mut Vec<CutSegment>) {
        self.ingest_with_progress(samples, cuts_out, None);
    }

    pub(crate) fn ingest_with_progress(
        &mut self,
        samples: &[i16],
        cuts_out: &mut Vec<CutSegment>,
        mut word_progress: Option<&mut WordProgressTracker>,
    ) {
        let mut idx = 0usize;
        while idx < samples.len() {
            let need = FRAME_SAMPLES - self.frame_buf.len();
            let take = need.min(samples.len() - idx);
            self.frame_buf.extend_from_slice(&samples[idx..idx + take]);
            idx += take;

            if self.frame_buf.len() == FRAME_SAMPLES {
                let mut frame = [0i16; FRAME_SAMPLES];
                frame.copy_from_slice(&self.frame_buf);
                self.frame_buf.clear();
                self.process_frame(&frame, cuts_out, word_progress.as_deref_mut());
            }
        }
    }

    pub(crate) fn flush_partial(&mut self) {
        if self.frame_buf.is_empty() {
            return;
        }
        let partial = std::mem::take(&mut self.frame_buf);
        self.last_level = rms_level(&partial);
        self.samples_since_emit += partial.len();
        self.total_ingested_samples += partial.len() as u64;
        self.open_pcm.extend_from_slice(&partial);
        self.session_silence_samples += partial.len() as u64;
    }

    fn process_frame(
        &mut self,
        frame: &[i16; FRAME_SAMPLES],
        cuts_out: &mut Vec<CutSegment>,
        word_progress: Option<&mut WordProgressTracker>,
    ) {
        let level = rms_level(frame);
        self.last_level = level;
        self.samples_since_emit += FRAME_SAMPLES;
        self.total_ingested_samples += FRAME_SAMPLES as u64;
        self.open_pcm.extend_from_slice(frame);

        let ratio = if self.speech_in_open {
            NOISE_FLOOR_HOLD_RATIO
        } else {
            NOISE_FLOOR_RATIO
        };
        let active = is_speech_like_frame_with_ratio(frame, self.noise_floor, ratio);
        let tonal = active && is_tonal_voice_frame(frame);
        if let Some(wp) = word_progress {
            let voice_tonal =
                level >= SPEECH_FRAME_RMS_MIN && (tonal || (!active && is_tonal_voice_frame(frame)));
            wp.on_frame(self.total_ingested_samples, level, voice_tonal);
        }
        self.update_noise_floor(level, active, tonal);

        if level < SPEECH_FRAME_RMS_MIN {
            self.silent_run_samples += FRAME_SAMPLES;
        } else {
            self.silent_run_samples = 0;
        }

        if !self.speech_in_open {
            if active {
                self.onset_frames += 1;
                self.session_silence_samples += FRAME_SAMPLES as u64;
                if self.onset_frames >= ONSET_FRAMES {
                    self.heard = true;
                    self.speech_in_open = true;
                    self.utterance_silence_samples = 0;
                    self.session_silence_samples = 0;
                    self.onset_frames = 0;
                    // Skip leading silence/room noise in live passes (keeping 200 ms pre-roll)
                    // while retaining contiguous audio in `open_pcm` for final/cut passes.
                    self.live_start = self
                        .open_pcm
                        .len()
                        .saturating_sub(ONSET_FRAMES * FRAME_SAMPLES + LIVE_PRE_ROLL_SAMPLES);
                    self.last_live_len = self.live_start;
                }
            } else {
                self.onset_frames = 0;
                self.session_silence_samples += FRAME_SAMPLES as u64;
                self.compress_long_quiet();
            }
        } else {
            if active {
                if self.utterance_silence_samples < PAUSE_CONFIRM_GATE_SAMPLES {
                    self.utterance_silence_samples = 0;
                    self.session_silence_samples = 0;
                    self.onset_frames = 0;
                } else {
                    self.onset_frames += 1;
                    self.utterance_silence_samples += FRAME_SAMPLES;
                    self.session_silence_samples += FRAME_SAMPLES as u64;
                    if self.onset_frames >= RESUME_FRAMES {
                        self.utterance_silence_samples = 0;
                        self.session_silence_samples = 0;
                        self.onset_frames = 0;
                    }
                }
            } else {
                self.onset_frames = 0;
                self.utterance_silence_samples += FRAME_SAMPLES;
                self.session_silence_samples += FRAME_SAMPLES as u64;
            }

            // 600 ms post-speech pause cut at the quietest place near the cut (contiguous).
            // Never fire a pause cut while active speech frames are arriving (avoids slicing
            // the start of a resumed word during the 3-frame resume confirmation window).
            if !active && self.utterance_silence_samples >= PAUSE_CUT_SAMPLES {
                let pause_start = self
                    .open_pcm
                    .len()
                    .saturating_sub(self.utterance_silence_samples);
                let search_start = (pause_start + SAMPLE_RATE / 5).min(self.open_pcm.len());
                let cut = find_quietest_cut(&self.open_pcm, search_start, self.open_pcm.len())
                    .clamp(pause_start.max(1), self.open_pcm.len());
                let cut_live_start = self.live_start.min(cut);
                let cut_seg = self.open_pcm[..cut].to_vec();
                self.open_pcm.drain(..cut);
                let end_sample = self
                    .total_ingested_samples
                    .saturating_sub(self.open_pcm.len() as u64);
                if self.open_pcm.capacity() > SAMPLE_RATE * 6 {
                    self.open_pcm.shrink_to(SAMPLE_RATE * 4);
                }
                self.speech_in_open = false;
                self.utterance_silence_samples = 0;
                self.onset_frames = 0;
                self.live_start = 0;
                self.last_live_len = 0;
                self.silent_run_samples = self.silent_run_samples.min(self.open_pcm.len());
                if !cut_seg.is_empty() {
                    cuts_out.push(CutSegment {
                        pcm: cut_seg,
                        live_start: cut_live_start,
                        end_sample,
                        reason: CutReason::Pause,
                    });
                }
                return;
            }
        }

        // 15 s maximum open length cut at quietest window in [10 s, 15 s] (contiguous).
        if self.open_pcm.len() >= MAX_OPEN_SAMPLES {
            let cut = find_quietest_cut(
                &self.open_pcm,
                MAX_OPEN_CUT_MIN_SAMPLES,
                MAX_OPEN_SAMPLES,
            )
            .clamp(MAX_OPEN_CUT_MIN_SAMPLES, self.open_pcm.len());
            let cut_live_start = self.live_start.min(cut);
            let cut_seg = self.open_pcm[..cut].to_vec();
            self.open_pcm.drain(..cut);
            let end_sample = self
                .total_ingested_samples
                .saturating_sub(self.open_pcm.len() as u64);
            self.utterance_silence_samples =
                self.utterance_silence_samples.min(self.open_pcm.len());
            self.silent_run_samples = self.silent_run_samples.min(self.open_pcm.len());
            self.live_start = self.live_start.saturating_sub(cut);
            self.last_live_len = 0;
            if !cut_seg.is_empty() {
                cuts_out.push(CutSegment {
                    pcm: cut_seg,
                    live_start: cut_live_start,
                    end_sample,
                    reason: CutReason::MaxOpen,
                });
            }
        }
    }
}

/// Slightly lowers the recognizer worker thread priority below UI / RenderThread
/// without crossing into OS background/efficiency throttles.
/// - Linux/Android: `nice +5` (applies to the calling thread and is inherited by child
///   ggml worker threads; strictly below Android's `THREAD_PRIORITY_BACKGROUND = 10` so
///   the process stays out of the throttled background cgroup).
/// - macOS/iOS: `QOS_CLASS_USER_INITIATED` (below `QOS_CLASS_USER_INTERACTIVE` UI thread
///   while staying on performance cores).
fn lower_compute_thread_priority() {
    #[cfg(any(target_os = "android", target_os = "linux"))]
    unsafe {
        let _ = libc::setpriority(libc::PRIO_PROCESS, 0, 5);
    }
    #[cfg(any(target_os = "macos", target_os = "ios"))]
    unsafe {
        let _ = libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INITIATED, 0);
    }
}

impl Session {
    /// Creates a new streaming session backed by a dedicated worker thread.
    pub fn new(recognizer: Recognizer) -> Self {
        Self::start_internal(recognizer, None)
    }

    /// Creates a new streaming session that invokes `on_update` on the worker thread
    /// whenever text changes or at least every 200 ms of pushed sound.
    pub fn with_callback<F>(recognizer: Recognizer, on_update: F) -> Self
    where
        F: FnMut(Update) + Send + 'static,
    {
        Self::start_internal(recognizer, Some(Box::new(on_update)))
    }

    fn start_internal(
        recognizer: Recognizer,
        callback: Option<Box<dyn FnMut(Update) + Send + 'static>>,
    ) -> Self {
        let shared = Arc::new((
            Mutex::new(SharedState {
                incoming: Vec::new(),
                finishing: false,
                cancelled: false,
                closed_for_poll: false,
                in_callback: false,
                callback_thread: None,
                worker_done: false,
                latest_update: None,
                update_seq: 0,
                final_result: None,
                recognizer: None,
            }),
            Condvar::new(),
        ));
        let cancel_flag = Arc::new(AtomicBool::new(false));
        let live_abort = Arc::new(AtomicBool::new(false));

        let shared_w = Arc::clone(&shared);
        let cancel_w = Arc::clone(&cancel_flag);
        let live_w = Arc::clone(&live_abort);

        let worker = thread::Builder::new()
            .name("keytao-speech-session".into())
            .spawn(move || {
                lower_compute_thread_priority();
                let _exit_guard = WorkerExitGuard {
                    shared: Arc::clone(&shared_w),
                };
                worker_loop(recognizer, shared_w, cancel_w, live_w, callback);
            })
            .expect("failed to spawn keytao-speech worker thread");

        let worker_tid = worker.thread().id();
        let control = SessionControl {
            shared,
            cancel_flag,
            live_abort,
            worker_tid,
        };

        Self {
            control,
            worker: Some(worker),
            last_polled_seq: 0,
            cached_recognizer: None,
            cached_final: None,
        }
    }

    pub(crate) fn control(&self) -> SessionControl {
        self.control.clone()
    }

    /// Returns a cloneable [`CancelHandle`] that can cancel this session (including an in-flight
    /// [`Session::finish`]) from another thread.
    pub fn cancel_handle(&self) -> CancelHandle {
        CancelHandle(self.control.clone())
    }

    /// Pushes 16 kHz mono PCM16 samples from the recording thread.
    /// Cheap and never blocks on inference.
    pub fn push(&self, samples: &[i16]) {
        self.control.push(samples);
    }

    /// Returns the newest [`Update`] if one has arrived since the previous `poll()`.
    /// Returns `None` after `cancel()` or `finish()` has returned.
    pub fn poll(&mut self) -> Option<Update> {
        let (lock, _) = &*self.control.shared;
        let st = lock.lock().unwrap_or_else(|e| e.into_inner());
        if st.cancelled || st.closed_for_poll {
            return None;
        }
        if st.update_seq > self.last_polled_seq {
            self.last_polled_seq = st.update_seq;
            st.latest_update.clone()
        } else {
            None
        }
    }

    /// Signals end-of-audio, finishes recognizing any remaining open utterance within one run,
    /// and returns the complete final text. Calling `finish()` again returns the same text.
    pub fn finish(&mut self) -> Result<String, Error> {
        if let Some(ref cached) = self.cached_final {
            return match cached {
                Ok(text) => Ok(text.clone()),
                Err(true) => Err(Error::Cancelled),
                Err(false) => Ok(String::new()),
            };
        }
        // Abort any stale in-flight live hypothesis pass so the single final pass starts
        // immediately (< 5 ms), guaranteeing `finish` completes within one run.
        self.control.live_abort.store(true, Ordering::Release);
        {
            let (lock, cv) = &*self.control.shared;
            let mut st = lock.lock().unwrap_or_else(|e| e.into_inner());
            st.finishing = true;
            cv.notify_all();
        }
        self.join_worker();
        let (lock, _) = &*self.control.shared;
        let mut st = lock.lock().unwrap_or_else(|e| e.into_inner());
        st.closed_for_poll = true;
        st.latest_update = None;
        if self.cached_recognizer.is_none() {
            self.cached_recognizer = st.recognizer.take();
        }
        match st.final_result.take() {
            Some(Ok(text)) => {
                self.cached_final = Some(Ok(text.clone()));
                Ok(text)
            }
            Some(Err(Error::Cancelled)) => {
                self.cached_final = Some(Err(true));
                Err(Error::Cancelled)
            }
            Some(Err(e)) => Err(e),
            None => {
                self.cached_final = Some(Ok(String::new()));
                Ok(String::new())
            }
        }
    }

    /// Cancels any active computation (stopping within < 100 ms) and stops the session.
    /// Waits for a currently executing callback at most 200 ms, then returns without
    /// waiting for an active recognition pass. A caller holding a lock that its callback
    /// also takes can receive one late update and must compare the session.
    pub fn cancel(&self) {
        let _ = self.control.cancel();
    }

    /// Stops the session (cancelling if not yet finished) and returns the underlying
    /// [`Recognizer`] so callers can reuse it without reloading the model.
    pub fn into_recognizer(mut self) -> Recognizer {
        if self.worker.is_some() {
            let need_cancel = {
                let (lock, _) = &*self.control.shared;
                let st = lock.lock().unwrap_or_else(|e| e.into_inner());
                !st.finishing && !st.worker_done
            };
            if need_cancel {
                self.cancel();
            }
            self.join_worker();
        }
        if let Some(rec) = self.cached_recognizer.take() {
            return rec;
        }
        let (lock, _) = &*self.control.shared;
        let mut st = lock.lock().unwrap_or_else(|e| e.into_inner());
        st.recognizer
            .take()
            .expect("recognizer missing after worker exit")
    }

    fn join_worker(&mut self) {
        if let Some(handle) = self.worker.take()
            && handle.thread().id() != thread::current().id()
        {
            let _ = handle.join();
        }
    }

    fn cancel_and_close_bounded(&mut self) {
        let Some(handle) = self.worker.take() else {
            return;
        };
        let cb_done = self.control.cancel();
        if !cb_done || handle.thread().id() == thread::current().id() {
            // Detach: callback is still blocked (likely on a lock held by this caller)
            // or we are dropping from inside the worker thread itself.
            return;
        }
        // Wait at most 200 ms for the worker to exit so normal closes reclaim resources
        // synchronously while never hanging unconditionally.
        let (lock, cv) = &*self.control.shared;
        let mut st = lock.lock().unwrap_or_else(|e| e.into_inner());
        let deadline = Instant::now() + CANCEL_CALLBACK_WAIT_MAX;
        while !st.worker_done {
            let Some(rem) = deadline.checked_duration_since(Instant::now()) else {
                return;
            };
            let (next_st, wait_res) = cv.wait_timeout(st, rem).unwrap_or_else(|e| e.into_inner());
            st = next_st;
            if wait_res.timed_out() {
                break;
            }
        }
        let done = st.worker_done;
        drop(st);
        if done {
            let _ = handle.join();
        }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        if self.worker.is_some() {
            self.cancel_and_close_bounded();
        }
    }
}

struct WorkerExitGuard {
    shared: Arc<(Mutex<SharedState>, Condvar)>,
}

impl Drop for WorkerExitGuard {
    fn drop(&mut self) {
        let (lock, cv) = &*self.shared;
        let mut st = lock.lock().unwrap_or_else(|e| e.into_inner());
        st.incoming = Vec::new();
        st.worker_done = true;
        cv.notify_all();
    }
}

struct CallbackGuard<'a> {
    shared: &'a (Mutex<SharedState>, Condvar),
}

impl Drop for CallbackGuard<'_> {
    fn drop(&mut self) {
        let (lock, cv) = self.shared;
        let mut st = lock.lock().unwrap_or_else(|e| e.into_inner());
        st.in_callback = false;
        st.callback_thread = None;
        cv.notify_all();
    }
}

fn emit_update(
    shared: &(Mutex<SharedState>, Condvar),
    cancel_flag: &AtomicBool,
    callback: &mut Option<Box<dyn FnMut(Update) + Send + 'static>>,
    update: Update,
) -> bool {
    let has_cb = callback.is_some();
    {
        let (lock, _) = shared;
        let mut st = lock.lock().unwrap_or_else(|e| e.into_inner());
        if st.cancelled || cancel_flag.load(Ordering::Acquire) {
            return false;
        }
        st.latest_update = Some(update.clone());
        st.update_seq = st.update_seq.wrapping_add(1);
        if has_cb {
            st.in_callback = true;
            st.callback_thread = Some(thread::current().id());
        }
    }
    if let Some(cb) = callback.as_mut() {
        let _guard = CallbackGuard { shared };
        cb(update);
    }
    true
}

struct RepeatGuard {
    last_sparse_key: Option<String>,
}

impl RepeatGuard {
    fn new() -> Self {
        Self {
            last_sparse_key: None,
        }
    }

    /// Applies a finalized segment to `fixed` and `confirmed_heard`.
    /// `fixed` only ever grows: if a doubtful single short word from a long sparse piece
    /// repeats identically, omit the repetition and keep the first.
    fn apply(&mut self, seg: SegmentDecode, fixed: &mut String, confirmed_heard: &mut bool) {
        if seg.text.is_empty() {
            return;
        }
        if let Some(key) = seg.sparse_single_word {
            if self.last_sparse_key.as_deref() == Some(key.as_str()) {
                return;
            }
            self.last_sparse_key = Some(key);
        } else {
            self.last_sparse_key = None;
        }
        *confirmed_heard = true;
        *fixed = join_segments(fixed, &seg.text);
    }
}

/// Minimum character drop for a true-prefix `open` shrink to wait one update before displaying.
const OPEN_PREFIX_SHRINK_MIN_CHARS: usize = 6;

fn apply_open_hypothesis(open_text: &mut String, pending_shrink: &mut bool, calm: String) {
    if calm.is_empty() {
        return;
    }
    let is_prefix_drop = !open_text.is_empty()
        && open_text.starts_with(&calm)
        && open_text.chars().count().saturating_sub(calm.chars().count())
            >= OPEN_PREFIX_SHRINK_MIN_CHARS;
    if is_prefix_drop && !*pending_shrink {
        *pending_shrink = true;
    } else {
        *open_text = calm;
        *pending_shrink = false;
    }
}

/// Normalizes `text` to lowercase content characters (stripping whitespace and punctuation).
pub(crate) fn normalize_content_chars(text: &str) -> Vec<char> {
    text.chars()
        .filter(|&c| !c.is_whitespace() && !is_punctuation_char(c))
        .flat_map(char::to_lowercase)
        .collect()
}

/// Maximum distinct non-subsumed `open` hypotheses remembered per utterance to block
/// multi-state flicker oscillation without unbounded growth.
const MAX_SEEN_OPEN_BRANCHES: usize = 16;

/// Bounded per-frame voice history (20 s at 20 ms/frame) covering a full 15 s MaxOpen pass
/// plus lookback for learning the speaker's level from passes that brought new words.
const VOICE_FRAME_HISTORY_MAX: usize = 1000;

/// Minimum tonal frames (60 ms) required in a new-word pass slice to learn/update speaker level.
const SPEAKER_LEVEL_MIN_FRAMES: usize = 3;

/// Lookback window (1.2 s) within the current pass when the newest slice has < 3 tonal frames.
const SPEAKER_LEVEL_LOOKBACK_SAMPLES: u64 = (SAMPLE_RATE as u64) * 12 / 10;

/// Slow log-domain EMA factor per new-word pass so learned speaker level follows ±10 dB / AGC
/// changes over ~2 s while resisting single-syllable outliers.
const SPEAKER_LEVEL_EMA_ALPHA: f32 = 0.25;

/// Minimum RMS relative to learned p75 speaker level (-13.15 dB) for tonal frames to hold:
/// keeps a -10 dB softer voice holding while rejecting room noise/music >= 12 dB below voice RMS.
const VOICE_HOLD_LEVEL_RATIO: f32 = 0.22;

/// Sliding window (4 frames = 80 ms) and count (3 frames = 60 ms) for voice-hold confirmation:
/// catches short digits/letters/resumed syllables at once while rejecting clicks, taps, and breath.
const VOICE_HOLD_WINDOW_FRAMES: usize = 4;
const VOICE_HOLD_MIN_FRAMES: usize = 3;

/// Allowance (300 ms) for soft/unvoiced word endings after the last tonal frame so 1.5 s pauses
/// stay <= 1800 ms while quiet/room endings still reach 2000 ms within 2.0..=3.2 s.
const VOICE_END_ALLOWANCE_SAMPLES: u64 = (SAMPLE_RATE as u64) * 3 / 10;

/// Decoded audio without any new word (8.0 s) after which way-out reports 2000 ms despite holds:
/// >= 1.5 s above the longest measured real-speech stretch without a new word (6.4 s review / 5.0 s table).
const WAY_OUT_DECODED_SAMPLES: u64 = (SAMPLE_RATE as u64) * 8;
const WAY_OUT_SILENCE_MS: u32 = 2000;

#[derive(Debug, Clone, Copy)]
struct VoiceFrame {
    end_sample: u64,
    rms: f32,
    tonal: bool,
}

fn is_qualifying_hold_frame(frame: VoiceFrame, speaker_level: f32) -> bool {
    let min_rms = SPEECH_FRAME_RMS_MIN.max(speaker_level * VOICE_HOLD_LEVEL_RATIO);
    frame.tonal && frame.rms >= min_rms
}

/// Tracks decoded audio reach, the pushed-sample position of the last genuine new word, and
/// per-frame voice holds at the speaker's learned level so `silence_ms` detects post-speech
/// pauses in noisy rooms without cutting off mid-sentence pauses, drawn-out vowels, digits, or
/// language switches, while still ending on persistent non-speech via the decoded way-out.
pub(crate) struct WordProgressTracker {
    fixed_chars: usize,
    open_peak_chars: usize,
    open_min_new_chars: usize,
    max_total_chars: usize,
    prev_open: Vec<char>,
    seen_open: Vec<Vec<char>>,
    decoded_reached_samples: u64,
    last_new_word_samples: Option<u64>,
    frame_history: VecDeque<VoiceFrame>,
    speaker_level: Option<f32>,
    last_level_learn_sample: u64,
    last_hold_samples: Option<u64>,
}

impl WordProgressTracker {
    pub(crate) fn new() -> Self {
        Self {
            fixed_chars: 0,
            open_peak_chars: 0,
            open_min_new_chars: 0,
            max_total_chars: 0,
            prev_open: Vec::new(),
            seen_open: Vec::new(),
            decoded_reached_samples: 0,
            last_new_word_samples: None,
            frame_history: VecDeque::with_capacity(VOICE_FRAME_HISTORY_MAX),
            speaker_level: None,
            last_level_learn_sample: 0,
            last_hold_samples: None,
        }
    }

    pub(crate) fn silence_ms(&self) -> u32 {
        let Some(last_word) = self.last_new_word_samples else {
            return 0;
        };
        let held_until = last_word.max(self.last_hold_samples.unwrap_or(0));
        let held_gap = self
            .decoded_reached_samples
            .saturating_sub(held_until)
            .saturating_sub(VOICE_END_ALLOWANCE_SAMPLES);
        let held_ms = u32::try_from(held_gap.saturating_mul(1000) / (SAMPLE_RATE as u64))
            .unwrap_or(u32::MAX);
        let way_out_ms = if self.decoded_reached_samples.saturating_sub(last_word)
            >= WAY_OUT_DECODED_SAMPLES
        {
            WAY_OUT_SILENCE_MS
        } else {
            0
        };
        held_ms.max(way_out_ms)
    }

    /// Observes one 20 ms frame at pushed-sample position `end_sample`. Once the speaker's level
    /// has been learned from recognized speech, immediately records a hold when a short run of
    /// tonal voice frames arrives at the speaker's level.
    pub(crate) fn on_frame(&mut self, end_sample: u64, rms: f32, tonal: bool) {
        if self.frame_history.len() >= VOICE_FRAME_HISTORY_MAX {
            self.frame_history.pop_front();
        }
        let frame = VoiceFrame {
            end_sample,
            rms,
            tonal,
        };
        self.frame_history.push_back(frame);

        let Some(speaker_level) = self.speaker_level else {
            return;
        };
        if !is_qualifying_hold_frame(frame, speaker_level) {
            return;
        }
        let hits = self
            .frame_history
            .iter()
            .rev()
            .take(VOICE_HOLD_WINDOW_FRAMES)
            .filter(|&&f| is_qualifying_hold_frame(f, speaker_level))
            .count();
        if hits >= VOICE_HOLD_MIN_FRAMES {
            self.last_hold_samples =
                Some(self.last_hold_samples.map_or(end_sample, |p| p.max(end_sample)));
        }
    }

    fn learn_speaker_level(&mut self, pass_start_sample: u64, end_sample: u64) {
        let collect_tonal = |from_sample: u64| -> Vec<f32> {
            self.frame_history
                .iter()
                .filter(|f| {
                    f.tonal
                        && f.rms >= SPEECH_FRAME_RMS_MIN
                        && f.end_sample > from_sample
                        && f.end_sample <= end_sample
                })
                .map(|f| f.rms)
                .collect()
        };

        let fresh_from = pass_start_sample.max(self.last_level_learn_sample);
        let mut vals = collect_tonal(fresh_from);
        if vals.len() < SPEAKER_LEVEL_MIN_FRAMES {
            let lookback_from =
                pass_start_sample.max(end_sample.saturating_sub(SPEAKER_LEVEL_LOOKBACK_SAMPLES));
            vals = collect_tonal(lookback_from);
        }
        if vals.len() < SPEAKER_LEVEL_MIN_FRAMES {
            return;
        }

        vals.sort_by(|a, b| a.total_cmp(b));
        // Upper quantile (p75): tracks voiced syllable level while rejecting single plosive peaks
        // and soft consonant valleys.
        let p75 = vals[vals.len() * 3 / 4];
        let was_none = self.speaker_level.is_none();
        let next_level = match self.speaker_level {
            None => p75,
            Some(prev) => {
                (prev.ln() * (1.0 - SPEAKER_LEVEL_EMA_ALPHA)
                    + p75.ln() * SPEAKER_LEVEL_EMA_ALPHA)
                    .exp()
            }
        };
        self.speaker_level = Some(next_level);
        self.last_level_learn_sample = self.last_level_learn_sample.max(end_sample);

        // If speaker_level was just initialized (e.g. on a cut pass), scan any frames already
        // buffered after `end_sample` so resumed speech is held immediately.
        if was_none {
            let len = self.frame_history.len();
            for i in 0..len {
                let f = self.frame_history[i];
                if f.end_sample <= end_sample || !is_qualifying_hold_frame(f, next_level) {
                    continue;
                }
                let start = i.saturating_sub(VOICE_HOLD_WINDOW_FRAMES - 1);
                let hits = (start..=i)
                    .filter(|&j| is_qualifying_hold_frame(self.frame_history[j], next_level))
                    .count();
                if hits >= VOICE_HOLD_MIN_FRAMES {
                    self.last_hold_samples = Some(
                        self.last_hold_samples
                            .map_or(f.end_sample, |p| p.max(f.end_sample)),
                    );
                }
            }
        }
    }

    /// Advances verified reach over quiet sub-floor frames when no open speech or pending cut
    /// awaits decoding.
    pub(crate) fn note_verified_quiet(&mut self, total_ingested_samples: u64) {
        if self.last_new_word_samples.is_some() {
            self.decoded_reached_samples =
                self.decoded_reached_samples.max(total_ingested_samples);
        }
    }

    fn record_seen_open(&mut self, open: Vec<char>) {
        if open.is_empty() {
            return;
        }
        if self.seen_open.iter().any(|s| s.starts_with(&open)) {
            return;
        }
        self.seen_open.retain(|s| !open.starts_with(s));
        if self.seen_open.len() >= MAX_SEEN_OPEN_BRANCHES {
            self.seen_open.remove(0);
        }
        self.seen_open.push(open);
    }

    /// Records a completed live pass covering `[pass_start_sample, end_sample]`.
    /// Returns `true` if a new word appeared.
    pub(crate) fn on_live_pass(
        &mut self,
        pass_start_sample: u64,
        end_sample: u64,
        open_text: &str,
        was_confirmed_heard: bool,
        now_confirmed_heard: bool,
        is_sparse_single_word: bool,
    ) -> bool {
        self.decoded_reached_samples = self.decoded_reached_samples.max(end_sample);
        if !now_confirmed_heard {
            return false;
        }
        let curr_open = normalize_content_chars(open_text);
        let open_chars = curr_open.len();
        let total_chars = self.fixed_chars + open_chars;

        if !was_confirmed_heard {
            self.last_new_word_samples = Some(end_sample);
            self.open_peak_chars = open_chars;
            self.open_min_new_chars = 0;
            self.max_total_chars = self.max_total_chars.max(total_chars);
            self.prev_open = curr_open.clone();
            self.record_seen_open(curr_open);
            self.learn_speaker_level(pass_start_sample, end_sample);
            return true;
        }

        if is_sparse_single_word {
            // Doubtful single short word out of >= 5 s sparse noise/music must not hold
            // dictation open once real speech has already been confirmed.
            self.open_peak_chars = self.open_peak_chars.max(open_chars);
            self.prev_open = curr_open.clone();
            self.record_seen_open(curr_open);
            return false;
        }

        // A genuine new word is either:
        // - total content chars larger than ever in this session,
        // - open content chars larger than ever in this utterance, or
        // - open grew beyond the previous pass with words not already seen as a prefix of any
        //   earlier hypothesis in this utterance (handles language-flip shrink + new speech
        //   while blocking shrink-recover and two-state flicker oscillation).
        let already_seen = self.seen_open.iter().any(|s| s.starts_with(&curr_open));
        let grew_new_branch = open_chars > self.prev_open.len()
            && open_chars > self.open_min_new_chars
            && !already_seen;
        let is_new = total_chars > self.max_total_chars
            || open_chars > self.open_peak_chars
            || grew_new_branch;

        self.open_peak_chars = self.open_peak_chars.max(open_chars);
        self.max_total_chars = self.max_total_chars.max(total_chars);
        if is_new {
            self.last_new_word_samples = Some(end_sample);
            self.learn_speaker_level(pass_start_sample, end_sample);
        }
        // After the first post-cut live pass has established the actual decoded baseline of the
        // residual `open_pcm`, any genuinely new unseen words growing past `prev_open` count.
        self.open_min_new_chars = 0;
        self.prev_open = curr_open.clone();
        self.record_seen_open(curr_open);
        is_new
    }

    /// Records a completed cut pass (`open -> fixed`) covering `pass_span` (`start..end`).
    /// Returns `true` if the finalized segment introduced genuinely new words beyond prior `open`.
    pub(crate) fn on_cut_pass(
        &mut self,
        pass_span: std::ops::Range<u64>,
        reason: CutReason,
        fixed_text: &str,
        was_confirmed_heard: bool,
        now_confirmed_heard: bool,
        is_sparse_single_word: bool,
    ) -> bool {
        let pass_start_sample = pass_span.start;
        let end_sample = pass_span.end;
        self.decoded_reached_samples = self.decoded_reached_samples.max(end_sample);
        let prev_total_peak = self.fixed_chars + self.open_peak_chars;
        let prev_total_curr = self.fixed_chars + self.prev_open.len();
        let new_fixed_chars = normalize_content_chars(fixed_text).len();
        self.fixed_chars = new_fixed_chars;
        self.prev_open.clear();
        self.seen_open.clear();
        match reason {
            CutReason::Pause => {
                self.open_peak_chars = 0;
                self.open_min_new_chars = 0;
            }
            CutReason::MaxOpen => {
                let residual = prev_total_curr.saturating_sub(new_fixed_chars);
                self.open_peak_chars = residual;
                self.open_min_new_chars = residual;
            }
        }

        if !now_confirmed_heard {
            return false;
        }

        if !was_confirmed_heard {
            self.last_new_word_samples = Some(end_sample);
            self.max_total_chars = self.max_total_chars.max(new_fixed_chars);
            self.learn_speaker_level(pass_start_sample, end_sample);
            return true;
        }

        if is_sparse_single_word {
            self.max_total_chars = self.max_total_chars.max(new_fixed_chars);
            return false;
        }

        let is_new = new_fixed_chars > prev_total_peak || new_fixed_chars > self.max_total_chars;
        self.max_total_chars = self.max_total_chars.max(new_fixed_chars);
        if is_new {
            self.last_new_word_samples = Some(end_sample);
            self.learn_speaker_level(pass_start_sample, end_sample);
        }
        is_new
    }

    /// Resynchronizes text-length baselines after a language takeover without treating the
    /// re-decoded text as a new word or altering `silence_ms`, `last_new_word_samples`, or holds.
    pub(crate) fn on_takeover(&mut self, new_fixed: &str, new_open: &str) {
        let new_fixed_chars = normalize_content_chars(new_fixed).len();
        let curr_open = normalize_content_chars(new_open);
        let open_chars = curr_open.len();
        self.fixed_chars = new_fixed_chars;
        self.open_peak_chars = open_chars;
        self.open_min_new_chars = 0;
        self.max_total_chars = new_fixed_chars + open_chars;
        self.prev_open = curr_open.clone();
        self.seen_open.clear();
        self.record_seen_open(curr_open);
    }
}

struct WorkerTextState<'a> {
    fixed: &'a mut String,
    open_text: &'a mut String,
    pending_open_shrink: &'a mut bool,
    confirmed_heard: &'a mut bool,
    repeat_guard: &'a mut RepeatGuard,
    word_progress: &'a mut WordProgressTracker,
    tracker: &'a mut SpeechTracker,
    shared: &'a (Mutex<SharedState>, Condvar),
    callback: &'a mut Option<Box<dyn FnMut(Update) + Send + 'static>>,
}

fn reported_silence_ms(
    confirmed_heard: bool,
    tracker: &SpeechTracker,
    word_progress: &WordProgressTracker,
) -> u32 {
    if confirmed_heard {
        tracker.silence_ms().max(word_progress.silence_ms())
    } else {
        tracker.total_ms()
    }
}

fn decode_cut_or_tail(
    recognizer: &mut Recognizer,
    pcm: &[i16],
    live_start: usize,
    had_open_text: bool,
    cancel_flag: &AtomicBool,
) -> Result<SegmentDecode, Error> {
    let mut seg = recognizer.transcribe_segment(pcm, cancel_flag)?;
    // If full-piece decode returned empty despite leading quiet/noise before confirmed onset
    // (especially when the live pass on `&pcm[live_start..]` already showed words to the user),
    // decode from `live_start` so live text and final text agree and short answers are not lost.
    if seg.text.is_empty()
        && live_start > 0
        && (had_open_text || live_start >= SAMPLE_RATE)
        && pcm.len().saturating_sub(live_start) >= MIN_TRANSCRIBE_SAMPLES
    {
        seg = recognizer.transcribe_segment(&pcm[live_start..], cancel_flag)?;
    }
    Ok(seg)
}

/// Most replay audio retained while a language takeover is still possible (60 s). Once a cut no
/// longer fits, the language stays as it is: a replay of only a part would lose words.
const MAX_REPLAY_SAMPLES: usize = SAMPLE_RATE * 60;

struct ReplayBuffer {
    cuts: Vec<CutSegment>,
    total_samples: usize,
}

impl ReplayBuffer {
    fn new() -> Self {
        Self {
            cuts: Vec::new(),
            total_samples: 0,
        }
    }

    fn has_room_for(&self, cut: &CutSegment) -> bool {
        self.total_samples.saturating_add(cut.pcm.len()) <= MAX_REPLAY_SAMPLES
    }

    fn push(&mut self, cut: CutSegment) {
        self.total_samples += cut.pcm.len();
        self.cuts.push(cut);
    }

    fn clear_and_free(&mut self) {
        if !self.cuts.is_empty() || self.cuts.capacity() > 0 {
            self.cuts = Vec::new();
            self.total_samples = 0;
        }
    }

    fn is_empty(&self) -> bool {
        self.cuts.is_empty()
    }
}

fn process_cuts(
    recognizer: &mut Recognizer,
    cuts: &mut Vec<CutSegment>,
    cancel_flag: &AtomicBool,
    ws: &mut WorkerTextState<'_>,
    lang_det: &mut LanguageDetector,
    replay: &mut ReplayBuffer,
) -> Result<(), Error> {
    let total_cuts = cuts.len();
    let tail_verified_quiet = ws.tracker.is_verified_quiet();
    let total_ingested = ws.tracker.total_ingested_samples();
    for (idx, cut_seg) in cuts.drain(..).enumerate() {
        if cancel_flag.load(Ordering::Acquire) {
            return Err(Error::Cancelled);
        }
        let had_open = !ws.open_text.is_empty();
        let seg = decode_cut_or_tail(
            recognizer,
            &cut_seg.pcm,
            cut_seg.live_start,
            had_open,
            cancel_flag,
        )?;
        let had_text = !seg.text.is_empty();
        let was_heard = *ws.confirmed_heard;
        let is_sparse = seg.sparse_single_word.is_some();
        ws.repeat_guard
            .apply(seg, ws.fixed, ws.confirmed_heard);
        ws.open_text.clear();
        *ws.pending_open_shrink = false;
        let pass_start_sample = cut_seg
            .end_sample
            .saturating_sub(cut_seg.pcm.len().saturating_sub(cut_seg.live_start) as u64);
        ws.word_progress.on_cut_pass(
            pass_start_sample..cut_seg.end_sample,
            cut_seg.reason,
            ws.fixed,
            was_heard,
            *ws.confirmed_heard,
            is_sparse,
        );
        if lang_det.can_takeover() && (lang_det.take_heard_speech_in_cut() || had_text) {
            if replay.has_room_for(&cut_seg) {
                replay.push(cut_seg);
            } else {
                lang_det.stop_tracking();
            }
        }
        if idx + 1 == total_cuts && tail_verified_quiet {
            ws.word_progress.note_verified_quiet(total_ingested);
        }
        ws.tracker.samples_since_emit = 0;
        if !emit_update(
            ws.shared,
            cancel_flag,
            ws.callback,
            Update {
                fixed: ws.fixed.clone(),
                open: String::new(),
                level: ws.tracker.last_level,
                heard: *ws.confirmed_heard,
                silence_ms: reported_silence_ms(*ws.confirmed_heard, ws.tracker, ws.word_progress),
            },
        ) {
            return Err(Error::Cancelled);
        }
    }
    Ok(())
}

/// Re-recognizes all retained cuts (and, when `!is_final`, the current open utterance) in the
/// newly active language after a takeover. Replaces `fixed` and `open_text` without moving
/// `silence_ms` or `confirmed_heard`.
fn replay_for_takeover(
    recognizer: &mut Recognizer,
    replay: &ReplayBuffer,
    is_final: bool,
    abort_flag: &AtomicBool,
    cancel_flag: &AtomicBool,
    ws: &mut WorkerTextState<'_>,
) -> Result<(), Error> {
    let mut new_fixed = String::new();
    for seg in &replay.cuts {
        if abort_flag.load(Ordering::Acquire) || cancel_flag.load(Ordering::Acquire) {
            return Err(Error::Cancelled);
        }
        let decoded = decode_cut_or_tail(
            recognizer,
            &seg.pcm,
            seg.live_start,
            false,
            abort_flag,
        )?;
        if !decoded.text.is_empty() {
            new_fixed = join_segments(&new_fixed, &decoded.text);
        }
    }

    let mut new_open = String::new();
    if !is_final && ws.tracker.speech_in_open && !ws.tracker.open_pcm.is_empty() {
        let run_len = ws.tracker.open_pcm.len();
        let live_start = ws.tracker.live_start.min(run_len);
        let live_slice = &ws.tracker.open_pcm[live_start..];
        let decoded = recognizer.transcribe_segment(live_slice, abort_flag)?;
        new_open = calm_open_text(&decoded.text);
        ws.tracker.last_live_len = run_len;
    }

    *ws.fixed = new_fixed;
    *ws.open_text = new_open;
    *ws.pending_open_shrink = false;
    *ws.repeat_guard = RepeatGuard::new();
    // Contract §4: a takeover is not a new word; never move `silence_ms` or `heard`.
    ws.word_progress.on_takeover(ws.fixed, ws.open_text);

    if !is_final {
        ws.tracker.samples_since_emit = 0;
        if !emit_update(
            ws.shared,
            cancel_flag,
            ws.callback,
            Update {
                fixed: ws.fixed.clone(),
                open: ws.open_text.clone(),
                level: ws.tracker.last_level,
                heard: *ws.confirmed_heard,
                silence_ms: reported_silence_ms(*ws.confirmed_heard, ws.tracker, ws.word_progress),
            },
        ) {
            return Err(Error::Cancelled);
        }
    }
    Ok(())
}

fn worker_loop(
    mut recognizer: Recognizer,
    shared: Arc<(Mutex<SharedState>, Condvar)>,
    cancel_flag: Arc<AtomicBool>,
    live_abort: Arc<AtomicBool>,
    mut callback: Option<Box<dyn FnMut(Update) + Send + 'static>>,
) {
    let mut tracker = SpeechTracker::new();
    let mut fixed = String::new();
    let mut open_text = String::new();
    let mut pending_open_shrink = false;
    let mut confirmed_heard = false;
    let mut repeat_guard = RepeatGuard::new();
    let mut word_progress = WordProgressTracker::new();
    let mut pending_cuts: Vec<CutSegment> = Vec::new();
    let mut local_in: Vec<i16> = Vec::new();
    let mut lang_det = LanguageDetector::new(&mut recognizer);
    let mut replay = ReplayBuffer::new();
    let mut needs_replay = false;

    let final_res: Result<String, Error> = loop {
        let (finishing, cancelled) = {
            let (lock, cv) = &*shared;
            let mut st = lock.lock().unwrap_or_else(|e| e.into_inner());
            while st.incoming.is_empty() && !st.finishing && !st.cancelled {
                st = cv.wait(st).unwrap_or_else(|e| e.into_inner());
            }
            if st.cancelled {
                (st.finishing, true)
            } else {
                std::mem::swap(&mut local_in, &mut st.incoming);
                (st.finishing, false)
            }
        };

        if cancelled || cancel_flag.load(Ordering::Acquire) {
            break Err(Error::Cancelled);
        }

        let mut ran_cuts = false;

        // Ingest incoming audio in slices of <= 200 ms so periodic status updates
        // (`heard`, `silence_ms`, `level`) are emitted at least every 200 ms of pushed sound
        // even when chunks arrive faster than real time.
        let mut had_err: Option<Error> = None;
        let mut offset = 0usize;
        while offset < local_in.len() {
            if cancel_flag.load(Ordering::Acquire) {
                had_err = Some(Error::Cancelled);
                break;
            }
            let step = (local_in.len() - offset).min(UPDATE_CADENCE_SAMPLES);
            let slice = &local_in[offset..offset + step];
            tracker.ingest_with_progress(
                slice,
                &mut pending_cuts,
                Some(&mut word_progress),
            );
            offset += step;

            match lang_det.check(slice, false, &mut recognizer, &cancel_flag) {
                Ok(LanguageDecision::TakeOver) => {
                    if !replay.is_empty() || !fixed.is_empty() || !open_text.is_empty() {
                        needs_replay = true;
                    }
                }
                Ok(LanguageDecision::Stay) => {}
                Err(e) => {
                    had_err = Some(e);
                    break;
                }
            }
            if !lang_det.can_takeover() && !needs_replay {
                replay.clear_and_free();
            }

            if !pending_cuts.is_empty() {
                ran_cuts = true;
                if needs_replay {
                    for cut_seg in pending_cuts.drain(..) {
                        replay.push(cut_seg);
                    }
                } else {
                    let mut ws = WorkerTextState {
                        fixed: &mut fixed,
                        open_text: &mut open_text,
                        pending_open_shrink: &mut pending_open_shrink,
                        confirmed_heard: &mut confirmed_heard,
                        repeat_guard: &mut repeat_guard,
                        word_progress: &mut word_progress,
                        tracker: &mut tracker,
                        shared: &shared,
                        callback: &mut callback,
                    };
                    if let Err(e) = process_cuts(
                        &mut recognizer,
                        &mut pending_cuts,
                        &cancel_flag,
                        &mut ws,
                        &mut lang_det,
                        &mut replay,
                    ) {
                        had_err = Some(e);
                        break;
                    }
                }
            } else {
                if tracker.is_verified_quiet() {
                    word_progress.note_verified_quiet(tracker.total_ingested_samples());
                }
                if tracker.samples_since_emit >= UPDATE_CADENCE_SAMPLES && offset < local_in.len() {
                    tracker.samples_since_emit = 0;
                    if !emit_update(
                        &shared,
                        &cancel_flag,
                        &mut callback,
                        Update {
                            fixed: fixed.clone(),
                            open: open_text.clone(),
                            level: tracker.last_level,
                            heard: confirmed_heard,
                            silence_ms: reported_silence_ms(
                                confirmed_heard,
                                &tracker,
                                &word_progress,
                            ),
                        },
                    ) {
                        had_err = Some(Error::Cancelled);
                        break;
                    }
                }
            }

            if needs_replay && !finishing && !live_abort.load(Ordering::Acquire) {
                let mut ws = WorkerTextState {
                    fixed: &mut fixed,
                    open_text: &mut open_text,
                    pending_open_shrink: &mut pending_open_shrink,
                    confirmed_heard: &mut confirmed_heard,
                    repeat_guard: &mut repeat_guard,
                    word_progress: &mut word_progress,
                    tracker: &mut tracker,
                    shared: &shared,
                    callback: &mut callback,
                };
                match replay_for_takeover(
                    &mut recognizer,
                    &replay,
                    false,
                    &live_abort,
                    &cancel_flag,
                    &mut ws,
                ) {
                    Ok(()) => {
                        needs_replay = false;
                        if !lang_det.can_takeover() {
                            replay.clear_and_free();
                        }
                    }
                    Err(Error::Cancelled) if !cancel_flag.load(Ordering::Acquire) => {
                        // `finish()` interrupted the live takeover replay; keep `needs_replay`
                        // true so the `finishing` pass replays everything cleanly.
                    }
                    Err(e) => {
                        had_err = Some(e);
                        break;
                    }
                }
            }
        }
        local_in.clear();
        if local_in.capacity() > WORKER_BUF_SHRINK_CAP {
            local_in.shrink_to(WORKER_BUF_SHRINK_CAP);
        }
        if let Some(e) = had_err {
            break Err(e);
        }

        if finishing {
            // Drain any remaining samples that arrived during cut processing.
            {
                let (lock, _) = &*shared;
                let mut st = lock.lock().unwrap_or_else(|e| e.into_inner());
                if st.cancelled || cancel_flag.load(Ordering::Acquire) {
                    break Err(Error::Cancelled);
                }
                std::mem::swap(&mut local_in, &mut st.incoming);
            }
            if !local_in.is_empty() {
                tracker.ingest_with_progress(
                    &local_in,
                    &mut pending_cuts,
                    Some(&mut word_progress),
                );
                match lang_det.check(&local_in, false, &mut recognizer, &cancel_flag) {
                    Ok(LanguageDecision::TakeOver) => {
                        if !replay.is_empty()
                            || !fixed.is_empty()
                            || !open_text.is_empty()
                            || !pending_cuts.is_empty()
                        {
                            needs_replay = true;
                        }
                    }
                    Ok(LanguageDecision::Stay) => {}
                    Err(e) => break Err(e),
                }
                local_in.clear();
            }
            tracker.flush_partial();

            match lang_det.check(&[], true, &mut recognizer, &cancel_flag) {
                Ok(LanguageDecision::TakeOver) => {
                    needs_replay = true;
                }
                Ok(LanguageDecision::Stay) => {}
                Err(e) => break Err(e),
            }

            if needs_replay {
                for cut_seg in pending_cuts.drain(..) {
                    replay.push(cut_seg);
                }
                if !tracker.open_pcm.is_empty() {
                    let tail_live_start = tracker.live_start.min(tracker.open_pcm.len());
                    let tail_end = tracker.total_ingested_samples();
                    let tail_pcm = std::mem::take(&mut tracker.open_pcm);
                    tracker.live_start = 0;
                    replay.push(CutSegment {
                        pcm: tail_pcm,
                        live_start: tail_live_start,
                        end_sample: tail_end,
                        reason: CutReason::Pause,
                    });
                }
                open_text.clear();
                let mut ws = WorkerTextState {
                    fixed: &mut fixed,
                    open_text: &mut open_text,
                    pending_open_shrink: &mut pending_open_shrink,
                    confirmed_heard: &mut confirmed_heard,
                    repeat_guard: &mut repeat_guard,
                    word_progress: &mut word_progress,
                    tracker: &mut tracker,
                    shared: &shared,
                    callback: &mut callback,
                };
                if let Err(e) = replay_for_takeover(
                    &mut recognizer,
                    &replay,
                    true,
                    &cancel_flag,
                    &cancel_flag,
                    &mut ws,
                ) {
                    break Err(e);
                }
                replay.clear_and_free();
            } else {
                {
                    let mut ws = WorkerTextState {
                        fixed: &mut fixed,
                        open_text: &mut open_text,
                        pending_open_shrink: &mut pending_open_shrink,
                        confirmed_heard: &mut confirmed_heard,
                        repeat_guard: &mut repeat_guard,
                        word_progress: &mut word_progress,
                        tracker: &mut tracker,
                        shared: &shared,
                        callback: &mut callback,
                    };
                    if let Err(e) = process_cuts(
                        &mut recognizer,
                        &mut pending_cuts,
                        &cancel_flag,
                        &mut ws,
                        &mut lang_det,
                        &mut replay,
                    ) {
                        break Err(e);
                    }
                }
                if !tracker.open_pcm.is_empty() {
                    let had_open = !open_text.is_empty();
                    let tail_live_start = tracker.live_start.min(tracker.open_pcm.len());
                    match decode_cut_or_tail(
                        &mut recognizer,
                        &tracker.open_pcm,
                        tail_live_start,
                        had_open,
                        &cancel_flag,
                    ) {
                        Ok(seg) => {
                            let was_heard = confirmed_heard;
                            let is_sparse = seg.sparse_single_word.is_some();
                            repeat_guard.apply(seg, &mut fixed, &mut confirmed_heard);
                            let tail_end = tracker.total_ingested_samples();
                            let tail_start = tail_end.saturating_sub(
                                tracker.open_pcm.len().saturating_sub(tail_live_start) as u64,
                            );
                            word_progress.on_cut_pass(
                                tail_start..tail_end,
                                CutReason::Pause,
                                &fixed,
                                was_heard,
                                confirmed_heard,
                                is_sparse,
                            );
                        }
                        Err(e) => break Err(e),
                    }
                    tracker.open_pcm.clear();
                    tracker.live_start = 0;
                    open_text.clear();
                }
                replay.clear_and_free();
            }

            let _ = emit_update(
                &shared,
                &cancel_flag,
                &mut callback,
                Update {
                    fixed: fixed.clone(),
                    open: String::new(),
                    level: tracker.last_level,
                    heard: confirmed_heard,
                    silence_ms: reported_silence_ms(confirmed_heard, &tracker, &word_progress),
                },
            );
            break Ok(fixed.clone());
        }

        // Check whether audio is arriving faster than we can run live passes.
        // When falling behind, skip live hypothesis passes first so cuts and ingestion
        // keep up without ever dropping any audio.
        let (queued_backlog, pending_finish, pending_cancel) = {
            let (lock, _) = &*shared;
            let st = lock.lock().unwrap_or_else(|e| e.into_inner());
            (st.incoming.len(), st.finishing, st.cancelled)
        };
        if pending_cancel || cancel_flag.load(Ordering::Acquire) {
            break Err(Error::Cancelled);
        }
        let falling_behind = pending_finish
            || queued_backlog >= UPDATE_CADENCE_SAMPLES
            || (ran_cuts && queued_backlog > 0);

        // Live pass: start when >= 300 ms of new speech audio accumulated; never queue.
        // Skip leading silence before `live_start` to keep live CPU low without dropping audio
        // from `open_pcm`.
        let mut emitted = false;
        let new_open = tracker.open_pcm.len().saturating_sub(tracker.last_live_len);
        if !falling_behind && tracker.speech_in_open && new_open >= LIVE_STEP_SAMPLES {
            let run_len = tracker.open_pcm.len();
            let run_end_sample = tracker.total_ingested_samples();
            let live_start = tracker.live_start.min(run_len);
            let live_slice = &tracker.open_pcm[live_start..];
            let pass_start_sample = run_end_sample.saturating_sub(live_slice.len() as u64);
            match recognizer.transcribe_segment(live_slice, &live_abort) {
                Ok(seg) => {
                    tracker.last_live_len = run_len;
                    let calm = calm_open_text(&seg.text);
                    let was_heard = confirmed_heard;
                    let is_sparse = seg.sparse_single_word.is_some();
                    if !calm.is_empty() {
                        confirmed_heard = true;
                        apply_open_hypothesis(&mut open_text, &mut pending_open_shrink, calm);
                    }
                    word_progress.on_live_pass(
                        pass_start_sample,
                        run_end_sample,
                        &open_text,
                        was_heard,
                        confirmed_heard,
                        is_sparse,
                    );
                    tracker.samples_since_emit = 0;
                    emitted = true;
                    if !emit_update(
                        &shared,
                        &cancel_flag,
                        &mut callback,
                        Update {
                            fixed: fixed.clone(),
                            open: open_text.clone(),
                            level: tracker.last_level,
                            heard: confirmed_heard,
                            silence_ms: reported_silence_ms(
                                confirmed_heard,
                                &tracker,
                                &word_progress,
                            ),
                        },
                    ) {
                        break Err(Error::Cancelled);
                    }
                }
                Err(Error::Cancelled) => {
                    if cancel_flag.load(Ordering::Acquire) {
                        break Err(Error::Cancelled);
                    }
                    // Aborted by `finish()` so we immediately loop around to the single final pass.
                    continue;
                }
                Err(e) => break Err(e),
            }
        }

        // Periodic status update at least every 200 ms of pushed audio even when text is unchanged.
        if !emitted && tracker.samples_since_emit >= UPDATE_CADENCE_SAMPLES {
            tracker.samples_since_emit = 0;
            if !emit_update(
                &shared,
                &cancel_flag,
                &mut callback,
                Update {
                    fixed: fixed.clone(),
                    open: open_text.clone(),
                    level: tracker.last_level,
                    heard: confirmed_heard,
                    silence_ms: reported_silence_ms(confirmed_heard, &tracker, &word_progress),
                },
            ) {
                break Err(Error::Cancelled);
            }
        }
    };

    // Release all session-local audio buffers and drop the callback (invoking any C user_data
    // release hook after the last callback has returned) before marking the worker done.
    drop(tracker);
    drop(pending_cuts);
    drop(replay);
    drop(lang_det);
    drop(local_in);
    drop(callback);

    let (lock, cv) = &*shared;
    let mut st = lock.lock().unwrap_or_else(|e| e.into_inner());
    st.incoming = Vec::new();
    st.final_result = Some(final_res);
    st.recognizer = Some(recognizer);
    st.worker_done = true;
    cv.notify_all();
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_sine(seconds: f32, freq_hz: f32, amp: f32) -> Vec<i16> {
        let n = (seconds * SAMPLE_RATE as f32) as usize;
        (0..n)
            .map(|i| {
                let t = i as f32 / SAMPLE_RATE as f32;
                (amp * 32767.0 * (2.0 * std::f32::consts::PI * freq_hz * t).sin()) as i16
            })
            .collect()
    }

    fn make_quiet_noise(seconds: f32, amp: f32) -> Vec<i16> {
        let n = (seconds * SAMPLE_RATE as f32) as usize;
        let mut x: u32 = 0x1234_5678;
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
            // Sharp 12 ms decaying impulse (typical mechanical keyboard click).
            for k in 0..192 {
                let env = (-(k as f32) / 36.0).exp();
                let sig = ((k as f32 * 0.9).sin() * 0.6 + (k as f32 * 2.3).cos() * 0.4) * env;
                out[pos + k] = (sig * 14000.0) as i16;
            }
            pos += step;
        }
        out
    }

    #[test]
    fn tracker_noise_and_clicks_never_set_heard() {
        let mut tr = SpeechTracker::new();
        let mut cuts = Vec::new();
        let noise = make_quiet_noise(6.2, 0.004);
        for chunk in noise.chunks(FRAME_SAMPLES) {
            tr.ingest(chunk, &mut cuts);
        }
        assert!(!tr.heard, "quiet noise must not set heard");
        assert!(tr.silence_ms() >= 6000, "silence_ms={}", tr.silence_ms());
        assert!(cuts.is_empty());

        let mut tr2 = SpeechTracker::new();
        let clicks = make_keyboard_clicks(6.2, 0.35);
        for chunk in clicks.chunks(FRAME_SAMPLES) {
            tr2.ingest(chunk, &mut cuts);
        }
        assert!(!tr2.heard, "keyboard clicks must not set heard");
        assert!(tr2.silence_ms() >= 6000, "silence_ms={}", tr2.silence_ms());
        assert!(cuts.is_empty());
    }

    #[test]
    fn tracker_speech_then_silence_noise_and_clicks_reach_2000ms_in_window() {
        let speech = make_sine(1.2, 320.0, 0.25);
        for (label, tail) in [
            ("silence", vec![0i16; SAMPLE_RATE * 3]),
            ("quiet_noise", make_quiet_noise(3.0, 0.004)),
            ("key_clicks", make_keyboard_clicks(3.0, 0.4)),
        ] {
            let mut tr = SpeechTracker::new();
            let mut cuts = Vec::new();
            for chunk in speech.chunks(FRAME_SAMPLES) {
                tr.ingest(chunk, &mut cuts);
            }
            assert!(tr.heard, "{label}: speech should set heard");
            assert_eq!(tr.silence_ms(), 0, "{label}: silence_ms should be 0 during speech");

            let mut reached_at_ms = None;
            let mut tail_pushed_samples = 0usize;
            for chunk in tail.chunks(FRAME_SAMPLES) {
                tr.ingest(chunk, &mut cuts);
                tail_pushed_samples += chunk.len();
                if reached_at_ms.is_none() && tr.silence_ms() >= 2000 {
                    reached_at_ms = Some(tail_pushed_samples * 1000 / SAMPLE_RATE);
                }
            }
            let at = reached_at_ms.unwrap_or(0);
            assert!(
                (2000..=2400).contains(&at),
                "{label}: expected silence_ms>=2000 within 2000..=2400 ms, got {at} ms"
            );
            assert!(!cuts.is_empty(), "{label}: 600 ms pause should have emitted a cut");
        }
    }

    #[test]
    fn tracker_mid_sentence_pause_of_800ms_resets_and_stays_below_2000ms() {
        let mut tr = SpeechTracker::new();
        let mut cuts = Vec::new();
        let part1 = make_sine(1.0, 300.0, 0.25);
        let pause = vec![0i16; SAMPLE_RATE * 8 / 10]; // 0.8 s
        let part2 = make_sine(1.0, 350.0, 0.25);

        let mut max_silence_ms = 0u32;
        for slice in [&part1[..], &pause[..], &part2[..]] {
            for chunk in slice.chunks(FRAME_SAMPLES) {
                tr.ingest(chunk, &mut cuts);
                max_silence_ms = max_silence_ms.max(tr.silence_ms());
            }
        }
        assert!(tr.heard);
        assert!(
            (760..1200).contains(&max_silence_ms),
            "expected ~800 ms peak silence, got {max_silence_ms} ms"
        );
        assert_eq!(tr.silence_ms(), 0, "resumed speech must reset silence_ms");
    }

    #[test]
    fn tracker_long_continuous_speech_cuts_at_15s_cap() {
        let mut tr = SpeechTracker::new();
        let mut cuts = Vec::new();
        let long_speech = make_sine(16.0, 300.0, 0.25);
        for chunk in long_speech.chunks(FRAME_SAMPLES) {
            tr.ingest(chunk, &mut cuts);
        }
        assert!(!cuts.is_empty(), "continuous speech > 15 s must force a cut");
        assert!(tr.open_pcm.len() < MAX_OPEN_SAMPLES);
    }

    #[test]
    fn tracker_segments_are_contiguous_without_dropping_sound() {
        // Construct a sequence with leading quiet, speech, 0.8 s pause, quiet speech, and tail.
        // Every sample must appear in exact contiguous order across cuts + remaining open_pcm.
        let mut input = Vec::new();
        let mut tag = 1i16;
        // 0.4 s quiet (tagged with small unique values in -10..10)
        for _ in 0..(SAMPLE_RATE * 4 / 10) {
            input.push(tag % 7);
            tag = tag.wrapping_add(1);
        }
        // 1.0 s speech tone
        input.extend(make_sine(1.0, 300.0, 0.25));
        // 0.8 s pause (triggers 600 ms pause cut)
        input.extend(vec![0i16; SAMPLE_RATE * 8 / 10]);
        // 1.0 s second speech tone
        input.extend(make_sine(1.0, 340.0, 0.20));
        // 0.3 s tail + partial non-frame-aligned 123 samples
        input.extend(vec![2i16; SAMPLE_RATE * 3 / 10 + 123]);

        let mut tr = SpeechTracker::new();
        let mut cuts = Vec::new();
        for chunk in input.chunks(500) {
            tr.ingest(chunk, &mut cuts);
        }
        tr.flush_partial();

        assert!(!cuts.is_empty(), "expected at least one pause cut");
        let mut reconstructed = Vec::with_capacity(input.len());
        for seg in &cuts {
            reconstructed.extend_from_slice(&seg.pcm);
        }
        reconstructed.extend_from_slice(&tr.open_pcm);
        assert_eq!(
            reconstructed, input,
            "session segments must be strictly contiguous from sample 0 to end"
        );
    }

    #[test]
    fn tracker_live_start_skips_leading_silence_while_preserving_open_pcm() {
        let mut tr = SpeechTracker::new();
        let mut cuts = Vec::new();
        // 2.0 s of -53 dBFS quiet room noise followed by 0.8 s speech tone.
        let mut input = make_quiet_noise(2.0, 0.004);
        input.extend(make_sine(0.8, 320.0, 0.25));
        for chunk in input.chunks(FRAME_SAMPLES) {
            tr.ingest(chunk, &mut cuts);
        }
        assert!(tr.speech_in_open);
        assert!(cuts.is_empty());
        assert_eq!(tr.open_pcm.len(), input.len(), "open_pcm must stay full and contiguous");
        // live_start skips most of the 2.0 s leading room noise while keeping 200 ms pre-roll.
        assert!(
            tr.live_start >= SAMPLE_RATE * 15 / 10 && tr.live_start <= SAMPLE_RATE * 19 / 10,
            "expected live_start near 1.8 s, got {} samples",
            tr.live_start
        );
    }

    #[test]
    fn tracker_long_quiet_omits_middle_keeping_half_second_edges() {
        let mut tr = SpeechTracker::new();
        let mut cuts = Vec::new();
        // 5.0 s of sub-floor silence (> 3 s): only middle omitted, keeping 0.5 s on each side.
        let quiet = vec![0i16; SAMPLE_RATE * 5];
        for chunk in quiet.chunks(FRAME_SAMPLES) {
            tr.ingest(chunk, &mut cuts);
        }
        assert!(cuts.is_empty());
        assert!(
            tr.open_pcm.len() >= LONG_QUIET_EDGE_SAMPLES * 2
                && tr.open_pcm.len() <= LONG_QUIET_SAMPLES,
            "expected compressed quiet in [1.0 s, 3.0 s], got {} samples",
            tr.open_pcm.len()
        );
    }

    #[test]
    fn tracker_long_vowel_holds_open_and_mid_session_steady_noise_ends_dictation() {
        // 1. A 3.0 s sustained harmonic vowel at RMS 0.05 must keep silence_ms == 0 the whole time
        //    and only cross 2000 ms at ~2.0..2.4 s AFTER the vowel stops.
        let n_vowel = SAMPLE_RATE * 3;
        let vowel: Vec<i16> = (0..n_vowel)
            .map(|i| {
                let t = i as f32 / SAMPLE_RATE as f32;
                let p = 2.0 * std::f32::consts::PI * 180.0 * t;
                let s = p.sin() + 0.7 * (2.0 * p).sin() + 0.5 * (3.0 * p).sin();
                (s * 0.03 * 32767.0) as i16
            })
            .collect();
        let mut tr = SpeechTracker::new();
        let mut cuts = Vec::new();
        for (idx, chunk) in vowel.chunks(FRAME_SAMPLES).enumerate() {
            tr.ingest(chunk, &mut cuts);
            if idx >= ONSET_FRAMES {
                assert_eq!(
                    tr.silence_ms(),
                    0,
                    "long vowel must not count pause while tone holds (frame {idx})"
                );
            }
        }
        assert!(tr.heard);
        let tail = vec![0i16; SAMPLE_RATE * 3];
        let mut reached_at_ms = None;
        for (idx, chunk) in tail.chunks(FRAME_SAMPLES).enumerate() {
            tr.ingest(chunk, &mut cuts);
            if reached_at_ms.is_none() && tr.silence_ms() >= 2000 {
                reached_at_ms = Some((idx + 1) * 20);
            }
        }
        let at = reached_at_ms.unwrap_or(0);
        assert!(
            (2000..=2400).contains(&at),
            "pause after long vowel must reach 2000 ms in 2000..=2400 ms, got {at} ms"
        );

        // 2. Steady noise (white noise & 50 Hz hum at RMS 0.04) beginning after speech must
        //    raise the floor and reach silence_ms >= 2000 within 3.5 s (never stay open forever).
        let speech = make_sine(1.0, 320.0, 0.25);
        let white_loud = make_quiet_noise(4.0, 0.04 * 3.0f32.sqrt());
        let hum50 = make_sine(4.0, 50.0, 0.04 * 2.0f32.sqrt());
        for (label, noise) in [("white@0.04", white_loud), ("hum50@0.04", hum50)] {
            let mut tr2 = SpeechTracker::new();
            let mut cuts2 = Vec::new();
            for chunk in speech.chunks(FRAME_SAMPLES) {
                tr2.ingest(chunk, &mut cuts2);
            }
            assert!(tr2.heard);
            let mut hit_ms = None;
            for (idx, chunk) in noise.chunks(FRAME_SAMPLES).enumerate() {
                tr2.ingest(chunk, &mut cuts2);
                if hit_ms.is_none() && tr2.silence_ms() >= 2000 {
                    hit_ms = Some((idx + 1) * 20);
                }
            }
            let hit = hit_ms.unwrap_or(0);
            assert!(
                (2000..=3500).contains(&hit),
                "{label}: mid-session steady noise must end dictation within 3.5 s, got {hit} ms"
            );
        }
    }

    #[test]
    fn cancel_returns_within_200ms_when_callback_waits_on_caller_lock() {
        use std::time::{Duration, Instant};

        let shared = Arc::new((
            Mutex::new(SharedState {
                incoming: Vec::new(),
                finishing: false,
                cancelled: false,
                closed_for_poll: false,
                in_callback: false,
                callback_thread: None,
                worker_done: false,
                latest_update: None,
                update_seq: 0,
                final_result: None,
                recognizer: None,
            }),
            Condvar::new(),
        ));
        let cancel_flag = Arc::new(AtomicBool::new(false));
        let live_abort = Arc::new(AtomicBool::new(false));
        let ui_lock = Arc::new(Mutex::new(()));
        let entered_cb = Arc::new(AtomicBool::new(false));

        // Main thread locks ui_lock BEFORE spawning worker so the callback is guaranteed to block.
        let ui_guard = ui_lock.lock().unwrap();

        let shared_w = Arc::clone(&shared);
        let ui_w = Arc::clone(&ui_lock);
        let entered_w = Arc::clone(&entered_cb);
        let worker = thread::spawn(move || {
            {
                let (lock, _) = &*shared_w;
                let mut st = lock.lock().unwrap();
                st.in_callback = true;
                st.callback_thread = Some(thread::current().id());
            }
            let _guard = CallbackGuard { shared: &shared_w };
            entered_w.store(true, Ordering::Release);
            // Simulate UI callback waiting on a lock held by the caller of cancel().
            let _ui = ui_w.lock().unwrap();
        });

        let ctrl = SessionControl {
            shared,
            cancel_flag,
            live_abort,
            worker_tid: worker.thread().id(),
        };

        let wait0 = Instant::now();
        while !entered_cb.load(Ordering::Acquire) {
            assert!(wait0.elapsed() < Duration::from_secs(2));
            thread::sleep(Duration::from_millis(2));
        }
        thread::sleep(Duration::from_millis(10));

        let t0 = Instant::now();
        ctrl.cancel();
        let dt = t0.elapsed();
        drop(ui_guard);
        worker.join().unwrap();

        assert!(
            dt >= Duration::from_millis(180) && dt < Duration::from_millis(500),
            "cancel must wait at most ~200 ms for a blocked callback, took {dt:?}"
        );
    }

    #[test]
    fn repeat_guard_never_shrinks_fixed_and_omits_doubtful_repetitions() {
        // Exact check4 case: "Right." repeated 3 times with 6 s noise gaps (sparse doubtful word).
        // `fixed` must only ever grow, never clear to empty, keep the first, and omit repetitions.
        let mut guard = RepeatGuard::new();
        let mut fixed = String::new();
        let mut heard = false;
        let seg = || SegmentDecode {
            text: "Right.".into(),
            sparse_single_word: Some("right".into()),
        };

        guard.apply(seg(), &mut fixed, &mut heard);
        assert_eq!(fixed, "Right.");
        assert!(heard);

        guard.apply(seg(), &mut fixed, &mut heard);
        assert_eq!(fixed, "Right.", "fixed must not shrink and doubtful repeat must be omitted");
        assert!(heard, "heard must never revert to false");

        guard.apply(seg(), &mut fixed, &mut heard);
        assert_eq!(fixed, "Right.");
        assert!(heard);

        // Fails if RepeatGuard is switched off: repeated doubtful "The." across empty cuts
        // must stay at a single "The." instead of accumulating "The. The. The.".
        let mut guard2 = RepeatGuard::new();
        let mut fixed2 = String::new();
        let mut heard2 = false;
        for seg in [
            SegmentDecode {
                text: "The.".into(),
                sparse_single_word: Some("the".into()),
            },
            SegmentDecode::default(),
            SegmentDecode {
                text: "The.".into(),
                sparse_single_word: Some("the".into()),
            },
            SegmentDecode {
                text: "The.".into(),
                sparse_single_word: Some("the".into()),
            },
        ] {
            let prev = fixed2.clone();
            guard2.apply(seg, &mut fixed2, &mut heard2);
            assert!(fixed2.starts_with(&prev), "fixed must only grow: {prev:?} -> {fixed2:?}");
        }
        assert_eq!(fixed2, "The.");
        assert!(heard2);

        // Different doubtful sparse words both appear; non-doubtful repetitions all appear.
        let mut guard3 = RepeatGuard::new();
        let mut fixed3 = String::new();
        let mut heard3 = false;
        guard3.apply(
            SegmentDecode {
                text: "Right.".into(),
                sparse_single_word: Some("right".into()),
            },
            &mut fixed3,
            &mut heard3,
        );
        guard3.apply(
            SegmentDecode {
                text: "Sure.".into(),
                sparse_single_word: Some("sure".into()),
            },
            &mut fixed3,
            &mut heard3,
        );
        assert_eq!(fixed3, "Right. Sure.");

        for _ in 0..2 {
            guard3.apply(
                SegmentDecode {
                    text: "Yes.".into(),
                    sparse_single_word: None,
                },
                &mut fixed3,
                &mut heard3,
            );
        }
        assert_eq!(fixed3, "Right. Sure. Yes. Yes.");
    }

    #[test]
    fn open_hypothesis_holds_one_update_on_large_prefix_drop_only() {
        let mut open = String::new();
        let mut pending = false;

        // Exact check4 26 -> 16 char language-change prefix flicker: wait 1 update, recover cleanly.
        let full_26 = "呢几个字都表达唔到，我想讲嘅意思，开放时间早上九点至";
        let short_16 = "呢几个字都表达唔到，我想讲嘅意思";
        let recovered_28 = "呢几个字都表达唔到，我想讲嘅意思，开放时间早上九点至下午";

        apply_open_hypothesis(&mut open, &mut pending, full_26.into());
        assert_eq!(open, full_26);
        assert!(!pending);

        apply_open_hypothesis(&mut open, &mut pending, short_16.into());
        assert_eq!(open, full_26, "single-update >=6-char prefix drop must be held");
        assert!(pending);

        apply_open_hypothesis(&mut open, &mut pending, recovered_28.into());
        assert_eq!(open, recovered_28, "recovery must display immediately");
        assert!(!pending);

        // Sustained prefix drop: second consecutive drop is accepted after waiting one update.
        apply_open_hypothesis(&mut open, &mut pending, short_16.into());
        assert_eq!(open, recovered_28);
        assert!(pending);
        apply_open_hypothesis(&mut open, &mut pending, short_16.into());
        assert_eq!(open, short_16, "second update confirms the shorter prefix");
        assert!(!pending);

        // Small prefix drop (< 6 chars) and non-prefix rewrite display with zero delay.
        let base = "开饭时间早上九点至下午";
        apply_open_hypothesis(&mut open, &mut pending, base.into());
        assert_eq!(open, base);
        let drop_5 = "开饭时间早上"; // 11 -> 6 (5 chars shorter)
        apply_open_hypothesis(&mut open, &mut pending, drop_5.into());
        assert_eq!(open, drop_5, "<6-char prefix drop must not wait");
        assert!(!pending);

        let rewrite = "好"; // not a prefix of drop_5
        apply_open_hypothesis(&mut open, &mut pending, rewrite.into());
        assert_eq!(open, rewrite, "non-prefix replacement must not wait");
        assert!(!pending);
    }

    #[test]
    fn word_progress_tracks_new_words_ignores_flickers_and_sparse_hallucinations() {
        let s = |secs: f64| (secs * SAMPLE_RATE as f64).round() as u64;
        let mut wp = WordProgressTracker::new();

        // Before confirmed_heard: live passes on noise advance reached, silence_ms stays 0
        // (reported_silence_ms uses tracker.total_ms() until confirmed_heard).
        assert!(!wp.on_live_pass(0, s(1.0), "", false, false, false));
        assert_eq!(wp.silence_ms(), 0);

        // First confirmed speech at 2.0 s.
        assert!(wp.on_live_pass(s(1.0), s(2.0), "开饭时间早上9点至下午5点", false, true, false));
        assert_eq!(wp.silence_ms(), 0);

        // Slow phone: undecoded samples do NOT advance silence_ms until a pass finishes.
        assert_eq!(wp.silence_ms(), 0);

        // Hypothesis flickers: punctuation, same-length rewrite, shrink, shrink-recover
        // must NEVER count as new words (silence_ms includes 300 ms soft-end allowance).
        assert!(!wp.on_live_pass(s(1.0), s(2.6), "开饭时间早上9点至下午5点。", true, true, false));
        assert_eq!(wp.silence_ms(), 300);
        assert!(!wp.on_live_pass(s(1.0), s(3.0), "开饭时间早上九点至下午五点", true, true, false));
        assert_eq!(wp.silence_ms(), 700);
        // Shrink (12 -> 8) and recover (8 -> 12): neither is a new word.
        assert!(!wp.on_live_pass(s(1.0), s(3.4), "开饭时间早上9点", true, true, false));
        assert_eq!(wp.silence_ms(), 1100);
        assert!(!wp.on_live_pass(s(1.0), s(3.8), "开饭时间早上9点至下午5点", true, true, false));
        assert_eq!(wp.silence_ms(), 1500);
        // Same-length open -> fixed cut rewrite (e.g. "5点" -> "五点。"): NOT a new word.
        assert!(!wp.on_cut_pass(
            s(1.0)..s(4.4),
            CutReason::Pause,
            "开饭时间早上9点至下午五点。",
            true,
            true,
            false
        ));
        assert_eq!(wp.silence_ms(), 2100);

        // Sparse noise hallucination: single short sparse word on live pass or cut pass
        // after confirmed_heard must NOT reset silence_ms.
        assert!(!wp.on_live_pass(s(4.4), s(4.7), "The", true, true, true));
        assert_eq!(wp.silence_ms(), 2400);
        assert!(!wp.on_cut_pass(
            s(4.4)..s(5.1),
            CutReason::Pause,
            "开饭时间早上9点至下午五点。The.",
            true,
            true,
            true
        ));
        assert_eq!(wp.silence_ms(), 2800);

        // Genuine new word after pause cut resets silence_ms to 0 even when previous fixed shrank.
        assert!(wp.on_live_pass(s(5.1), s(5.4), "好", true, true, false));
        assert_eq!(wp.silence_ms(), 0);
    }

    #[test]
    fn word_progress_handles_post_cut_quiet_and_max_open_cut_residual_and_shorter_fixed() {
        let s = |secs: f64| (secs * SAMPLE_RATE as f64).round() as u64;

        // Post-cut quiet + short noise burst + pause cut -> reaches 2000 ms at 2.3 s after word.
        let mut wp = WordProgressTracker::new();
        assert!(wp.on_live_pass(s(4.0), s(5.0), "开饭时间", false, true, false));
        assert!(!wp.on_cut_pass(s(4.0)..s(5.5), CutReason::Pause, "开饭时间。", true, true, false));
        wp.note_verified_quiet(s(5.8));
        assert_eq!(wp.silence_ms(), 500);
        assert!(!wp.on_live_pass(s(5.8), s(6.1), "", true, true, false));
        assert!(!wp.on_cut_pass(s(5.8)..s(6.5), CutReason::Pause, "开饭时间。", true, true, false));
        wp.note_verified_quiet(s(7.3));
        assert_eq!(wp.silence_ms(), 2000);

        // 15 s MaxOpen cut retains residual open_peak_chars.
        let mut wp2 = WordProgressTracker::new();
        assert!(wp2.on_live_pass(s(0.0), s(13.0), "今天天气很好啊好", false, true, false)); // 8 chars
        assert!(!wp2.on_cut_pass(
            s(0.0)..s(12.5),
            CutReason::MaxOpen,
            "今天天气很好啊。",
            true,
            true,
            false
        ));
        assert!(!wp2.on_live_pass(s(12.5), s(15.3), "好", true, true, false));
        assert_eq!(wp2.silence_ms(), 2000);
        assert!(wp2.on_live_pass(s(12.5), s(15.6), "好吗", true, true, false));
        assert_eq!(wp2.silence_ms(), 0);

        // MaxOpen cut with large residual (English -> CJK mismatch).
        let mut wp2b = WordProgressTracker::new();
        assert!(wp2b.on_live_pass(s(0.0), s(14.5), "abcdefghijklmnopqrstuvwxyz", false, true, false));
        assert!(!wp2b.on_cut_pass(s(0.0)..s(12.5), CutReason::MaxOpen, "abcdef", true, true, false));
        assert!(!wp2b.on_live_pass(s(12.5), s(15.0), "今天", true, true, false));
        assert!(wp2b.on_live_pass(s(12.5), s(15.3), "今天天气", true, true, false));
        assert_eq!(wp2b.silence_ms(), 0);

        // Pause cut where finalized fixed is shorter than prior open_peak (10 -> 7 chars).
        let mut wp3 = WordProgressTracker::new();
        assert!(wp3.on_live_pass(s(0.0), s(2.0), "一二三四五六七八九十", false, true, false));
        assert!(!wp3.on_cut_pass(
            s(0.0)..s(2.5),
            CutReason::Pause,
            "一二三四五六七。",
            true,
            true,
            false
        ));
        assert!(wp3.on_live_pass(s(2.5), s(3.5), "好", true, true, false));
        assert_eq!(wp3.silence_ms(), 0);

        // Before confirmed_heard, reported_silence_ms uses tracker.total_ms(), never 0;
        // after confirmed_heard, reported_silence_ms takes max(loudness, word_progress).
        let mut tr = SpeechTracker::new();
        let mut cuts = Vec::new();
        let quiet = vec![0i16; SAMPLE_RATE * 3];
        tr.ingest(&quiet, &mut cuts);
        assert!(tr.is_verified_quiet());
        let wp4 = WordProgressTracker::new();
        assert_eq!(reported_silence_ms(false, &tr, &wp4), 3000);

        let speech = make_sine(0.5, 300.0, 0.25);
        tr.ingest(&speech, &mut cuts);
        assert!(!tr.is_verified_quiet());
        assert_eq!(tr.silence_ms(), 0);
        let mut wp_max = WordProgressTracker::new();
        assert!(wp_max.on_live_pass(s(0.0), s(1.0), "你好", false, true, false));
        assert!(!wp_max.on_live_pass(s(0.0), s(3.4), "你好", true, true, false));
        assert_eq!(reported_silence_ms(true, &tr, &wp_max), 2100);

        // Language-flip shrink (long English -> shorter CJK) + flicker ping-pong protection.
        let mut wp5 = WordProgressTracker::new();
        assert!(wp5.on_live_pass(
            s(0.0),
            s(8.0),
            "开饭时间早上9点至下午5点 The tribal chieftain called for the boy and presented him with 50 pieces of code",
            false,
            true,
            false
        ));
        assert!(!wp5.on_live_pass(s(0.0), s(8.4), "开饭时间早上9点至下午5点呢几个", true, true, false));
        assert!(wp5.on_live_pass(s(0.0), s(8.8), "开饭时间早上9点至下午5点呢几个字都表达", true, true, false));
        assert_eq!(wp5.silence_ms(), 0);
        assert!(!wp5.on_live_pass(s(0.0), s(9.2), "开饭时间早上9点至下午5点呢几个", true, true, false));
        assert!(!wp5.on_live_pass(s(0.0), s(9.6), "开饭时间早上9点至下午5点呢几个字都表达", true, true, false));
        assert_eq!(wp5.silence_ms(), 500);
    }

    #[test]
    fn word_progress_voice_level_holds_and_way_out() {
        let s = |secs: f64| (secs * SAMPLE_RATE as f64).round() as u64;
        let mut wp = WordProgressTracker::new();

        // Feed 1.0 s of tonal speaker frames around RMS 0.20 (50 frames of 20 ms).
        for i in 1..=50u64 {
            let rms = if i % 4 == 0 { 0.24 } else { 0.18 };
            wp.on_frame(i * FRAME_SAMPLES as u64, rms, true);
        }
        // First pass brings words -> learns speaker_level near p75 (0.24).
        assert!(wp.on_live_pass(0, s(1.0), "你好世界", false, true, false));
        let learned = wp.speaker_level.expect("speaker level learned");
        assert!(
            (0.18..=0.25).contains(&learned),
            "expected learned speaker level near p75 (~0.24), got {learned}"
        );

        // 1.5 s of non-tonal room noise (even loud) + isolated 2-frame tonal clicks must NOT hold.
        for i in 51..=125u64 {
            let is_click = i == 70 || i == 71 || i == 100 || i == 101;
            let rms = if is_click { 0.20 } else { 0.12 };
            wp.on_frame(i * FRAME_SAMPLES as u64, rms, is_click);
        }
        assert!(!wp.on_live_pass(0, s(2.5), "你好世界", true, true, false));
        // 2.5 - 1.0 - 0.3 = 1200 ms (no hold fired on non-tonal noise or 2-frame clicks).
        assert_eq!(wp.silence_ms(), 1200);

        // Voice returns at -10 dB softer (~0.316 * learned): 3 tonal frames hold IMMEDIATELY
        // (per frame, before any new live pass completes!).
        let softer = learned * 0.32;
        for i in 126..=128u64 {
            wp.on_frame(i * FRAME_SAMPLES as u64, softer, true);
        }
        assert_eq!(
            wp.silence_ms(),
            0,
            "resumed voice at -10 dB must hold immediately per frame"
        );

        // Quiet tonal sound (> 14 dB below learned level, e.g. 0.15 * learned) must NOT hold.
        let quiet_music = learned * 0.15;
        for i in 129..=260u64 {
            wp.on_frame(i * FRAME_SAMPLES as u64, quiet_music, true);
        }
        // Decoded reaches 5.2 s: last_hold was at 2.56 s -> 5.2 - 2.56 - 0.30 = 2340 ms >= 2000.
        assert!(!wp.on_live_pass(s(2.5), s(5.2), "你好世界", true, true, false));
        assert!(
            wp.silence_ms() >= 2000,
            "quiet tonal music well below speaker level must not hold: {}",
            wp.silence_ms()
        );

        // Slow adaptation downward when new words arrive at -10 dB softer level.
        let before_adapt = wp.speaker_level.unwrap();
        for k in 0..4u64 {
            let base_f = 261 + k * 20;
            for f in 0..20u64 {
                wp.on_frame((base_f + f) * FRAME_SAMPLES as u64, softer, true);
            }
            let end_s = (base_f + 19) * FRAME_SAMPLES as u64;
            let text = format!("你好世界{}", "啊".repeat((k + 1) as usize));
            assert!(wp.on_live_pass(s(5.2), end_s, &text, true, true, false));
        }
        let after_adapt = wp.speaker_level.unwrap();
        assert!(
            after_adapt < before_adapt * 0.6,
            "speaker_level must follow softer voice down: {before_adapt} -> {after_adapt}"
        );

        // Way-out: loud tonal sound (e.g. loud music at speaker level) with no new words holds
        // below WAY_OUT_DECODED_SAMPLES (8 s), then reports 2000 ms once 8 s decoded elapses.
        let last_word_s = wp.last_new_word_samples.unwrap();
        let last_word_frame = last_word_s / FRAME_SAMPLES as u64;
        for step in 1..=395u64 {
            let end = (last_word_frame + step) * FRAME_SAMPLES as u64;
            wp.on_frame(end, after_adapt, true);
        }
        let before_way_out = last_word_s + WAY_OUT_DECODED_SAMPLES - SAMPLE_RATE as u64 / 5;
        assert!(!wp.on_live_pass(last_word_s, before_way_out, "你好世界啊啊啊啊", true, true, false));
        assert_eq!(
            wp.silence_ms(),
            0,
            "loud tonal hold must keep silence_ms 0 before 8 s decoded way-out"
        );
        // Without advancing decoded_reached (slow device backlog), way-out must NOT fire even if
        // more frames arrive!
        for step in 396..=450u64 {
            let end = (last_word_frame + step) * FRAME_SAMPLES as u64;
            wp.on_frame(end, after_adapt, true);
        }
        assert_eq!(
            wp.silence_ms(),
            0,
            "way-out must only count decoded audio, never undecoded backlog"
        );
        // Once decoded_reached reaches last_word + 8.0 s, way-out reports 2000 ms despite holds.
        let at_way_out = last_word_s + WAY_OUT_DECODED_SAMPLES;
        assert!(!wp.on_live_pass(last_word_s, at_way_out, "你好世界啊啊啊啊", true, true, false));
        assert_eq!(
            wp.silence_ms(),
            WAY_OUT_SILENCE_MS,
            "way-out must report 2000 ms once 8 s decoded elapsed without new words"
        );
    }

    #[test]
    fn word_progress_takeover_preserves_silence_ms_and_tracks_subsequent_words() {
        let s = |secs: f64| (secs * SAMPLE_RATE as f64).round() as u64;
        let mut wp = WordProgressTracker::new();

        // First words at 1.0 s, then no new words up to 2.2 s -> silence_ms = 2.2 - 1.0 - 0.3 = 900 ms.
        assert!(wp.on_live_pass(0, s(1.0), "错字错字", false, true, false));
        assert!(!wp.on_live_pass(0, s(2.2), "错字错字", true, true, false));
        let before = wp.silence_ms();
        assert_eq!(before, 900);

        // Takeover replaces short wrong Chinese text with much longer English text:
        // must NOT be treated as a new word and must NOT move silence_ms.
        wp.on_takeover("First sentence in English.", "Second clause here");
        assert_eq!(
            wp.silence_ms(),
            before,
            "takeover to longer text must never change silence_ms"
        );

        // Takeover in the opposite direction (long English -> shorter Chinese) also preserves silence_ms,
        // and subsequent genuine new Chinese words still reset silence_ms to 0.
        wp.on_takeover("你好。", "世界");
        assert_eq!(wp.silence_ms(), before);
        assert!(wp.on_live_pass(s(2.0), s(2.6), "世界很好", true, true, false));
        assert_eq!(wp.silence_ms(), 0);
    }
}
