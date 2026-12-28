use std::ffi::{CStr, CString, c_char, c_void};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;
use std::sync::{Arc, Mutex};

use crate::engine::simd_variant;
use crate::gguf::check_model;
use crate::handles::{self, truncate_utf8};
use crate::session::Update;

/// Opaque recognizer handle token for C / Swift / Objective-C callers (e.g. iOS staticlib).
/// Never points to heap memory; its numeric value is an integer ID in the shared handle table.
#[repr(C)]
pub struct KeytaoSpeechRecognizer {
    _private: [u8; 0],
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

/// Optional release callback invoked once per successful `keytao_speech_session_start`
/// after the last update callback has returned.
pub type KeytaoSpeechReleaseCallback = Option<unsafe extern "C" fn(user_data: *mut c_void)>;

struct ReleaseInner {
    started: bool,
    worker_done: bool,
    released: bool,
    user_data: usize,
    release: Option<unsafe extern "C" fn(*mut c_void)>,
}

impl ReleaseInner {
    fn take_if_ready(&mut self) -> Option<(usize, unsafe extern "C" fn(*mut c_void))> {
        if self.started && self.worker_done && !self.released {
            self.released = true;
            self.release.map(|rel| (self.user_data, rel))
        } else {
            None
        }
    }
}

struct ReleaseSlot(Arc<Mutex<ReleaseInner>>);

impl ReleaseSlot {
    fn new(user_data: *mut c_void, release: KeytaoSpeechReleaseCallback) -> Self {
        Self(Arc::new(Mutex::new(ReleaseInner {
            started: false,
            worker_done: false,
            released: false,
            user_data: user_data as usize,
            release,
        })))
    }

    fn worker_guard(&self) -> WorkerReleaseGuard {
        WorkerReleaseGuard(Arc::clone(&self.0))
    }

    fn mark_started(&self) {
        let to_call = {
            let mut st = self.0.lock().unwrap_or_else(|e| e.into_inner());
            st.started = true;
            st.take_if_ready()
        };
        if let Some((ud, rel)) = to_call {
            let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
                rel(ud as *mut c_void);
            }));
        }
    }
}

struct WorkerReleaseGuard(Arc<Mutex<ReleaseInner>>);

impl Drop for WorkerReleaseGuard {
    fn drop(&mut self) {
        let to_call = {
            let mut st = self.0.lock().unwrap_or_else(|e| e.into_inner());
            st.worker_done = true;
            st.take_if_ready()
        };
        if let Some((ud, rel)) = to_call {
            let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
                rel(ud as *mut c_void);
            }));
        }
    }
}

fn id_to_ptr(id: usize) -> *mut KeytaoSpeechRecognizer {
    std::ptr::without_provenance_mut(id)
}

fn ptr_to_id(ptr: *mut KeytaoSpeechRecognizer) -> usize {
    ptr.addr()
}

fn write_err(err_buf: *mut c_char, err_cap: usize, msg: &str) {
    if err_buf.is_null() || err_cap == 0 {
        return;
    }
    let trimmed = truncate_utf8(msg, err_cap - 1);
    let bytes = trimmed.as_bytes();
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), err_buf.cast::<u8>(), bytes.len());
        *err_buf.add(bytes.len()) = 0;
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

fn guard_c<T>(
    err_buf: *mut c_char,
    err_cap: usize,
    fallback: T,
    f: impl FnOnce() -> T,
) -> T {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(v) => v,
        Err(_) => {
            write_err(err_buf, err_cap, "unexpected panic inside keytao-speech");
            fallback
        }
    }
}

/// Frees a string returned by `keytao_speech_*` functions.
///
/// # Safety
/// `s` must be null or a pointer previously returned by this crate and not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_string_free(s: *mut c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !s.is_null() {
            unsafe {
                drop(CString::from_raw(s));
            }
        }
    }));
}

/// Returns the active SIMD path name (static string; do not free).
#[unsafe(no_mangle)]
pub extern "C" fn keytao_speech_simd_variant() -> *const c_char {
    match catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: simd_variant() originates from a static NUL-terminated C string.
        simd_variant().as_ptr().cast()
    })) {
        Ok(ptr) => ptr,
        Err(_) => c"unknown".as_ptr(),
    }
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
    guard_c(err_buf, err_cap, std::ptr::null_mut(), || {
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
    })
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
    guard_c(err_buf, err_cap, std::ptr::null_mut(), || {
        let Some(path_str) = cstr_to_str(path) else {
            write_err(err_buf, err_cap, "invalid UTF-8 or null model path");
            return std::ptr::null_mut();
        };
        match handles::open(Path::new(path_str)) {
            Ok(id) => id_to_ptr(id),
            Err(e) => {
                write_err(err_buf, err_cap, &e.to_string());
                std::ptr::null_mut()
            }
        }
    })
}

