//! JNI bridge for `ink.rea.keytao_app.speech.NativeSpeech`.
//!
//! Expected Kotlin declaration:
//! ```kotlin
//! package ink.rea.keytao_app.speech
//!
//! fun interface SpeechUpdateListener {
//!     fun onUpdate(fixed: String, open: String, level: Float, heard: Boolean, silenceMs: Int)
//! }
//!
//! object NativeSpeech {
//!     init { System.loadLibrary("keytao_speech") }
//!     external fun checkModel(path: String): String
//!     external fun open(path: String): Long
//!     external fun transcribe(handle: Long, samples: ShortArray): String
//!     external fun start(handle: Long, listener: SpeechUpdateListener?)
//!     external fun push(handle: Long, samples: ShortArray, length: Int)
//!     external fun finish(handle: Long): String
//!     external fun cancel(handle: Long)
//!     external fun close(handle: Long)
//! }
//! ```

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use jni::JNIEnv;
use jni::objects::{JClass, JObject, JShortArray, JString, JValue};
use jni::sys::{jint, jlong, jstring};

use crate::engine::Recognizer;
use crate::gguf::check_model;
use crate::session::{Session, Update};

enum HandleState {
    Idle(Recognizer),
    Streaming(Session),
    Closed,
}

struct NativeHandle {
    state: Mutex<HandleState>,
    cancel_flag: AtomicBool,
}

fn throw_runtime(env: &mut JNIEnv<'_>, msg: &str) {
    let _ = env.throw_new("java/lang/RuntimeException", msg);
}

fn throw_illegal_arg(env: &mut JNIEnv<'_>, msg: &str) {
    let _ = env.throw_new("java/lang/IllegalArgumentException", msg);
}

fn read_jstring(env: &mut JNIEnv<'_>, s: JString<'_>) -> Result<String, String> {
    if s.is_null() {
        return Err("null string argument".into());
    }
    env.get_string(&s)
        .map(|v| v.to_string_lossy().into_owned())
        .map_err(|e| format!("failed to read JNI string: {e}"))
}

