use std::sync::Arc;
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

use windows::Win32::Foundation::{E_ACCESSDENIED, ERROR_NOT_FOUND};
use windows::Win32::Media::Audio::{
    AUDCLNT_BUFFERFLAGS_SILENT, AUDCLNT_E_DEVICE_IN_USE, AUDCLNT_E_DEVICE_INVALIDATED,
    AUDCLNT_E_ENDPOINT_CREATE_FAILED, AUDCLNT_SHAREMODE_SHARED,
    AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM, AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
    IAudioCaptureClient, IAudioClient, IMMDevice, IMMDeviceEnumerator, MMDeviceEnumerator,
    WAVE_FORMAT_PCM, WAVEFORMATEX, eCapture, eCommunications, eConsole,
};
use windows::Win32::System::Com::{
    CLSCTX_ALL, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoUninitialize,
};
use windows::core::Error as WinError;

use crate::mic::{AudioChunk, MicError, PendingMic, SAMPLE_RATE, StopSignal};

const BUFFER_DURATION_100NS: i64 = 2_000_000; // 200 ms
const MAX_PACKETS_PER_DRAIN: usize = 64;

struct ComGuard(bool);

impl ComGuard {
    fn init() -> Result<Self, MicError> {
        // SAFETY: Initializing COM on this newly spawned capture thread with COINIT_MULTITHREADED
        // and null reserved pointer has no pointer preconditions.
        let hr = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
        if hr.is_ok() {
            Ok(Self(true))
        } else {
            // RPC_E_CHANGED_MODE (0x80010106) means COM is already initialized on this thread;
            // we must not call CoUninitialize in that case.
            const RPC_E_CHANGED_MODE: i32 = 0x8001_0106_u32 as i32;
            if hr.0 == RPC_E_CHANGED_MODE {
                Ok(Self(false))
            } else {
                Err(MicError::Failed)
            }
        }
    }
}

impl Drop for ComGuard {
    fn drop(&mut self) {
        if self.0 {
            // SAFETY: Paired 1-to-1 with a successful CoInitializeEx on this same thread,
            // and all COM interface objects are dropped before this guard drops.
            unsafe { CoUninitialize() };
        }
    }
}

fn map_open_error(err: WinError) -> MicError {
    let code = err.code();
    if code == E_ACCESSDENIED {
        MicError::NoPermission
    } else if code == ERROR_NOT_FOUND.to_hresult()
        || code == AUDCLNT_E_DEVICE_INVALIDATED
        || code == AUDCLNT_E_ENDPOINT_CREATE_FAILED
        || code == AUDCLNT_E_DEVICE_IN_USE
    {
        MicError::NoMicrophone
    } else {
        MicError::Failed
    }
}

pub fn start_open_mic() -> Result<PendingMic, MicError> {
    let (ready_tx, ready_rx) = mpsc::sync_channel::<Result<(), MicError>>(1);
    let (audio_tx, audio_rx) = mpsc::channel::<AudioChunk>();
    let (done_tx, done_rx) = mpsc::sync_channel::<()>(1);
    let stop = StopSignal::new();
    let stop_w = Arc::clone(&stop);

    thread::Builder::new()
        .name("keytao-voice-wasapi".into())
        .spawn(move || {
            capture_thread(ready_tx, audio_tx, stop_w, done_tx);
        })
        .map_err(|_| MicError::Failed)?;

    Ok(PendingMic::new(ready_rx, audio_rx, stop, done_rx))
}

enum DrainOutcome {
    Ok,
    ChannelClosed,
    DeviceLost,
}

fn drain_wasapi_packets(
    capture: &IAudioCaptureClient,
    audio_tx: &mpsc::Sender<AudioChunk>,
    stop_if_cancel: Option<&StopSignal>,
) -> DrainOutcome {
    for _ in 0..MAX_PACKETS_PER_DRAIN {
        if stop_if_cancel.is_some_and(StopSignal::is_cancel) {
            return DrainOutcome::Ok;
        }
        // SAFETY: `capture` is a live IAudioCaptureClient bound to `client`.
        let packet_frames = match unsafe { capture.GetNextPacketSize() } {
            Ok(0) => return DrainOutcome::Ok,
            Ok(n) => n,
            Err(_) => return DrainOutcome::DeviceLost,
        };
        if packet_frames == 0 {
            return DrainOutcome::Ok;
        }

        let mut data_ptr: *mut u8 = std::ptr::null_mut();
        let mut num_frames: u32 = 0;
        let mut flags: u32 = 0;

        // SAFETY: Output pointers point to initialized stack locals; `capture` is valid.
        if unsafe { capture.GetBuffer(&mut data_ptr, &mut num_frames, &mut flags, None, None) }
            .is_err()
        {
            return DrainOutcome::DeviceLost;
        }

        let samples = if num_frames == 0 {
            Vec::new()
        } else if (flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32) != 0 || data_ptr.is_null() {
            vec![0i16; num_frames as usize]
        } else {
            let byte_len = (num_frames as usize) * 2;
            // SAFETY: WASAPI guarantees `data_ptr` is readable for `num_frames * nBlockAlign`
            // bytes (nBlockAlign == 2 for 16-bit mono) until `ReleaseBuffer` is called.
            let bytes = unsafe { std::slice::from_raw_parts(data_ptr, byte_len) };
            let mut pcm = Vec::with_capacity(num_frames as usize);
            for &pair in bytes.as_chunks::<2>().0 {
                pcm.push(i16::from_le_bytes(pair));
            }
            pcm
        };

        // SAFETY: Releases the exact `num_frames` buffer acquired by the matching `GetBuffer`.
        if unsafe { capture.ReleaseBuffer(num_frames) }.is_err() {
            return DrainOutcome::DeviceLost;
        }

        if !samples.is_empty() && audio_tx.send(AudioChunk::Samples(samples)).is_err() {
            return DrainOutcome::ChannelClosed;
        }
    }
    DrainOutcome::Ok
}

