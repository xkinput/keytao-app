use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle, ThreadId};
use std::time::{Duration, Instant};

use crate::audio::{
    FRAME_SAMPLES, NOISE_FLOOR_HOLD_RATIO, NOISE_FLOOR_MAX, NOISE_FLOOR_RATIO, SAMPLE_RATE,
    calm_open_text, find_quietest_cut, is_speech_like_frame_with_ratio, join_segments, rms_level,
};
use crate::engine::Recognizer;
use crate::error::Error;

/// Minimum new samples in the open buffer before starting another live recognition pass (300 ms).
const LIVE_STEP_SAMPLES: usize = SAMPLE_RATE * 3 / 10; // 4800

/// Pause length after speech that triggers a permanent cut into `fixed` (600 ms).
const PAUSE_CUT_SAMPLES: usize = SAMPLE_RATE * 6 / 10; // 9600

/// Trailing pause context kept on a cut segment so final syllables decode cleanly (200 ms).
const CUT_TAIL_CONTEXT_SAMPLES: usize = SAMPLE_RATE * 2 / 10; // 3200

/// Pre-roll kept before speech onset so initial consonants are never clipped (200 ms).
const PRE_ROLL_SAMPLES: usize = SAMPLE_RATE * 2 / 10; // 3200

/// Maximum open utterance length before forcing a quietest-place cut (15 s).
const MAX_OPEN_SAMPLES: usize = SAMPLE_RATE * 15; // 240_000

/// Lower bound of the quietest-place cut window when open exceeds 15 s (10 s).
const MAX_OPEN_CUT_MIN_SAMPLES: usize = SAMPLE_RATE * 10; // 160_000

/// Maximum pushed audio interval between status updates even when text has not changed (200 ms).
const UPDATE_CADENCE_SAMPLES: usize = SAMPLE_RATE * 2 / 10; // 3200

/// Consecutive speech-like 20 ms frames required to confirm speech onset / resume after a pause.
/// Rejects isolated 20-40 ms keyboard clicks while catching all real syllables (>= 80 ms).
const ONSET_FRAMES: usize = 4; // 80 ms

/// Minimum trailing silence before requiring full `ONSET_FRAMES` confirmation again.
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

/// Streaming dictation session running recognition on one dedicated worker thread.
pub struct Session {
    control: SessionControl,
    worker: Option<JoinHandle<()>>,
    last_polled_seq: u64,
    cached_recognizer: Option<Recognizer>,
    cached_final: Option<Result<String, bool>>,
}

/// Recent stationary window for fast adaptation to quiet background noise after speech (300 ms).
const QUIET_FLOOR_WINDOW_FRAMES: usize = 15;

/// Sliding window length for upward noise-floor adaptation to loud steady noise (~0.8 s).
const FLOOR_WINDOW_FRAMES: usize = 40;

/// Minimum frames collected before the sliding window can raise the floor for loud noise (~0.5 s).
const FLOOR_RAISE_MIN_FRAMES: usize = 25;

/// Pure-Rust frame-level speech/pause tracker shared by cuts and `Update::{heard, silence_ms}`.
pub(crate) struct SpeechTracker {
    frame_buf: Vec<i16>,
    pre_roll: VecDeque<i16>,
    pending_onset: Vec<i16>,
    onset_frames: usize,
    noise_floor: f32,
    rms_ring: [f32; FLOOR_WINDOW_FRAMES],
    rms_ring_pos: usize,
    rms_ring_len: usize,

    pub(crate) open_pcm: Vec<i16>,
    pub(crate) in_utterance: bool,
    utterance_silence_samples: usize,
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
            pre_roll: VecDeque::with_capacity(PRE_ROLL_SAMPLES + FRAME_SAMPLES),
            pending_onset: Vec::with_capacity(FRAME_SAMPLES * ONSET_FRAMES),
            onset_frames: 0,
            noise_floor: 0.0015,
            rms_ring: [0.0; FLOOR_WINDOW_FRAMES],
            rms_ring_pos: 0,
            rms_ring_len: 0,
            open_pcm: Vec::new(),
            in_utterance: false,
            utterance_silence_samples: 0,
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

