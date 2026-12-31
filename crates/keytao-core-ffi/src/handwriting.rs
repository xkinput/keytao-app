//! iOS C FFI bridge for `keytao-handwriting`.
//!
//! Only compiled and linked on `target_os = "ios"`. Handles are opaque
//! monotonic IDs stored in global tables so null, bogus, and freed handles
//! are harmless no-ops without use-after-free.

use std::collections::HashMap;
use std::os::raw::{c_char, c_void};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use keytao_handwriting::{
    parse_candidates_json, RecognizeOptions, RecognizeOutcome, Recognizer, Session, SessionResponse,
};

use crate::{c_string_arg, guard, lock_ignore_poison, to_cstring};

static NEXT_HW_HANDLE_ID: AtomicUsize = AtomicUsize::new(1);
static HW_RECOGNIZERS: OnceLock<Mutex<HashMap<usize, Arc<Recognizer>>>> = OnceLock::new();
static HW_SESSIONS: OnceLock<Mutex<HashMap<usize, Arc<Mutex<Session>>>>> = OnceLock::new();

fn recognizers() -> &'static Mutex<HashMap<usize, Arc<Recognizer>>> {
    HW_RECOGNIZERS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn sessions() -> &'static Mutex<HashMap<usize, Arc<Mutex<Session>>>> {
    HW_SESSIONS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn next_id() -> usize {
    loop {
        let id = NEXT_HW_HANDLE_ID.fetch_add(1, Ordering::Relaxed);
        if id != 0 {
            return id;
        }
    }
}

fn lookup_recognizer(handle: *mut c_void) -> Option<Arc<Recognizer>> {
    let id = handle as usize;
    if id == 0 {
        return None;
    }
    lock_ignore_poison(recognizers()).get(&id).cloned()
}

fn lookup_session(handle: *mut c_void) -> Option<Arc<Mutex<Session>>> {
    let id = handle as usize;
    if id == 0 {
        return None;
    }
    lock_ignore_poison(sessions()).get(&id).cloned()
}

fn session_response_json(resp: SessionResponse) -> *mut c_char {
    let json = serde_json::to_string(&resp).unwrap_or_else(|_| "{}".to_string());
    to_cstring(&json)
}

/// Return the iPhone handwriting model descriptor as JSON:
/// `{"id","fileName","size","sha256","url"}`. Free with `keytao_free_string()`.
#[no_mangle]
pub extern "C" fn keytao_handwriting_model_info_json() -> *mut c_char {
    guard(
        "keytao_handwriting_model_info_json",
        std::ptr::null_mut(),
        || {
            let desc = keytao_handwriting::TINY_MODEL.descriptor();
            let json = serde_json::to_string(&desc).unwrap_or_else(|_| "{}".to_string());
            to_cstring(&json)
        },
    )
}

/// Return true if `path` (either the `handwriting-models` directory or the full
/// `.kthw` model file path) exists and matches the exact expected byte size and
/// SHA-256 of the iPhone handwriting model.
#[no_mangle]
pub extern "C" fn keytao_handwriting_model_is_ready(path: *const c_char) -> bool {
    guard("keytao_handwriting_model_is_ready", false, || {
        let Ok(path) = c_string_arg(path, "path") else {
            return false;
        };
        if path.is_empty() {
            return false;
        }
        keytao_handwriting::verify_installed_file(
            std::path::Path::new(&path),
            &keytao_handwriting::TINY_MODEL,
        )
    })
}

/// Return the iOS handwriting-models directory beside `speech-models` inside the
/// App Group container (`<AppGroup>/handwriting-models`) for `user_root`.
/// Free with `keytao_free_string()`.
#[no_mangle]
pub extern "C" fn keytao_handwriting_models_dir(user_root: *const c_char) -> *mut c_char {
    guard(
        "keytao_handwriting_models_dir",
        std::ptr::null_mut(),
        || {
            let Ok(root) = c_string_arg(user_root, "user_root") else {
                return std::ptr::null_mut();
            };
            if root.is_empty() {
                return std::ptr::null_mut();
            }
            let dir = keytao_handwriting::ios_models_dir(std::path::Path::new(&root));
            to_cstring(&dir.to_string_lossy())
        },
    )
}

