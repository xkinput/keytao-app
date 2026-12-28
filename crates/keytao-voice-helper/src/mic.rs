use std::fs;
use std::path::Path;
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, TryRecvError};
use std::sync::{Arc, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

#[cfg(unix)]
#[path = "mic_linux.rs"]
pub(crate) mod mic_linux;

#[cfg(windows)]
#[path = "mic_windows.rs"]
mod platform;

pub const SAMPLE_RATE: u32 = 16_000;
pub const CHUNK_SAMPLES: usize = 320; // 20 ms at 16 kHz

const STOP_RUNNING: u8 = 0;
const STOP_CANCEL: u8 = 1;
const STOP_FINISH: u8 = 2;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MicError {
    NoPermission,
    NoMicrophone,
    Failed,
}

pub enum AudioChunk {
    Samples(Vec<i16>),
    DeviceLost,
}

pub(crate) struct StopSignal {
    mode: AtomicU8,
    finish_at: OnceLock<Instant>,
}

impl StopSignal {
    pub(crate) fn new() -> Arc<Self> {
        Arc::new(Self {
            mode: AtomicU8::new(STOP_RUNNING),
            finish_at: OnceLock::new(),
        })
    }

    pub(crate) fn request_cancel(&self) {
        self.mode.store(STOP_CANCEL, Ordering::Release);
    }

    pub(crate) fn request_finish(&self) -> Instant {
        let now = Instant::now();
        let _ = self.finish_at.set(now);
        self.mode.store(STOP_FINISH, Ordering::Release);
        *self.finish_at.get().unwrap()
    }

    pub(crate) fn is_stopped(&self) -> bool {
        self.mode.load(Ordering::Acquire) != STOP_RUNNING
    }

    pub(crate) fn is_cancel(&self) -> bool {
        self.mode.load(Ordering::Acquire) == STOP_CANCEL
    }

    pub(crate) fn finish_at(&self) -> Option<Instant> {
        if self.mode.load(Ordering::Acquire) == STOP_FINISH {
            self.finish_at.get().copied()
        } else {
            None
        }
    }
}

pub struct AudioStream {
    pub rx: Receiver<AudioChunk>,
    stop: Arc<StopSignal>,
    done_rx: Option<Receiver<()>>,
}

impl AudioStream {
    pub(crate) fn new(
        rx: Receiver<AudioChunk>,
        stop: Arc<StopSignal>,
        done_rx: Receiver<()>,
    ) -> Self {
        Self {
            rx,
            stop,
            done_rx: Some(done_rx),
        }
    }

    pub fn request_cancel(&self) {
        self.stop.request_cancel();
    }

    pub fn request_finish(&self) {
        let _ = self.stop.request_finish();
    }

    /// Waits up to `timeout` for the capture thread to close the microphone and exit.
    /// Returns `true` if closed cleanly, `false` if the capture thread is still hung.
    pub fn close(mut self, timeout: Duration) -> bool {
        if !self.stop.is_stopped() {
            self.stop.request_cancel();
        }
        match self.done_rx.take() {
            None => true,
            Some(done_rx) => !matches!(done_rx.recv_timeout(timeout), Err(RecvTimeoutError::Timeout)),
        }
    }
}

impl Drop for AudioStream {
    fn drop(&mut self) {
        if let Some(done_rx) = self.done_rx.take() {
            if !self.stop.is_stopped() {
                self.stop.request_cancel();
            }
            let _ = done_rx.recv_timeout(Duration::from_millis(200));
        }
    }
}

pub struct PendingMic {
    ready_rx: Option<Receiver<Result<(), MicError>>>,
    audio_rx: Option<Receiver<AudioChunk>>,
    stop: Arc<StopSignal>,
    done_rx: Option<Receiver<()>>,
}

impl PendingMic {
    pub(crate) fn new(
        ready_rx: Receiver<Result<(), MicError>>,
        audio_rx: Receiver<AudioChunk>,
        stop: Arc<StopSignal>,
        done_rx: Receiver<()>,
    ) -> Self {
        Self {
            ready_rx: Some(ready_rx),
            audio_rx: Some(audio_rx),
            stop,
            done_rx: Some(done_rx),
        }
    }

    pub(crate) fn ready(
        audio_rx: Receiver<AudioChunk>,
        stop: Arc<StopSignal>,
        done_rx: Receiver<()>,
    ) -> Self {
        let (rtx, rrx) = mpsc::sync_channel(1);
        let _ = rtx.send(Ok(()));
        Self::new(rrx, audio_rx, stop, done_rx)
    }

    pub fn try_ready(&mut self) -> Option<Result<AudioStream, MicError>> {
        let res = self.ready_rx.as_ref()?.try_recv();
        match res {
            Ok(Ok(())) => {
                self.ready_rx = None;
                let rx = self.audio_rx.take()?;
                let done_rx = self.done_rx.take()?;
                Some(Ok(AudioStream::new(rx, Arc::clone(&self.stop), done_rx)))
            }
            Ok(Err(e)) => {
                self.ready_rx = None;
                Some(Err(e))
            }
            Err(TryRecvError::Empty) => None,
            Err(TryRecvError::Disconnected) => {
                self.ready_rx = None;
                Some(Err(MicError::Failed))
            }
        }
    }

    /// Cancels an in-progress open and waits up to `timeout` for the thread to exit.
    /// Returns `true` if exited cleanly, `false` if still hung inside a C/OS call.
    pub fn cancel_and_wait(mut self, timeout: Duration) -> bool {
        self.stop.request_cancel();
        self.ready_rx = None;
        self.audio_rx = None;
        match self.done_rx.take() {
            None => true,
            Some(done_rx) => !matches!(done_rx.recv_timeout(timeout), Err(RecvTimeoutError::Timeout)),
        }
    }

    #[cfg(test)]
    pub fn wait_timeout(mut self, timeout: Duration) -> Result<AudioStream, (MicError, bool)> {
        let ready_rx = self.ready_rx.take().unwrap();
        match ready_rx.recv_timeout(timeout) {
            Ok(Ok(())) => {
                let rx = self.audio_rx.take().unwrap();
                let done_rx = self.done_rx.take().unwrap();
                Ok(AudioStream::new(rx, Arc::clone(&self.stop), done_rx))
            }
            Ok(Err(e)) => {
                let closed = self.cancel_and_wait(Duration::from_millis(200));
                Err((e, !closed))
            }
            Err(RecvTimeoutError::Timeout) => {
                let closed = self.cancel_and_wait(Duration::from_millis(50));
                Err((MicError::NoMicrophone, !closed))
            }
            Err(RecvTimeoutError::Disconnected) => {
                let closed = self.cancel_and_wait(Duration::from_millis(200));
                Err((MicError::Failed, !closed))
            }
        }
    }
}

impl Drop for PendingMic {
    fn drop(&mut self) {
        if let Some(done_rx) = self.done_rx.take() {
            self.stop.request_cancel();
            self.ready_rx = None;
            self.audio_rx = None;
            let _ = done_rx.recv_timeout(Duration::from_millis(50));
        }
    }
}

pub fn start_open_audio(wav_override: Option<&Path>) -> Result<PendingMic, MicError> {
    if let Some(path) = wav_override {
        return open_wav_stream(path);
    }

    #[cfg(windows)]
    {
        platform::start_open_mic()
    }

    #[cfg(target_os = "linux")]
    {
        mic_linux::start_open_mic()
    }

    #[cfg(all(unix, not(target_os = "linux")))]
    {
        // macOS records inside the input method and streams PCM via stdin (`mic: false`).
        // In test mode with KEYTAO_PULSE_SIMPLE set, allow exercising `mic_linux` on macOS.
        let test_allowed =
            cfg!(test) || std::env::var("KEYTAO_VOICE_TEST").as_deref() == Ok("1");
        if test_allowed && std::env::var_os("KEYTAO_PULSE_SIMPLE").is_some() {
            mic_linux::start_open_mic()
        } else {
            Err(MicError::NoMicrophone)
        }
    }
}

/// Reads a 16 kHz mono 16-bit PCM WAV file into samples.
pub fn read_wav_pcm16(path: &Path) -> Result<Vec<i16>, MicError> {
    let bytes = fs::read(path).map_err(|_| MicError::Failed)?;
    if bytes.len() < 44 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return Err(MicError::Failed);
    }

    let mut pos = 12usize;
    let mut fmt_ok = false;
    let mut data_samples: Option<Vec<i16>> = None;

    while pos + 8 <= bytes.len() {
        let tag = &bytes[pos..pos + 4];
        let size = u32::from_le_bytes([
            bytes[pos + 4],
            bytes[pos + 5],
            bytes[pos + 6],
            bytes[pos + 7],
        ]) as usize;
        pos += 8;
        let end = pos.saturating_add(size).min(bytes.len());

        if tag == b"fmt " && end - pos >= 16 {
            let audio_fmt = u16::from_le_bytes([bytes[pos], bytes[pos + 1]]);
            let channels = u16::from_le_bytes([bytes[pos + 2], bytes[pos + 3]]);
            let sample_rate = u32::from_le_bytes([
                bytes[pos + 4],
                bytes[pos + 5],
                bytes[pos + 6],
                bytes[pos + 7],
            ]);
            let bits = u16::from_le_bytes([bytes[pos + 14], bytes[pos + 15]]);
            fmt_ok = audio_fmt == 1 && channels == 1 && sample_rate == SAMPLE_RATE && bits == 16;
        } else if tag == b"data" {
            let mut samples = Vec::with_capacity((end - pos) / 2);
            for &pair in bytes[pos..end].as_chunks::<2>().0 {
                samples.push(i16::from_le_bytes(pair));
            }
            data_samples = Some(samples);
        }

        pos = pos.saturating_add(size + (size & 1));
    }

    if !fmt_ok {
        return Err(MicError::Failed);
    }
    data_samples.ok_or(MicError::Failed)
}