    fn update_noise_floor(&mut self, level: f32, active: bool) {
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

        // Fast adaptation to quiet steady background noise (e.g. room hiss after speech ends):
        // check only the most recent 300 ms so trailing speech frames don't delay floor recovery.
        if self.rms_ring_len >= QUIET_FLOOR_WINDOW_FRAMES {
            let mut recent = [0.0f32; QUIET_FLOOR_WINDOW_FRAMES];
            for (k, slot) in recent.iter_mut().enumerate() {
                let idx = (self.rms_ring_pos + FLOOR_WINDOW_FRAMES - 1 - k) % FLOOR_WINDOW_FRAMES;
                *slot = self.rms_ring[idx];
            }
            recent.sort_by(|a, b| a.total_cmp(b));
            let p15 = recent[QUIET_FLOOR_WINDOW_FRAMES * 15 / 100];
            let p90 = recent[QUIET_FLOOR_WINDOW_FRAMES * 90 / 100];
            if p15 > self.noise_floor && p15 <= 0.008 && p90 <= p15 * 1.35 {
                self.noise_floor = self.noise_floor * 0.55 + p15 * 0.45;
            }
        }

        // Steady loud noise (white noise / 50-60 Hz hum up to RMS 0.06) raises the tracked floor
        // within ~1 s: a stationary 0.5..0.8 s window has narrow dynamic range (p90 / p15 <= 1.6),
        // whereas human speech is syllable-modulated (p90 / p15 >> 2) so speech never inflates it.
        if self.rms_ring_len >= FLOOR_RAISE_MIN_FRAMES {
            let mut tmp = [0.0f32; FLOOR_WINDOW_FRAMES];
            tmp[..self.rms_ring_len].copy_from_slice(&self.rms_ring[..self.rms_ring_len]);
            tmp[..self.rms_ring_len].sort_by(|a, b| a.total_cmp(b));
            let p15 = tmp[self.rms_ring_len * 15 / 100];
            let p90 = tmp[self.rms_ring_len * 90 / 100];
            if p15 > self.noise_floor && p90 <= p15 * 1.6 {
                self.noise_floor = self.noise_floor * 0.78 + p15 * 0.22;
            }
        }

        self.noise_floor = self.noise_floor.clamp(0.0001, NOISE_FLOOR_MAX);
    }

    fn push_pre_roll(&mut self, samples: &[i16]) {
        for &s in samples {
            if self.pre_roll.len() >= PRE_ROLL_SAMPLES {
                self.pre_roll.pop_front();
            }
            self.pre_roll.push_back(s);
        }
    }

    pub(crate) fn ingest(&mut self, samples: &[i16], cuts_out: &mut Vec<Vec<i16>>) {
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
                self.process_frame(&frame, cuts_out);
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
        if self.in_utterance {
            self.open_pcm.extend_from_slice(&partial);
        }
        self.session_silence_samples += partial.len() as u64;
    }