/// Load a self-contained handwriting model from `path`.
///
/// Returns an opaque handle on success, or null if `path` is invalid or loading fails.
/// Release all model memory with `keytao_handwriting_unload()`.
#[no_mangle]
pub extern "C" fn keytao_handwriting_load_file(path: *const c_char) -> *mut c_void {
    guard("keytao_handwriting_load_file", std::ptr::null_mut(), || {
        let Ok(path) = c_string_arg(path, "path") else {
            return std::ptr::null_mut();
        };
        if path.is_empty() {
            return std::ptr::null_mut();
        }
        let Ok(rec) = Recognizer::load_file(&path) else {
            return std::ptr::null_mut();
        };
        let id = next_id();
        lock_ignore_poison(recognizers()).insert(id, Arc::new(rec));
        id as *mut c_void
    })
}

/// Load a self-contained handwriting model from raw bytes.
///
/// # Safety
/// When `len > 0`, `data` must point to `len` readable bytes for the duration of this call.
#[no_mangle]
pub extern "C" fn keytao_handwriting_load_bytes(data: *const u8, len: usize) -> *mut c_void {
    guard("keytao_handwriting_load_bytes", std::ptr::null_mut(), || {
        if data.is_null() || len == 0 || len > isize::MAX as usize {
            return std::ptr::null_mut();
        }
        let slice = unsafe { std::slice::from_raw_parts(data, len) };
        let Ok(rec) = Recognizer::load_bytes(slice.to_vec()) else {
            return std::ptr::null_mut();
        };
        let id = next_id();
        lock_ignore_poison(recognizers()).insert(id, Arc::new(rec));
        id as *mut c_void
    })
}

/// Unload the model and retire `handle` without blocking on an in-flight recognition.
/// Null and already-unloaded handles are harmless no-ops.
#[no_mangle]
pub extern "C" fn keytao_handwriting_unload(handle: *mut c_void) {
    guard("keytao_handwriting_unload", (), || {
        let id = handle as usize;
        if id == 0 {
            return;
        }
        if let Some(rec) = lock_ignore_poison(recognizers()).remove(&id) {
            rec.unload();
        }
    });
}