fn open_wav_stream(path: &Path) -> Result<PendingMic, MicError> {
    let samples = read_wav_pcm16(path)?;
    let (tx, rx) = mpsc::channel();
    let (done_tx, done_rx) = mpsc::sync_channel::<()>(1);
    let stop = StopSignal::new();
    let stop_w = Arc::clone(&stop);

    thread::Builder::new()
        .name("keytao-voice-wav".into())
        .spawn(move || {
            let _done = done_tx;
            let start = Instant::now();
            let mut chunk_index: u64 = 0;
            let mut offset = 0usize;

            let send_next = |offset: &mut usize, chunk_index: &mut u64| -> bool {
                let chunk = if *offset < samples.len() {
                    let end = (*offset + CHUNK_SAMPLES).min(samples.len());
                    let mut buf = Vec::with_capacity(CHUNK_SAMPLES);
                    buf.extend_from_slice(&samples[*offset..end]);
                    if buf.len() < CHUNK_SAMPLES {
                        buf.resize(CHUNK_SAMPLES, 0);
                    }
                    *offset = end;
                    buf
                } else {
                    // Continue streaming quiet room silence after EOF so natural 2 s / 6 s
                    // pause rules trigger identically to a live microphone.
                    vec![0i16; CHUNK_SAMPLES]
                };
                *chunk_index += 1;
                tx.send(AudioChunk::Samples(chunk)).is_ok()
            };

            while !stop_w.is_stopped() {
                if !send_next(&mut offset, &mut chunk_index) {
                    break;
                }

                let next_tick = start + Duration::from_millis(chunk_index * 20);
                while !stop_w.is_stopped() {
                    let now = Instant::now();
                    if now >= next_tick {
                        break;
                    }
                    let wait = (next_tick - now).min(Duration::from_millis(10));
                    thread::sleep(wait);
                }
            }

            // On Finish, flush any WAV chunks covering time up to `finish_at` so trailing
            // syllables recorded up to the moment of finish are never dropped.
            if let Some(finish_at) = stop_w.finish_at() {
                let elapsed_ms = finish_at.saturating_duration_since(start).as_millis() as u64;
                let target_chunks = elapsed_ms.div_ceil(20).max(1);
                while chunk_index < target_chunks && offset < samples.len() {
                    if !send_next(&mut offset, &mut chunk_index) {
                        break;
                    }
                }
            }
        })
        .map_err(|_| MicError::Failed)?;

    Ok(PendingMic::ready(rx, stop, done_rx))
}