    fn process_frame(&mut self, frame: &[i16; FRAME_SAMPLES], cuts_out: &mut Vec<Vec<i16>>) {
        let level = rms_level(frame);
        self.last_level = level;
        self.samples_since_emit += FRAME_SAMPLES;
        self.total_ingested_samples += FRAME_SAMPLES as u64;

        let ratio = if self.in_utterance {
            NOISE_FLOOR_HOLD_RATIO
        } else {
            NOISE_FLOOR_RATIO
        };
        let active = is_speech_like_frame_with_ratio(frame, self.noise_floor, ratio);
        self.update_noise_floor(level, active);

        if !self.in_utterance {
            if active {
                self.pending_onset.extend_from_slice(frame);
                self.onset_frames += 1;
                self.session_silence_samples += FRAME_SAMPLES as u64;

                if self.onset_frames >= ONSET_FRAMES {
                    self.heard = true;
                    self.in_utterance = true;
                    self.utterance_silence_samples = 0;
                    self.session_silence_samples = 0;
                    self.last_live_len = 0;

                    self.open_pcm.clear();
                    self.open_pcm
                        .reserve(self.pre_roll.len() + self.pending_onset.len());
                    self.open_pcm.extend(self.pre_roll.drain(..));
                    self.open_pcm.extend_from_slice(&self.pending_onset);
                    self.pending_onset.clear();
                    self.onset_frames = 0;
                }
            } else {
                if !self.pending_onset.is_empty() {
                    let rejected = std::mem::take(&mut self.pending_onset);
                    self.push_pre_roll(&rejected);
                    self.onset_frames = 0;
                }
                self.push_pre_roll(frame);
                self.session_silence_samples += FRAME_SAMPLES as u64;
            }
            return;
        }

        // Inside an active utterance.
        self.open_pcm.extend_from_slice(frame);

        if active {
            if self.utterance_silence_samples < PAUSE_CONFIRM_GATE_SAMPLES {
                self.utterance_silence_samples = 0;
                self.session_silence_samples = 0;
                self.onset_frames = 0;
            } else {
                self.onset_frames += 1;
                self.utterance_silence_samples += FRAME_SAMPLES;
                self.session_silence_samples += FRAME_SAMPLES as u64;
                if self.onset_frames >= ONSET_FRAMES {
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

        // 600 ms post-speech pause cut.
        if self.utterance_silence_samples >= PAUSE_CUT_SAMPLES {
            let trim_tail = self
                .utterance_silence_samples
                .saturating_sub(CUT_TAIL_CONTEXT_SAMPLES);
            let cut_end = self.open_pcm.len().saturating_sub(trim_tail);
            let cut_seg = self.open_pcm[..cut_end].to_vec();
            let tail_start = self.open_pcm.len().saturating_sub(PRE_ROLL_SAMPLES);
            self.pre_roll.clear();
            self.pre_roll.extend(&self.open_pcm[tail_start..]);

            self.open_pcm.clear();
            if self.open_pcm.capacity() > SAMPLE_RATE * 6 {
                self.open_pcm.shrink_to(SAMPLE_RATE * 4);
            }
            self.in_utterance = false;
            self.utterance_silence_samples = 0;
            self.onset_frames = 0;
            self.last_live_len = 0;
            if !cut_seg.is_empty() {
                cuts_out.push(cut_seg);
            }
            return;
        }

        // 15 s maximum open length cut at quietest window in [10 s, 15 s].
        if self.open_pcm.len() >= MAX_OPEN_SAMPLES {
            let cut = find_quietest_cut(
                &self.open_pcm,
                MAX_OPEN_CUT_MIN_SAMPLES,
                MAX_OPEN_SAMPLES,
            )
            .clamp(MAX_OPEN_CUT_MIN_SAMPLES, self.open_pcm.len());
            let cut_seg = self.open_pcm[..cut].to_vec();
            self.open_pcm.drain(..cut);
            self.utterance_silence_samples =
                self.utterance_silence_samples.min(self.open_pcm.len());
            self.last_live_len = 0;
            if !cut_seg.is_empty() {
                cuts_out.push(cut_seg);
            }
        }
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
        mut callback: Option<Box<dyn FnMut(Update) + Send + 'static>>,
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
                worker_loop(recognizer, shared_w, cancel_w, live_w, &mut callback);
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

struct WorkerTextState<'a> {
    fixed: &'a mut String,
    open_text: &'a mut String,
    confirmed_heard: &'a mut bool,
    tracker: &'a mut SpeechTracker,
    shared: &'a (Mutex<SharedState>, Condvar),
    callback: &'a mut Option<Box<dyn FnMut(Update) + Send + 'static>>,
}

fn reported_silence_ms(confirmed_heard: bool, tracker: &SpeechTracker) -> u32 {
    if confirmed_heard {
        tracker.silence_ms()
    } else {
        tracker.total_ms()
    }
}

fn process_cuts(
    recognizer: &mut Recognizer,
    cuts: &mut Vec<Vec<i16>>,
    cancel_flag: &AtomicBool,
    ws: &mut WorkerTextState<'_>,
) -> Result<(), Error> {
    for cut_seg in cuts.drain(..) {
        if cancel_flag.load(Ordering::Acquire) {
            return Err(Error::Cancelled);
        }
        let seg_text = recognizer.transcribe_segment(&cut_seg, cancel_flag)?;
        if !seg_text.is_empty() {
            *ws.confirmed_heard = true;
            *ws.fixed = join_segments(ws.fixed, &seg_text);
        }
        ws.open_text.clear();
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
                silence_ms: reported_silence_ms(*ws.confirmed_heard, ws.tracker),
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
    callback: &mut Option<Box<dyn FnMut(Update) + Send + 'static>>,
) {
    let mut tracker = SpeechTracker::new();
    let mut fixed = String::new();
    let mut open_text = String::new();
    let mut confirmed_heard = false;
    let mut pending_cuts: Vec<Vec<i16>> = Vec::new();
    let mut local_in: Vec<i16> = Vec::new();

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
            tracker.ingest(&local_in[offset..offset + step], &mut pending_cuts);
            offset += step;

            if !pending_cuts.is_empty() {
                ran_cuts = true;
                let mut ws = WorkerTextState {
                    fixed: &mut fixed,
                    open_text: &mut open_text,
                    confirmed_heard: &mut confirmed_heard,
                    tracker: &mut tracker,
                    shared: &shared,
                    callback,
                };
                if let Err(e) = process_cuts(
                    &mut recognizer,
                    &mut pending_cuts,
                    &cancel_flag,
                    &mut ws,
                ) {
                    had_err = Some(e);
                    break;
                }
            } else if tracker.samples_since_emit >= UPDATE_CADENCE_SAMPLES && offset < local_in.len() {
                tracker.samples_since_emit = 0;
                if !emit_update(
                    &shared,
                    &cancel_flag,
                    callback,
                    Update {
                        fixed: fixed.clone(),
                        open: open_text.clone(),
                        level: tracker.last_level,
                        heard: confirmed_heard,
                        silence_ms: reported_silence_ms(confirmed_heard, &tracker),
                    },
                ) {
                    had_err = Some(Error::Cancelled);
                    break;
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
                tracker.ingest(&local_in, &mut pending_cuts);
                local_in.clear();
            }
            {
                let mut ws = WorkerTextState {
                    fixed: &mut fixed,
                    open_text: &mut open_text,
                    confirmed_heard: &mut confirmed_heard,
                    tracker: &mut tracker,
                    shared: &shared,
                    callback,
                };
                if let Err(e) = process_cuts(
                    &mut recognizer,
                    &mut pending_cuts,
                    &cancel_flag,
                    &mut ws,
                ) {
                    break Err(e);
                }
            }
            tracker.flush_partial();
            if tracker.in_utterance && !tracker.open_pcm.is_empty() {
                match recognizer.transcribe_segment(&tracker.open_pcm, &cancel_flag) {
                    Ok(tail_text) => {
                        if !tail_text.is_empty() {
                            confirmed_heard = true;
                            fixed = join_segments(&fixed, &tail_text);
                        }
                    }
                    Err(e) => break Err(e),
                }
                tracker.open_pcm.clear();
                open_text.clear();
            }
            let _ = emit_update(
                &shared,
                &cancel_flag,
                callback,
                Update {
                    fixed: fixed.clone(),
                    open: String::new(),
                    level: tracker.last_level,
                    heard: confirmed_heard,
                    silence_ms: reported_silence_ms(confirmed_heard, &tracker),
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
        let mut emitted = false;
        let new_open = tracker.open_pcm.len().saturating_sub(tracker.last_live_len);
        if !falling_behind && tracker.in_utterance && new_open >= LIVE_STEP_SAMPLES {
            let run_len = tracker.open_pcm.len();
            match recognizer.transcribe_segment(&tracker.open_pcm, &live_abort) {
                Ok(raw_text) => {
                    tracker.last_live_len = run_len;
                    let calm = calm_open_text(&raw_text);
                    if !calm.is_empty() {
                        confirmed_heard = true;
                        open_text = calm;
                    }
                    tracker.samples_since_emit = 0;
                    emitted = true;
                    if !emit_update(
                        &shared,
                        &cancel_flag,
                        callback,
                        Update {
                            fixed: fixed.clone(),
                            open: open_text.clone(),
                            level: tracker.last_level,
                            heard: confirmed_heard,
                            silence_ms: reported_silence_ms(confirmed_heard, &tracker),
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
                callback,
                Update {
                    fixed: fixed.clone(),
                    open: open_text.clone(),
                    level: tracker.last_level,
                    heard: confirmed_heard,
                    silence_ms: reported_silence_ms(confirmed_heard, &tracker),
                },
            ) {
                break Err(Error::Cancelled);
            }
        }
    };

    // Release all session-local audio buffers before exiting so memory returns to the allocator.
    drop(tracker);
    drop(pending_cuts);
    drop(local_in);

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

        // Main thread holds ui_lock while worker enters the callback and blocks on ui_lock.
        let ui_guard = ui_lock.lock().unwrap();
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
}