/// Transcribes a complete 16 kHz mono PCM16 buffer. Caller frees returned string.
///
/// # Safety
/// `handle` may be any handle value (unknown/closed/null returns an error). When `len > 0`
/// and `samples` is non-null, `samples` must point to `len` readable `i16` values.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_transcribe(
    handle: *mut KeytaoSpeechRecognizer,
    samples: *const i16,
    len: usize,
    err_buf: *mut c_char,
    err_cap: usize,
) -> *mut c_char {
    guard_c(err_buf, err_cap, std::ptr::null_mut(), || {
        let id = ptr_to_id(handle);
        if id == 0 {
            write_err(err_buf, err_cap, "null recognizer handle");
            return std::ptr::null_mut();
        }
        let slice = if len == 0 || samples.is_null() {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(samples, len) }
        };
        match handles::transcribe(id, slice) {
            Ok(text) => alloc_c_string(&text),
            Err(e) => {
                write_err(err_buf, err_cap, &e.to_string());
                std::ptr::null_mut()
            }
        }
    })
}

/// Starts a streaming dictation session on `handle`. Returns 0 on success, non-zero on error.
///
/// # Safety
/// - Without `release` (`None`), `user_data` must live forever (a callback waiting on a caller
///   lock can still run after `keytao_speech_cancel` or `keytao_speech_close` returns at 200 ms).
/// - With `release` (`Some(rel)`), `user_data` must remain valid until `rel(user_data)` is
///   called. `rel` is invoked exactly once per successful start (`0` return), after the last
///   update callback has returned and never while a callback is running, on whichever thread
///   finishes last (close, cancel, finish, drop of the recognizer, replaced session, or worker
///   panic). A failed start never invokes `rel`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_session_start(
    handle: *mut KeytaoSpeechRecognizer,
    callback: KeytaoSpeechUpdateCallback,
    user_data: *mut c_void,
    release: KeytaoSpeechReleaseCallback,
    err_buf: *mut c_char,
    err_cap: usize,
) -> i32 {
    guard_c(err_buf, err_cap, -1, || {
        let id = ptr_to_id(handle);
        if id == 0 {
            write_err(err_buf, err_cap, "null recognizer handle");
            return -1;
        }
        let ud = user_data as usize;
        let slot = release.map(|_| ReleaseSlot::new(user_data, release));
        let res = match callback {
            Some(cb) => {
                let guard = slot.as_ref().map(ReleaseSlot::worker_guard);
                handles::start(
                    id,
                    Some(move |u: Update| {
                        let _keep = &guard;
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
                )
            }
            None => match slot.as_ref() {
                Some(s) => {
                    let guard = s.worker_guard();
                    handles::start(
                        id,
                        Some(move |_u: Update| {
                            let _keep = &guard;
                        }),
                    )
                }
                None => handles::start::<fn(Update)>(id, None),
            },
        };
        match res {
            Ok(()) => {
                if let Some(s) = slot {
                    s.mark_started();
                }
                0
            }
            Err(e) => {
                write_err(err_buf, err_cap, &e.to_string());
                -1
            }
        }
    })
}

/// Pushes 16 kHz mono PCM16 audio into an active streaming session. Never blocks on inference.
///
/// # Safety
/// When `len > 0` and `samples` is non-null, `samples` must point to `len` readable `i16` values.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_session_push(
    handle: *mut KeytaoSpeechRecognizer,
    samples: *const i16,
    len: usize,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let id = ptr_to_id(handle);
        if id == 0 || samples.is_null() || len == 0 {
            return;
        }
        let slice = unsafe { std::slice::from_raw_parts(samples, len) };
        handles::push(id, slice);
    }));
}

/// Finishes the active streaming session and returns the final text (caller frees string).
///
/// # Safety
/// If `err_buf` is non-null it must point to at least `err_cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_session_finish(
    handle: *mut KeytaoSpeechRecognizer,
    err_buf: *mut c_char,
    err_cap: usize,
) -> *mut c_char {
    guard_c(err_buf, err_cap, std::ptr::null_mut(), || {
        let id = ptr_to_id(handle);
        if id == 0 {
            write_err(err_buf, err_cap, "null recognizer handle");
            return std::ptr::null_mut();
        }
        match handles::finish(id) {
            Ok(text) => alloc_c_string(&text),
            Err(e) => {
                write_err(err_buf, err_cap, &e.to_string());
                std::ptr::null_mut()
            }
        }
    })
}

/// Cancels an active `transcribe` call, active streaming session, or waiting `finish`.
///
/// # Safety
/// Safe to call with null, unknown, closed handles, or from inside an update callback.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_cancel(handle: *mut KeytaoSpeechRecognizer) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let id = ptr_to_id(handle);
        if id != 0 {
            handles::cancel(id);
        }
    }));
}