fn to_jstring(env: &mut JNIEnv<'_>, value: &str) -> jstring {
    env.new_string(value)
        .map(|s| s.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

fn guard_jni<T>(env: &mut JNIEnv<'_>, fallback: T, f: impl FnOnce(&mut JNIEnv<'_>) -> T) -> T {
    match catch_unwind(AssertUnwindSafe(|| f(env))) {
        Ok(v) => v,
        Err(_) => {
            throw_runtime(env, "unexpected panic inside libkeytao_speech");
            fallback
        }
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_speech_NativeSpeech_checkModel(
    mut env: JNIEnv<'_>,
    _class: JClass<'_>,
    path: JString<'_>,
) -> jstring {
    guard_jni(&mut env, std::ptr::null_mut(), |env| {
        let path_str = match read_jstring(env, path) {
            Ok(p) => p,
            Err(e) => {
                throw_illegal_arg(env, &e);
                return std::ptr::null_mut();
            }
        };
        match check_model(Path::new(&path_str)) {
            Ok(info) => to_jstring(env, &info.structure_id),
            Err(e) => {
                throw_illegal_arg(env, &e.to_string());
                std::ptr::null_mut()
            }
        }
    })
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_speech_NativeSpeech_open(
    mut env: JNIEnv<'_>,
    _class: JClass<'_>,
    path: JString<'_>,
) -> jlong {
    guard_jni(&mut env, 0, |env| {
        let path_str = match read_jstring(env, path) {
            Ok(p) => p,
            Err(e) => {
                throw_illegal_arg(env, &e);
                return 0;
            }
        };
        match Recognizer::open(Path::new(&path_str)) {
            Ok(rec) => {
                let boxed = Box::new(NativeHandle {
                    state: Mutex::new(HandleState::Idle(rec)),
                    cancel_flag: AtomicBool::new(false),
                });
                Box::into_raw(boxed) as jlong
            }
            Err(e) => {
                throw_runtime(env, &e.to_string());
                0
            }
        }
    })
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_speech_NativeSpeech_transcribe(
    mut env: JNIEnv<'_>,
    _class: JClass<'_>,
    handle: jlong,
    samples: JShortArray<'_>,
) -> jstring {
    guard_jni(&mut env, std::ptr::null_mut(), |env| {
        if handle == 0 {
            throw_illegal_arg(env, "null speech recognizer handle");
            return std::ptr::null_mut();
        }
        let native = unsafe { &*(handle as *const NativeHandle) };
        native.cancel_flag.store(false, Ordering::Relaxed);

        let pcm = if samples.is_null() {
            Vec::new()
        } else {
            let len = match env.get_array_length(&samples) {
                Ok(n) if n > 0 => n as usize,
                Ok(_) => 0,
                Err(e) => {
                    throw_runtime(env, &format!("failed to read short[] length: {e}"));
                    return std::ptr::null_mut();
                }
            };
            let mut buf = vec![0i16; len];
            if len > 0 {
                if let Err(e) = env.get_short_array_region(&samples, 0, &mut buf) {
                    throw_runtime(env, &format!("failed to copy short[] samples: {e}"));
                    return std::ptr::null_mut();
                }
            }
            buf
        };

        let mut state = native.state.lock().unwrap();
        let HandleState::Idle(ref mut rec) = *state else {
            throw_runtime(env, "recognizer is busy or closed");
            return std::ptr::null_mut();
        };
        match rec.transcribe(&pcm, &native.cancel_flag) {
            Ok(text) => to_jstring(env, &text),
            Err(e) => {
                throw_runtime(env, &e.to_string());
                std::ptr::null_mut()
            }
        }
    })
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_speech_NativeSpeech_start(
    mut env: JNIEnv<'_>,
    _class: JClass<'_>,
    handle: jlong,
    listener: JObject<'_>,
) {
    guard_jni(&mut env, (), |env| {
        if handle == 0 {
            throw_illegal_arg(env, "null speech recognizer handle");
            return;
        }
        let native = unsafe { &*(handle as *const NativeHandle) };
        let jvm = match env.get_java_vm() {
            Ok(vm) => Arc::new(vm),
            Err(e) => {
                throw_runtime(env, &format!("failed to acquire JavaVM: {e}"));
                return;
            }
        };
        let listener_ref = if listener.is_null() {
            None
        } else {
            match env.new_global_ref(listener) {
                Ok(g) => Some(g),
                Err(e) => {
                    throw_runtime(env, &format!("failed to retain listener reference: {e}"));
                    return;
                }
            }
        };

        let mut state = native.state.lock().unwrap();
        let prev = std::mem::replace(&mut *state, HandleState::Closed);
        let rec = match prev {
            HandleState::Idle(rec) => rec,
            HandleState::Streaming(session) => {
                session.cancel();
                session.into_recognizer()
            }
            HandleState::Closed => {
                throw_runtime(env, "speech recognizer handle is closed");
                return;
            }
        };

        let session = match listener_ref {
            Some(global_listener) => Session::with_callback(rec, move |u: Update| {
                let Ok(mut cb_env) = jvm.attach_current_thread() else {
                    return;
                };
                let Ok(j_fixed) = cb_env.new_string(&u.fixed) else {
                    return;
                };
                let Ok(j_open) = cb_env.new_string(&u.open) else {
                    return;
                };
                let silence_ms = i32::try_from(u.silence_ms).unwrap_or(i32::MAX);
                let _ = cb_env.call_method(
                    global_listener.as_obj(),
                    "onUpdate",
                    "(Ljava/lang/String;Ljava/lang/String;FZI)V",
                    &[
                        JValue::Object(&j_fixed),
                        JValue::Object(&j_open),
                        JValue::Float(u.level),
                        JValue::Bool(u8::from(u.heard)),
                        JValue::Int(silence_ms),
                    ],
                );
                if cb_env.exception_check().unwrap_or(false) {
                    let _ = cb_env.exception_clear();
                }
            }),
            None => Session::new(rec),
        };
        *state = HandleState::Streaming(session);
    });
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_speech_NativeSpeech_push(
    mut env: JNIEnv<'_>,
    _class: JClass<'_>,
    handle: jlong,
    samples: JShortArray<'_>,
    length: jint,
) {
    guard_jni(&mut env, (), |env| {
        if handle == 0 || samples.is_null() || length <= 0 {
            return;
        }
        let array_len = match env.get_array_length(&samples) {
            Ok(n) if n > 0 => n,
            _ => return,
        };
        let copy_len = length.min(array_len) as usize;
        if copy_len == 0 {
            return;
        }
        let mut buf = vec![0i16; copy_len];
        if env.get_short_array_region(&samples, 0, &mut buf).is_err() {
            return;
        }
        let native = unsafe { &*(handle as *const NativeHandle) };
        let state = native.state.lock().unwrap();
        if let HandleState::Streaming(ref session) = *state {
            session.push(&buf);
        }
    });
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_speech_NativeSpeech_finish(
    mut env: JNIEnv<'_>,
    _class: JClass<'_>,
    handle: jlong,
) -> jstring {
    guard_jni(&mut env, std::ptr::null_mut(), |env| {
        if handle == 0 {
            throw_illegal_arg(env, "null speech recognizer handle");
            return std::ptr::null_mut();
        }
        let native = unsafe { &*(handle as *const NativeHandle) };
        let mut session = {
            let mut state = native.state.lock().unwrap();
            match std::mem::replace(&mut *state, HandleState::Closed) {
                HandleState::Streaming(s) => s,
                other => {
                    *state = other;
                    throw_runtime(env, "no active streaming session");
                    return std::ptr::null_mut();
                }
            }
        };
        let result = session.finish();
        let rec = session.into_recognizer();
        {
            let mut state = native.state.lock().unwrap();
            *state = HandleState::Idle(rec);
        }
        match result {
            Ok(text) => to_jstring(env, &text),
            Err(e) => {
                throw_runtime(env, &e.to_string());
                std::ptr::null_mut()
            }
        }
    })
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_speech_NativeSpeech_cancel(
    mut env: JNIEnv<'_>,
    _class: JClass<'_>,
    handle: jlong,
) {
    guard_jni(&mut env, (), |_env| {
        if handle == 0 {
            return;
        }
        let native = unsafe { &*(handle as *const NativeHandle) };
        native.cancel_flag.store(true, Ordering::Relaxed);
        let session_opt = {
            let mut state = native.state.lock().unwrap();
            if let HandleState::Streaming(ref session) = *state {
                session.cancel();
                if let HandleState::Streaming(s) = std::mem::replace(&mut *state, HandleState::Closed)
                {
                    Some(s)
                } else {
                    None
                }
            } else {
                None
            }
        };
        if let Some(session) = session_opt {
            let rec = session.into_recognizer();
            let mut state = native.state.lock().unwrap();
            *state = HandleState::Idle(rec);
        }
    });
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_speech_NativeSpeech_close(
    mut env: JNIEnv<'_>,
    _class: JClass<'_>,
    handle: jlong,
) {
    guard_jni(&mut env, (), |_env| {
        if handle == 0 {
            return;
        }
        let native = unsafe { Box::from_raw(handle as *mut NativeHandle) };
        native.cancel_flag.store(true, Ordering::Relaxed);
        let session_opt = {
            let mut state = native.state.lock().unwrap();
            if let HandleState::Streaming(ref session) = *state {
                session.cancel();
                if let HandleState::Streaming(s) = std::mem::replace(&mut *state, HandleState::Closed)
                {
                    Some(s)
                } else {
                    None
                }
            } else {
                None
            }
        };
        if let Some(session) = session_opt {
            drop(session.into_recognizer());
        }
        drop(native);
    });
}