/// Recognize strokes represented as flat `[x0, y0, ...]` (`point_count` points =
/// `2 * point_count` floats) and `stroke_lengths` (`stroke_count` entries).
///
/// Returns JSON `{"ok":bool,"generation":u64,"cancelled":bool,"candidates":[{"text","score"}]}`.
/// Free with `keytao_free_string()`.
///
/// # Safety
/// When `point_count > 0`, `points_xy` must point to `2 * point_count` readable `f32` values.
/// When `stroke_count > 0`, `stroke_lengths` must point to `stroke_count` readable `u32` values.
#[no_mangle]
pub extern "C" fn keytao_handwriting_recognize_json(
    handle: *mut c_void,
    points_xy: *const f32,
    point_count: usize,
    stroke_lengths: *const u32,
    stroke_count: usize,
    area_width: f32,
    area_height: f32,
    generation: u64,
    max_candidates: u32,
    prefer_simplified: bool,
) -> *mut c_char {
    guard(
        "keytao_handwriting_recognize_json",
        std::ptr::null_mut(),
        || {
            let Some(rec) = lookup_recognizer(handle) else {
                let payload = serde_json::json!({
                    "ok": false,
                    "generation": generation,
                    "cancelled": false,
                    "error": "handwriting model is not loaded",
                    "candidates": [],
                });
                return to_cstring(&payload.to_string());
            };
            let pts: &[f32] = if points_xy.is_null() || point_count == 0 {
                &[]
            } else {
                let Some(float_len) = point_count.checked_mul(2) else {
                    let payload = serde_json::json!({
                        "ok": false,
                        "generation": generation,
                        "cancelled": false,
                        "error": "points_xy length overflow",
                        "candidates": [],
                    });
                    return to_cstring(&payload.to_string());
                };
                if float_len > (isize::MAX as usize) / std::mem::size_of::<f32>() {
                    let payload = serde_json::json!({
                        "ok": false,
                        "generation": generation,
                        "cancelled": false,
                        "error": "points_xy length overflow",
                        "candidates": [],
                    });
                    return to_cstring(&payload.to_string());
                }
                unsafe { std::slice::from_raw_parts(points_xy, float_len) }
            };
            let lens: &[u32] = if stroke_lengths.is_null() || stroke_count == 0 {
                &[]
            } else {
                if stroke_count > (isize::MAX as usize) / std::mem::size_of::<u32>() {
                    let payload = serde_json::json!({
                        "ok": false,
                        "generation": generation,
                        "cancelled": false,
                        "error": "stroke_lengths length overflow",
                        "candidates": [],
                    });
                    return to_cstring(&payload.to_string());
                }
                unsafe { std::slice::from_raw_parts(stroke_lengths, stroke_count) }
            };
            let opts = RecognizeOptions {
                area_width,
                area_height,
                max_candidates: max_candidates as usize,
                prefer_simplified,
                generation: Some(generation),
            };
            let payload = match rec.recognize_flat(pts, lens, &opts) {
                Ok(RecognizeOutcome::Candidates(candidates)) => serde_json::json!({
                    "ok": true,
                    "generation": generation,
                    "cancelled": false,
                    "candidates": candidates,
                }),
                Ok(RecognizeOutcome::Cancelled) => serde_json::json!({
                    "ok": true,
                    "generation": generation,
                    "cancelled": true,
                    "candidates": [],
                }),
                Err(err) => serde_json::json!({
                    "ok": false,
                    "generation": generation,
                    "cancelled": false,
                    "error": err.to_string(),
                    "candidates": [],
                }),
            };
            to_cstring(&payload.to_string())
        },
    )
}

/// Create a handwriting interaction session state machine.
/// Free with `keytao_handwriting_session_free()`.
#[no_mangle]
pub extern "C" fn keytao_handwriting_session_new() -> *mut c_void {
    guard("keytao_handwriting_session_new", std::ptr::null_mut(), || {
        let id = next_id();
        lock_ignore_poison(sessions()).insert(id, Arc::new(Mutex::new(Session::new())));
        id as *mut c_void
    })
}

/// Destroy a session created by `keytao_handwriting_session_new()`.
#[no_mangle]
pub extern "C" fn keytao_handwriting_session_free(session: *mut c_void) {
    guard("keytao_handwriting_session_free", (), || {
        let id = session as usize;
        if id == 0 {
            return;
        }
        lock_ignore_poison(sessions()).remove(&id);
    });
}

fn with_session(
    name: &str,
    session: *mut c_void,
    f: impl FnOnce(&mut Session) -> SessionResponse,
) -> *mut c_char {
    guard(name, std::ptr::null_mut(), || {
        let Some(entry) = lookup_session(session) else {
            return session_response_json(SessionResponse::idle());
        };
        let mut s = lock_ignore_poison(&entry);
        session_response_json(f(&mut s))
    })
}

/// Notify the session that the user touched down to start a stroke.
#[no_mangle]
pub extern "C" fn keytao_handwriting_session_stroke_down_json(session: *mut c_void) -> *mut c_char {
    with_session("keytao_handwriting_session_stroke_down_json", session, |s| {
        s.stroke_down()
    })
}

