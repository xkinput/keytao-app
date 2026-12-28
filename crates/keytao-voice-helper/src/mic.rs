use std::fs;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

#[cfg(target_os = "linux")]
#[path = "mic_linux.rs"]
mod platform;

#[cfg(windows)]
#[path = "mic_windows.rs"]
mod platform;

pub const SAMPLE_RATE: u32 = 16_000;
pub const CHUNK_SAMPLES: usize = 320; // 20 ms at 16 kHz

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(not(any(windows, target_os = "linux")), allow(dead_code))]
pub enum MicError {
    NoPermission,
    NoMicrophone,
    Failed,
}

#[cfg_attr(not(any(windows, target_os = "linux")), allow(dead_code))]
pub enum AudioChunk {
    Samples(Vec<i16>),
    DeviceLost,
}

pub struct AudioStream {
    pub rx: Receiver<AudioChunk>,
    stop: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
}

impl AudioStream {
    pub(crate) fn new(
        rx: Receiver<AudioChunk>,
        stop: Arc<AtomicBool>,
        handle: JoinHandle<()>,
    ) -> Self {
        Self {
            rx,
            stop,
            handle: Some(handle),
        }
    }
}

impl Drop for AudioStream {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

pub fn open_audio(wav_override: Option<&Path>) -> Result<AudioStream, MicError> {
    if let Some(path) = wav_override {
        return open_wav_stream(path);
    }

    #[cfg(any(windows, target_os = "linux"))]
    {
        platform::open_mic()
    }

    #[cfg(not(any(windows, target_os = "linux")))]
    {
        // macOS records inside the input method and streams PCM via stdin (`mic: false`).
        Err(MicError::NoMicrophone)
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

fn open_wav_stream(path: &Path) -> Result<AudioStream, MicError> {
    let samples = read_wav_pcm16(path)?;
    let (tx, rx) = mpsc::channel();
    let stop = Arc::new(AtomicBool::new(false));
    let stop_w = Arc::clone(&stop);

    let handle = thread::Builder::new()
        .name("keytao-voice-wav".into())
        .spawn(move || {
            let start = Instant::now();
            let mut chunk_index: u64 = 0;
            let mut offset = 0usize;

            while !stop_w.load(Ordering::Acquire) {
                let chunk = if offset < samples.len() {
                    let end = (offset + CHUNK_SAMPLES).min(samples.len());
                    let mut buf = Vec::with_capacity(CHUNK_SAMPLES);
                    buf.extend_from_slice(&samples[offset..end]);
                    if buf.len() < CHUNK_SAMPLES {
                        buf.resize(CHUNK_SAMPLES, 0);
                    }
                    offset = end;
                    buf
                } else {
                    // Continue streaming quiet room silence after EOF so natural 2 s / 6 s
                    // pause rules trigger identically to a live microphone.
                    vec![0i16; CHUNK_SAMPLES]
                };

                if tx.send(AudioChunk::Samples(chunk)).is_err() {
                    break;
                }

                chunk_index += 1;
                let next_tick = start + Duration::from_millis(chunk_index * 20);
                while !stop_w.load(Ordering::Acquire) {
                    let now = Instant::now();
                    if now >= next_tick {
                        break;
                    }
                    let wait = (next_tick - now).min(Duration::from_millis(10));
                    thread::sleep(wait);
                }
            }
        })
        .map_err(|_| MicError::Failed)?;

    Ok(AudioStream::new(rx, stop, handle))
}
