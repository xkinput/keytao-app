use std::ffi::{CStr, CString, c_char, c_void};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;

use crate::engine::{Recognizer, simd_variant};
use crate::gguf::check_model;
use crate::session::{Session, Update};

/// Opaque recognizer handle for C / Swift / Objective-C callers (e.g. iOS staticlib).
pub struct KeytaoSpeechRecognizer {
    inner: Mutex<RecognizerSlot>,
    cancel_flag: AtomicBool,
}

enum RecognizerSlot {
    Idle(Recognizer),
    Streaming(Session),
    Empty,
}

/// Update struct passed to the C callback on the worker thread.
#[repr(C)]
pub struct KeytaoSpeechUpdate {
    pub fixed: *const c_char,
    pub open: *const c_char,
    pub level: f32,
    pub heard: bool,
    pub silence_ms: u32,
}

/// Callback type invoked from the session's worker thread.
pub type KeytaoSpeechUpdateCallback =
    Option<unsafe extern "C" fn(update: *const KeytaoSpeechUpdate, user_data: *mut c_void)>;

fn write_err(err_buf: *mut c_char, err_cap: usize, msg: &str) {
    if err_buf.is_null() || err_cap == 0 {
        return;
    }
    let bytes = msg.as_bytes();
    let n = bytes.len().min(err_cap - 1);
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), err_buf.cast::<u8>(), n);
        *err_buf.add(n) = 0;
    }
}

fn cstr_to_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().ok()
}

fn alloc_c_string(s: &str) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new(s.replace('\0', "")).unwrap())
        .into_raw()
}

/// Frees a string returned by `keytao_speech_*` functions.
///
/// # Safety
/// `s` must be null or a pointer previously returned by this crate and not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_string_free(s: *mut c_char) {
    if !s.is_null() {
        unsafe {
            drop(CString::from_raw(s));
        }
    }
}

/// Returns the active SIMD path name (static string; do not free).
#[unsafe(no_mangle)]
pub extern "C" fn keytao_speech_simd_variant() -> *const c_char {
    // SAFETY: simd_variant() originates from a static NUL-terminated C string.
    let s = simd_variant();
    s.as_ptr().cast()
}

/// Validates a model header. On success returns a newly allocated structure_id string (caller
/// frees with `keytao_speech_string_free`). On error returns NULL and writes `err_buf`.
///
/// # Safety
/// `path` must be a valid NUL-terminated UTF-8 C string. If `err_buf` is non-null it must
/// point to at least `err_cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_check_model(
    path: *const c_char,
    err_buf: *mut c_char,
    err_cap: usize,
) -> *mut c_char {
    let Some(path_str) = cstr_to_str(path) else {
        write_err(err_buf, err_cap, "invalid UTF-8 or null model path");
        return std::ptr::null_mut();
    };
    match check_model(Path::new(path_str)) {
        Ok(info) => alloc_c_string(&info.structure_id),
        Err(e) => {
            write_err(err_buf, err_cap, &e.to_string());
            std::ptr::null_mut()
        }
    }
}

/// Opens a SenseVoice recognizer from a model path. Returns NULL on error.
///
/// # Safety
/// `path` must be a valid NUL-terminated UTF-8 C string. If `err_buf` is non-null it must
/// point to at least `err_cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_open(
    path: *const c_char,
    err_buf: *mut c_char,
    err_cap: usize,
) -> *mut KeytaoSpeechRecognizer {
    let Some(path_str) = cstr_to_str(path) else {
        write_err(err_buf, err_cap, "invalid UTF-8 or null model path");
        return std::ptr::null_mut();
    };
    match Recognizer::open(Path::new(path_str)) {
        Ok(rec) => Box::into_raw(Box::new(KeytaoSpeechRecognizer {
            inner: Mutex::new(RecognizerSlot::Idle(rec)),
            cancel_flag: AtomicBool::new(false),
        })),
        Err(e) => {
            write_err(err_buf, err_cap, &e.to_string());
            std::ptr::null_mut()
        }
    }
}

/// Transcribes a complete 16 kHz mono PCM16 buffer. Caller frees returned string.
///
/// # Safety
/// `handle` must be a live handle returned by `keytao_speech_open`. When `len > 0`, `samples`
/// must point to `len` readable `i16` values.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_transcribe(
    handle: *mut KeytaoSpeechRecognizer,
    samples: *const i16,
    len: usize,
    err_buf: *mut c_char,
    err_cap: usize,
) -> *mut c_char {
    if handle.is_null() {
        write_err(err_buf, err_cap, "null recognizer handle");
        return std::ptr::null_mut();
    }
    let rec = unsafe { &*handle };
    rec.cancel_flag.store(false, Ordering::Relaxed);
    let slice = if len == 0 || samples.is_null() {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(samples, len) }
    };
    let mut guard = rec.inner.lock().unwrap();
    let RecognizerSlot::Idle(ref mut engine) = *guard else {
        write_err(err_buf, err_cap, "recognizer is busy in an active streaming session");
        return std::ptr::null_mut();
    };
    match engine.transcribe(slice, &rec.cancel_flag) {
        Ok(text) => alloc_c_string(&text),
        Err(e) => {
            write_err(err_buf, err_cap, &e.to_string());
            std::ptr::null_mut()
        }
    }
}