/// Notify the session that the user lifted their finger after finishing a stroke.
#[no_mangle]
pub extern "C" fn keytao_handwriting_session_stroke_up_json(session: *mut c_void) -> *mut c_char {
    with_session("keytao_handwriting_session_stroke_up_json", session, |s| {
        s.stroke_up()
    })
}

/// Notify the session that the running stroke was cancelled (e.g. touchesCancelled).
#[no_mangle]
pub extern "C" fn keytao_handwriting_session_stroke_cancel_json(
    session: *mut c_void,
) -> *mut c_char {
    with_session(
        "keytao_handwriting_session_stroke_cancel_json",
        session,
        |s| s.stroke_cancel(),
    )
}

/// Feed background recognition results for `generation` into the session.
/// `candidates_json` accepts either the full `keytao_handwriting_recognize_json`
/// object or a bare JSON array `[{"text":"...","score":0.9}]`.
#[no_mangle]
pub extern "C" fn keytao_handwriting_session_recognition_result_json(
    session: *mut c_void,
    generation: u64,
    candidates_json: *const c_char,
    elapsed_ms: u32,
) -> *mut c_char {
    with_session(
        "keytao_handwriting_session_recognition_result_json",
        session,
        |s| {
            let raw = c_string_arg(candidates_json, "candidates_json").unwrap_or_default();
            if keytao_handwriting::session::is_cancelled_recognition_json(&raw) {
                let mut resp = s.state_response();
                resp.stale = true;
                return resp;
            }
            let candidates = parse_candidates_json(&raw).unwrap_or_default();
            s.recognition_result(generation, candidates, elapsed_ms)
        },
    )
}

/// Notify the session that the auto-commit pause timer fired for `generation`.
#[no_mangle]
pub extern "C" fn keytao_handwriting_session_timer_fired_json(
    session: *mut c_void,
    generation: u64,
) -> *mut c_char {
    with_session(
        "keytao_handwriting_session_timer_fired_json",
        session,
        |s| s.timer_fired(generation),
    )
}

/// Notify the session that the user tapped candidate `index`.
#[no_mangle]
pub extern "C" fn keytao_handwriting_session_select_candidate_json(
    session: *mut c_void,
    index: u32,
) -> *mut c_char {
    with_session(
        "keytao_handwriting_session_select_candidate_json",
        session,
        |s| s.select_candidate(index as usize),
    )
}

/// Notify the session that the user tapped Backspace (⌫).
#[no_mangle]
pub extern "C" fn keytao_handwriting_session_backspace_json(session: *mut c_void) -> *mut c_char {
    with_session("keytao_handwriting_session_backspace_json", session, |s| {
        s.backspace()
    })
}

/// Flush/commit active strokes before handling Space, punctuation, or Enter.
#[no_mangle]
pub extern "C" fn keytao_handwriting_session_before_key_commit_json(
    session: *mut c_void,
) -> *mut c_char {
    with_session(
        "keytao_handwriting_session_before_key_commit_json",
        session,
        |s| s.before_key_commit(),
    )
}

/// Clear any post-auto-commit replacement window when cursor moves or external input occurs.
#[no_mangle]
pub extern "C" fn keytao_handwriting_session_invalidate_replace_json(
    session: *mut c_void,
) -> *mut c_char {
    with_session(
        "keytao_handwriting_session_invalidate_replace_json",
        session,
        |s| s.invalidate_replace(),
    )
}

/// Clear strokes, candidates, and pending state.
#[no_mangle]
pub extern "C" fn keytao_handwriting_session_reset_json(session: *mut c_void) -> *mut c_char {
    with_session("keytao_handwriting_session_reset_json", session, |s| {
        s.reset()
    })
}

/// Read the current session snapshot without mutating state.
#[no_mangle]
pub extern "C" fn keytao_handwriting_session_state_json(session: *mut c_void) -> *mut c_char {
    with_session("keytao_handwriting_session_state_json", session, |s| {
        s.state_response()
    })
}
