use std::ffi::{CString, c_char, c_int, c_void};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::thread;

use crate::mic::{AudioChunk, AudioStream, CHUNK_SAMPLES, MicError, SAMPLE_RATE};

const PA_SAMPLE_S16LE: c_int = 3;
const PA_STREAM_RECORD: c_int = 2;
const PA_ERR_ACCESS: c_int = 1;
const PULSE_SIMPLE_SONAME: &str = "libpulse-simple.so.0";

#[repr(C)]
struct PaSimple {
    _private: [u8; 0],
}

#[repr(C)]
struct PaSampleSpec {
    format: c_int,
    rate: u32,
    channels: u8,
}

#[repr(C)]
struct PaBufferAttr {
    maxlength: u32,
    tlength: u32,
    prebuf: u32,
    minreq: u32,
    fragsize: u32,
}

type PaSimpleNewFn = unsafe extern "C" fn(
    server: *const c_char,
    name: *const c_char,
    dir: c_int,
    dev: *const c_char,
    stream_name: *const c_char,
    ss: *const PaSampleSpec,
    map: *const c_void,
    attr: *const PaBufferAttr,
    error: *mut c_int,
) -> *mut PaSimple;

type PaSimpleReadFn =
    unsafe extern "C" fn(s: *mut PaSimple, data: *mut c_void, bytes: usize, error: *mut c_int) -> c_int;

type PaSimpleFreeFn = unsafe extern "C" fn(s: *mut PaSimple);

struct PulseLib {
    handle: *mut c_void,
    new_fn: PaSimpleNewFn,
    read_fn: PaSimpleReadFn,
    free_fn: PaSimpleFreeFn,
}

impl PulseLib {
    fn load() -> Result<Self, MicError> {
        let mut handle: *mut c_void = std::ptr::null_mut();

        if let Some(env_path) = std::env::var_os("KEYTAO_PULSE_SIMPLE")
            && Path::new(&env_path).is_absolute()
            && let Ok(c_path) = CString::new(env_path.as_bytes())
        {
            // SAFETY: `c_path` is a valid NUL-terminated path string; RTLD_LAZY | RTLD_LOCAL
            // loads the shared object without polluting global symbol resolution.
            handle = unsafe { libc::dlopen(c_path.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL) };
        }

        if handle.is_null() {
            let soname = CString::new(PULSE_SIMPLE_SONAME).map_err(|_| MicError::NoMicrophone)?;
            // SAFETY: `soname` is a valid NUL-terminated library name.
            handle = unsafe { libc::dlopen(soname.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL) };
        }

        if handle.is_null() {
            return Err(MicError::NoMicrophone);
        }

        let new_sym = load_symbol(handle, b"pa_simple_new\0");
        let read_sym = load_symbol(handle, b"pa_simple_read\0");
        let free_sym = load_symbol(handle, b"pa_simple_free\0");

        let (Some(new_ptr), Some(read_ptr), Some(free_ptr)) = (new_sym, read_sym, free_sym) else {
            // SAFETY: `handle` is non-null from `dlopen` and has not been closed yet.
            unsafe { libc::dlclose(handle) };
            return Err(MicError::NoMicrophone);
        };

        // SAFETY: `dlsym` returned non-null function pointers from `libpulse-simple.so.0`
        // matching the stable PulseAudio C ABI signatures declared above.
        let new_fn: PaSimpleNewFn = unsafe { std::mem::transmute(new_ptr) };
        let read_fn: PaSimpleReadFn = unsafe { std::mem::transmute(read_ptr) };
        let free_fn: PaSimpleFreeFn = unsafe { std::mem::transmute(free_ptr) };

        Ok(Self {
            handle,
            new_fn,
            read_fn,
            free_fn,
        })
    }
}

impl Drop for PulseLib {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            // SAFETY: `self.handle` was opened by `dlopen` and all `PaSimple` handles created
            // from it are freed before `PulseLib` drops.
            unsafe { libc::dlclose(self.handle) };
            self.handle = std::ptr::null_mut();
        }
    }
}