/// Starts a streaming dictation session on `handle`. Returns 0 on success, non-zero on error.
///
/// # Safety
/// `handle` must be a live handle returned by `keytao_speech_open`. `user_data` must remain
/// valid until `keytao_speech_session_finish`, `keytao_speech_cancel`, or `keytao_speech_close`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_session_start(
    handle: *mut KeytaoSpeechRecognizer,
    callback: KeytaoSpeechUpdateCallback,
    user_data: *mut c_void,
    err_buf: *mut c_char,
    err_cap: usize,
) -> i32 {
    if handle.is_null() {
        write_err(err_buf, err_cap, "null recognizer handle");
        return -1;
    }
    let rec = unsafe { &*handle };
    let mut guard = rec.inner.lock().unwrap();
    let prev = std::mem::replace(&mut *guard, RecognizerSlot::Empty);
    let engine = match prev {
        RecognizerSlot::Idle(engine) => engine,
        RecognizerSlot::Streaming(session) => {
            session.cancel();
            session.into_recognizer()
        }
        RecognizerSlot::Empty => {
            write_err(err_buf, err_cap, "recognizer handle is closed");
            return -1;
        }
    };
    let ud = user_data as usize;
    let session = match callback {
        Some(cb) => Session::with_callback(engine, move |u: Update| {
            let c_fixed = CString::new(u.fixed.replace('\0', "")).unwrap_or_default();
            let c_open = CString::new(u.open.replace('\0', "")).unwrap_or_default();
            let raw = KeytaoSpeechUpdate {
                fixed: c_fixed.as_ptr(),
                open: c_open.as_ptr(),
                level: u.level,
                heard: u.heard,
                silence_ms: u.silence_ms,
            };
            unsafe { cb(&raw, ud as *mut c_void) };
        }),
        None => Session::new(engine),
    };
    *guard = RecognizerSlot::Streaming(session);
    0
}

/// Pushes 16 kHz mono PCM16 audio into an active streaming session. Never blocks on inference.
///
/// # Safety
/// `handle` must be a live handle returned by `keytao_speech_open`. When `len > 0`, `samples`
/// must point to `len` readable `i16` values.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_session_push(
    handle: *mut KeytaoSpeechRecognizer,
    samples: *const i16,
    len: usize,
) {
    if handle.is_null() || samples.is_null() || len == 0 {
        return;
    }
    let rec = unsafe { &*handle };
    let slice = unsafe { std::slice::from_raw_parts(samples, len) };
    let guard = rec.inner.lock().unwrap();
    if let RecognizerSlot::Streaming(ref session) = *guard {
        session.push(slice);
    }
}

/// Finishes the active streaming session and returns the final text (caller frees string).
///
/// # Safety
/// `handle` must be a live handle returned by `keytao_speech_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_session_finish(
    handle: *mut KeytaoSpeechRecognizer,
    err_buf: *mut c_char,
    err_cap: usize,
) -> *mut c_char {
    if handle.is_null() {
        write_err(err_buf, err_cap, "null recognizer handle");
        return std::ptr::null_mut();
    }
    let rec = unsafe { &*handle };
    let mut session = {
        let mut guard = rec.inner.lock().unwrap();
        match std::mem::replace(&mut *guard, RecognizerSlot::Empty) {
            RecognizerSlot::Streaming(s) => s,
            other => {
                *guard = other;
                write_err(err_buf, err_cap, "no active streaming session");
                return std::ptr::null_mut();
            }
        }
    };
    let result = session.finish();
    let engine = session.into_recognizer();
    {
        let mut guard = rec.inner.lock().unwrap();
        *guard = RecognizerSlot::Idle(engine);
    }
    match result {
        Ok(text) => alloc_c_string(&text),
        Err(e) => {
            write_err(err_buf, err_cap, &e.to_string());
            std::ptr::null_mut()
        }
    }
}

/// Cancels either an active `transcribe` call or an active streaming session.
///
/// # Safety
/// `handle` must be null or a live handle returned by `keytao_speech_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_cancel(handle: *mut KeytaoSpeechRecognizer) {
    if handle.is_null() {
        return;
    }
    let rec = unsafe { &*handle };
    rec.cancel_flag.store(true, Ordering::Relaxed);
    let session_opt = {
        let mut guard = rec.inner.lock().unwrap();
        if let RecognizerSlot::Streaming(ref session) = *guard {
            session.cancel();
            if let RecognizerSlot::Streaming(s) = std::mem::replace(&mut *guard, RecognizerSlot::Empty) {
                Some(s)
            } else {
                None
            }
        } else {
            None
        }
    };
    if let Some(session) = session_opt {
        let engine = session.into_recognizer();
        let mut guard = rec.inner.lock().unwrap();
        *guard = RecognizerSlot::Idle(engine);
    }
}

/// Closes and frees the recognizer handle.
///
/// # Safety
/// `handle` must be null or a live handle returned by `keytao_speech_open` and must not be
/// used after this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_close(handle: *mut KeytaoSpeechRecognizer) {
    if handle.is_null() {
        return;
    }
    unsafe {
        keytao_speech_cancel(handle);
        drop(Box::from_raw(handle));
    }
}