fn capture_thread(
    ready_tx: mpsc::SyncSender<Result<(), MicError>>,
    audio_tx: mpsc::Sender<AudioChunk>,
    stop: Arc<StopSignal>,
    done_tx: mpsc::SyncSender<()>,
) {
    // Bound first so it is dropped last (after COM objects and CoUninitialize).
    let _done = done_tx;

    let _com = match ComGuard::init() {
        Ok(g) => g,
        Err(e) => {
            let _ = ready_tx.send(Err(e));
            return;
        }
    };

    let (client, capture) = match open_wasapi_client() {
        Ok(pair) => pair,
        Err(e) => {
            let _ = ready_tx.send(Err(e));
            return;
        }
    };

    // SAFETY: `client` was successfully initialized above; Start begins capturing packets.
    if let Err(e) = unsafe { client.Start() } {
        let _ = ready_tx.send(Err(map_open_error(e)));
        return;
    }

    if stop.is_stopped() || ready_tx.send(Ok(())).is_err() {
        // SAFETY: `client` is started and owned exclusively on this thread.
        let _ = unsafe { client.Stop() };
        return;
    }

    let mut device_lost = false;
    while !stop.is_stopped() {
        // SAFETY: `capture` is a live IAudioCaptureClient bound to the started `client`.
        let packet_frames = match unsafe { capture.GetNextPacketSize() } {
            Ok(n) => n,
            Err(_) => {
                device_lost = true;
                break;
            }
        };

        if packet_frames == 0 {
            thread::sleep(Duration::from_millis(10));
            continue;
        }

        match drain_wasapi_packets(&capture, &audio_tx, Some(&stop)) {
            DrainOutcome::Ok => {}
            DrainOutcome::ChannelClosed => break,
            DrainOutcome::DeviceLost => {
                device_lost = true;
                break;
            }
        }
    }

    // SAFETY: `client` is owned exclusively on this thread and stopped before draining remaining
    // packets or dropping COM objects.
    let _ = unsafe { client.Stop() };

    if device_lost {
        let _ = audio_tx.send(AudioChunk::DeviceLost);
    } else if stop.finish_at().is_some() {
        // Drain every packet still buffered in the 200 ms WASAPI endpoint buffer after Stop().
        let _ = drain_wasapi_packets(&capture, &audio_tx, None);
    }
}

fn open_wasapi_client() -> Result<(IAudioClient, IAudioCaptureClient), MicError> {
    // SAFETY: COM is initialized on this thread; `MMDeviceEnumerator` is a valid CLSID.
    let enumerator: IMMDeviceEnumerator =
        unsafe { CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL) }
            .map_err(map_open_error)?;

    // SAFETY: `enumerator` is a valid COM interface; try communications endpoint then console.
    let device: IMMDevice = match unsafe {
        enumerator.GetDefaultAudioEndpoint(eCapture, eCommunications)
    } {
        Ok(d) => d,
        Err(first_err) => {
            if first_err.code() == E_ACCESSDENIED {
                return Err(MicError::NoPermission);
            }
            // SAFETY: `enumerator` is valid on this thread.
            unsafe { enumerator.GetDefaultAudioEndpoint(eCapture, eConsole) }
                .map_err(map_open_error)?
        }
    };

    // SAFETY: `device` is a valid IMMDevice; activating `IAudioClient` with null params is valid.
    let client: IAudioClient =
        unsafe { device.Activate(CLSCTX_ALL, None) }.map_err(map_open_error)?;

    let format = WAVEFORMATEX {
        wFormatTag: WAVE_FORMAT_PCM as u16,
        nChannels: 1,
        nSamplesPerSec: SAMPLE_RATE,
        nAvgBytesPerSec: SAMPLE_RATE * 2,
        nBlockAlign: 2,
        wBitsPerSample: 16,
        cbSize: 0,
    };
    let flags = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;

    // SAFETY: `client` is valid and `&format` points to an initialized `WAVEFORMATEX`.
    unsafe {
        client.Initialize(
            AUDCLNT_SHAREMODE_SHARED,
            flags,
            BUFFER_DURATION_100NS,
            0,
            &format,
            None,
        )
    }
    .map_err(map_open_error)?;

    // SAFETY: `client` is initialized; `GetService` queries `IAudioCaptureClient`.
    let capture: IAudioCaptureClient =
        unsafe { client.GetService() }.map_err(map_open_error)?;

    Ok((client, capture))
}