fn load_symbol(handle: *mut c_void, name_nul: &[u8]) -> Option<*mut c_void> {
    // SAFETY: `handle` is a valid `dlopen` handle and `name_nul` is NUL-terminated ASCII.
    let ptr = unsafe { libc::dlsym(handle, name_nul.as_ptr().cast()) };
    if ptr.is_null() { None } else { Some(ptr) }
}

pub fn open_mic() -> Result<AudioStream, MicError> {
    let (ready_tx, ready_rx) = mpsc::sync_channel::<Result<(), MicError>>(1);
    let (audio_tx, audio_rx) = mpsc::channel::<AudioChunk>();
    let stop = Arc::new(AtomicBool::new(false));
    let stop_w = Arc::clone(&stop);

    let handle = thread::Builder::new()
        .name("keytao-voice-pulse".into())
        .spawn(move || {
            capture_thread(ready_tx, audio_tx, stop_w);
        })
        .map_err(|_| MicError::Failed)?;

    match ready_rx.recv() {
        Ok(Ok(())) => Ok(AudioStream::new(audio_rx, stop, handle)),
        Ok(Err(e)) => {
            let _ = handle.join();
            Err(e)
        }
        Err(_) => {
            let _ = handle.join();
            Err(MicError::Failed)
        }
    }
}

fn capture_thread(
    ready_tx: mpsc::SyncSender<Result<(), MicError>>,
    audio_tx: mpsc::Sender<AudioChunk>,
    stop: Arc<AtomicBool>,
) {
    let lib = match PulseLib::load() {
        Ok(l) => l,
        Err(e) => {
            let _ = ready_tx.send(Err(e));
            return;
        }
    };

    let spec = PaSampleSpec {
        format: PA_SAMPLE_S16LE,
        rate: SAMPLE_RATE,
        channels: 1,
    };
    let frag_bytes = (CHUNK_SAMPLES * 2) as u32;
    let attr = PaBufferAttr {
        maxlength: u32::MAX,
        tlength: u32::MAX,
        prebuf: u32::MAX,
        minreq: u32::MAX,
        fragsize: frag_bytes,
    };
    let app_name = c"keytao-voice";
    let stream_name = c"dictation";
    let mut err: c_int = 0;

    // SAFETY: All pointers reference valid C strings or initialized stack structs;
    // null pointers for server/dev/map select the default PulseAudio/PipeWire capture source.
    let stream = unsafe {
        (lib.new_fn)(
            std::ptr::null(),
            app_name.as_ptr(),
            PA_STREAM_RECORD,
            std::ptr::null(),
            stream_name.as_ptr(),
            &spec,
            std::ptr::null(),
            &attr,
            &mut err,
        )
    };

    if stream.is_null() {
        let mic_err = if err == PA_ERR_ACCESS {
            MicError::NoPermission
        } else {
            MicError::NoMicrophone
        };
        let _ = ready_tx.send(Err(mic_err));
        return;
    }

    if ready_tx.send(Ok(())).is_err() {
        // SAFETY: `stream` is non-null and owned solely by this thread; freed before `lib` drops.
        unsafe { (lib.free_fn)(stream) };
        return;
    }

    let mut buf = vec![0u8; CHUNK_SAMPLES * 2];
    while !stop.load(Ordering::Acquire) {
        let mut read_err: c_int = 0;
        // SAFETY: `stream` is valid and `buf` is writable for `buf.len()` bytes.
        let rc = unsafe { (lib.read_fn)(stream, buf.as_mut_ptr().cast(), buf.len(), &mut read_err) };
        if rc < 0 {
            let _ = audio_tx.send(AudioChunk::DeviceLost);
            break;
        }
        let mut samples = Vec::with_capacity(CHUNK_SAMPLES);
        for &pair in buf.as_chunks::<2>().0 {
            samples.push(i16::from_le_bytes(pair));
        }
        if audio_tx.send(AudioChunk::Samples(samples)).is_err() {
            break;
        }
    }

    // SAFETY: `stream` is non-null, no longer read, and freed before `lib` is `dlclose`d on drop.
    unsafe { (lib.free_fn)(stream) };
}