/// Closes the recognizer handle. Safe to call twice, concurrently with `finish`, or from a callback.
///
/// # Safety
/// Safe to call with null, unknown, or already-closed handles.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keytao_speech_close(handle: *mut KeytaoSpeechRecognizer) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let id = ptr_to_id(handle);
        if id != 0 {
            handles::close(id);
        }
    }));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn write_err_truncates_on_utf8_char_boundary() {
        let mut buf = [0x55u8; 8];
        // "错误消息" = 12 UTF-8 bytes (3 bytes per char); cap=6 leaves 5 bytes -> "错" (3 bytes + NUL).
        write_err(buf.as_mut_ptr().cast(), 6, "错误消息");
        let s = unsafe { CStr::from_ptr(buf.as_ptr().cast()) }
            .to_str()
            .expect("truncated error must be valid UTF-8");
        assert_eq!(s, "错");
        assert_eq!(buf[6], 0x55, "must not write past err_cap");

        // 4-byte emoji with cap=5 -> 4 bytes -> "😀"
        let mut buf2 = [0x55u8; 8];
        write_err(buf2.as_mut_ptr().cast(), 5, "😀𠀀");
        let s2 = unsafe { CStr::from_ptr(buf2.as_ptr().cast()) }
            .to_str()
            .expect("valid UTF-8");
        assert_eq!(s2, "😀");

        // cap=4 leaves 3 bytes -> "" (cannot split 4-byte emoji)
        let mut buf3 = [0x55u8; 8];
        write_err(buf3.as_mut_ptr().cast(), 4, "😀𠀀");
        let s3 = unsafe { CStr::from_ptr(buf3.as_ptr().cast()) }
            .to_str()
            .expect("valid UTF-8");
        assert_eq!(s3, "");
    }

    #[test]
    fn c_api_unknown_and_null_handles_return_errors_safely() {
        let fake = id_to_ptr(987_654);
        let mut err = [0 as c_char; 128];

        unsafe {
            assert!(keytao_speech_transcribe(std::ptr::null_mut(), std::ptr::null(), 0, err.as_mut_ptr(), err.len()).is_null());
            assert!(keytao_speech_transcribe(fake, std::ptr::null(), 0, err.as_mut_ptr(), err.len()).is_null());
            let mut rel_calls = 0usize;
            unsafe extern "C" fn count_rel(ud: *mut c_void) {
                unsafe {
                    *(ud as *mut usize) += 1;
                }
            }
            assert_eq!(
                keytao_speech_session_start(
                    fake,
                    None,
                    (&mut rel_calls as *mut usize).cast(),
                    Some(count_rel),
                    err.as_mut_ptr(),
                    err.len()
                ),
                -1
            );
            assert_eq!(
                keytao_speech_session_start(
                    std::ptr::null_mut(),
                    None,
                    (&mut rel_calls as *mut usize).cast(),
                    Some(count_rel),
                    err.as_mut_ptr(),
                    err.len()
                ),
                -1
            );
            assert_eq!(rel_calls, 0, "failed start must never invoke release");
            assert!(keytao_speech_session_finish(fake, err.as_mut_ptr(), err.len()).is_null());
            keytao_speech_session_push(fake, std::ptr::null(), 0);
            keytao_speech_cancel(fake);
            keytao_speech_close(fake);
            keytao_speech_close(std::ptr::null_mut());
            assert!(!CStr::from_ptr(keytao_speech_simd_variant()).to_str().unwrap().is_empty());
        }
    }

    #[test]
    fn release_slot_invokes_exactly_once_on_whichever_thread_is_last_and_never_on_failure() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        unsafe extern "C" fn inc_atomic(ud: *mut c_void) {
            let c = unsafe { &*(ud as *const AtomicUsize) };
            c.fetch_add(1, Ordering::AcqRel);
        }

        // 1. Failed start: worker guard dropped without mark_started -> 0 calls.
        let c1 = AtomicUsize::new(0);
        {
            let slot = ReleaseSlot::new((&c1 as *const AtomicUsize) as *mut c_void, Some(inc_atomic));
            let guard = slot.worker_guard();
            drop(guard);
        }
        assert_eq!(c1.load(Ordering::Acquire), 0);

        // 2. Normal order: mark_started then worker drops (including via panic unwind) -> 1 call.
        let c2 = AtomicUsize::new(0);
        {
            let slot = ReleaseSlot::new((&c2 as *const AtomicUsize) as *mut c_void, Some(inc_atomic));
            let guard = slot.worker_guard();
            slot.mark_started();
            assert_eq!(c2.load(Ordering::Acquire), 0);
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
                let _g = guard;
                panic!("simulated worker panic");
            }));
        }
        assert_eq!(c2.load(Ordering::Acquire), 1);

        // 3. Reverse order: worker finishes before mark_started runs -> 1 call on caller thread.
        let c3 = AtomicUsize::new(0);
        {
            let slot = ReleaseSlot::new((&c3 as *const AtomicUsize) as *mut c_void, Some(inc_atomic));
            let guard = slot.worker_guard();
            drop(guard);
            assert_eq!(c3.load(Ordering::Acquire), 0);
            slot.mark_started();
        }
        assert_eq!(c3.load(Ordering::Acquire), 1);
    }
}
