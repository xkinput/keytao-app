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
//!     // `cancel` and `close` wait for a running `onUpdate` callback at most 200 ms, then return.
//!     // A caller that holds a lock which its callback also takes can get one late update and
//!     // must compare the session before applying it.
//!     external fun cancel(handle: Long)
//!     external fun close(handle: Long)
//! }
//! ```

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;
use std::sync::Arc;

use jni::JNIEnv;
use jni::objects::{JClass, JObject, JShortArray, JString, JValue};
use jni::sys::{jint, jlong, jstring};

use crate::gguf::check_model;
use crate::handles;
use crate::session::Update;

fn jlong_to_id(handle: jlong) -> usize {
    if handle <= 0 {
        return 0;
    }
    usize::try_from(handle).unwrap_or(0)
}

fn throw_runtime(env: &mut JNIEnv<'_>, msg: &str) {
    if !env.exception_check().unwrap_or(false) {
        let _ = env.throw_new("java/lang/RuntimeException", msg);
    }
}

fn throw_illegal_arg(env: &mut JNIEnv<'_>, msg: &str) {
    if !env.exception_check().unwrap_or(false) {
        let _ = env.throw_new("java/lang/IllegalArgumentException", msg);
    }
}

fn read_jstring(env: &mut JNIEnv<'_>, s: JString<'_>) -> Result<String, String> {
    if s.is_null() {
        return Err("null string argument".into());
    }
    env.get_string(&s)
        .map(String::from)
        .map_err(|e| format!("failed to read JNI string: {e}"))
}

fn to_jstring(env: &mut JNIEnv<'_>, value: &str) -> jstring {
    // jni 0.21 encodes Rust UTF-8 into Java Modified UTF-8 (CESU-8 surrogate pairs)
    // via JNIString::from, preserving 4-byte Unicode scalars towards Java.
    env.new_string(value)
        .map(|s| s.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

fn clear_pending_exception(env: &mut JNIEnv<'_>) {
    if env.exception_check().unwrap_or(false) {
        let _ = env.exception_clear();
    }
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
        match handles::open(Path::new(&path_str)) {
            Ok(id) => id as jlong,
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
        let id = jlong_to_id(handle);
        if id == 0 {
            throw_illegal_arg(env, "null speech recognizer handle");
            return std::ptr::null_mut();
        }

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
            if len > 0
                && let Err(e) = env.get_short_array_region(&samples, 0, &mut buf)
            {
                throw_runtime(env, &format!("failed to copy short[] samples: {e}"));
                return std::ptr::null_mut();
            }
            buf
        };

        match handles::transcribe(id, &pcm) {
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
        let id = jlong_to_id(handle);
        if id == 0 {
            throw_illegal_arg(env, "null speech recognizer handle");
            return;
        }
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

        let res = match listener_ref {
            Some(global_listener) => handles::start(
                id,
                Some(move |u: Update| {
                    // Attach the worker thread once per session; jni automatically detaches it
                    // when the worker thread exits, and subsequent calls reuse the cached JNIEnv.
                    let Ok(mut cb_env) = jvm.attach_current_thread_permanently() else {
                        return;
                    };
                    let frame_res = cb_env.with_local_frame(16, |cb_env| -> jni::errors::Result<()> {
                        let j_fixed = match cb_env.new_string(&u.fixed) {
                            Ok(s) => s,
                            Err(e) => {
                                clear_pending_exception(cb_env);
                                return Err(e);
                            }
                        };
                        let j_open = match cb_env.new_string(&u.open) {
                            Ok(s) => s,
                            Err(e) => {
                                clear_pending_exception(cb_env);
                                return Err(e);
                            }
                        };
                        let silence_ms = i32::try_from(u.silence_ms).unwrap_or(i32::MAX);
                        let call_res = cb_env.call_method(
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
                        clear_pending_exception(cb_env);
                        call_res.map(|_| ())
                    });
                    if frame_res.is_err() {
                        clear_pending_exception(&mut cb_env);
                    }
                }),
            ),
            None => handles::start::<fn(Update)>(id, None),
        };
        if let Err(e) = res {
            throw_runtime(env, &e.to_string());
        }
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
        let id = jlong_to_id(handle);
        if id == 0 || samples.is_null() || length <= 0 {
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
            clear_pending_exception(env);
            return;
        }
        handles::push(id, &buf);
    });
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_speech_NativeSpeech_finish(
    mut env: JNIEnv<'_>,
    _class: JClass<'_>,
    handle: jlong,
) -> jstring {
    guard_jni(&mut env, std::ptr::null_mut(), |env| {
        let id = jlong_to_id(handle);
        if id == 0 {
            throw_illegal_arg(env, "null speech recognizer handle");
            return std::ptr::null_mut();
        }
        match handles::finish(id) {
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
        let id = jlong_to_id(handle);
        if id != 0 {
            handles::cancel(id);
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
        let id = jlong_to_id(handle);
        if id != 0 {
            handles::close(id);
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn jlong_to_id_rejects_zero_and_negative() {
        assert_eq!(jlong_to_id(0), 0);
        assert_eq!(jlong_to_id(-1), 0);
        assert_eq!(jlong_to_id(jlong::MIN), 0);
        assert_eq!(jlong_to_id(1), 1);
        assert_eq!(jlong_to_id(42), 42);
    }

    #[test]
    fn read_and_write_jstring_preserve_four_byte_utf8_without_jvm() {
        use jni::strings::{JNIStr, JNIString};
        use jni::sys::{JNINativeInterface_, jboolean, jstring as sys_jstring};
        use std::ffi::c_char;

        unsafe extern "system" fn get_string_utf_chars(
            _env: *mut jni::sys::JNIEnv,
            s: sys_jstring,
            is_copy: *mut jboolean,
        ) -> *const c_char {
            if !is_copy.is_null() {
                unsafe { *is_copy = 0 };
            }
            s.cast::<c_char>()
        }
        unsafe extern "system" fn release_string_utf_chars(
            _env: *mut jni::sys::JNIEnv,
            _s: sys_jstring,
            _chars: *const c_char,
        ) {
        }
        unsafe extern "system" fn new_string_utf(
            _env: *mut jni::sys::JNIEnv,
            utf: *const c_char,
        ) -> sys_jstring {
            let decoded = unsafe { JNIStr::from_ptr(utf) }.to_owned();
            Box::into_raw(Box::new(decoded)).cast()
        }
        unsafe extern "system" fn exception_check(_env: *mut jni::sys::JNIEnv) -> jboolean {
            0
        }
        unsafe extern "system" fn find_class(
            _env: *mut jni::sys::JNIEnv,
            _name: *const c_char,
        ) -> jni::sys::jclass {
            std::ptr::without_provenance_mut(1)
        }
        unsafe extern "system" fn is_instance_of(
            _env: *mut jni::sys::JNIEnv,
            _obj: jni::sys::jobject,
            _clazz: jni::sys::jclass,
        ) -> jboolean {
            1
        }
        unsafe extern "system" fn get_object_class(
            _env: *mut jni::sys::JNIEnv,
            _obj: jni::sys::jobject,
        ) -> jni::sys::jclass {
            std::ptr::without_provenance_mut(1)
        }
        unsafe extern "system" fn is_assignable_from(
            _env: *mut jni::sys::JNIEnv,
            _sub: jni::sys::jclass,
            _sup: jni::sys::jclass,
        ) -> jboolean {
            1
        }
        unsafe extern "system" fn delete_local_ref(
            _env: *mut jni::sys::JNIEnv,
            _obj: jni::sys::jobject,
        ) {
        }

        let mut table: JNINativeInterface_ = unsafe { std::mem::zeroed() };
        table.GetStringUTFChars = Some(get_string_utf_chars);
        table.ReleaseStringUTFChars = Some(release_string_utf_chars);
        table.NewStringUTF = Some(new_string_utf);
        table.ExceptionCheck = Some(exception_check);
        table.FindClass = Some(find_class);
        table.GetObjectClass = Some(get_object_class);
        table.IsAssignableFrom = Some(is_assignable_from);
        table.IsInstanceOf = Some(is_instance_of);
        table.DeleteLocalRef = Some(delete_local_ref);
        let mut table_ptr: *const JNINativeInterface_ = &table;

        let mut env =
            unsafe { JNIEnv::from_raw(&mut table_ptr as *mut *const JNINativeInterface_) }
                .expect("fake JNIEnv");

        // 4-byte emoji (U+1F600) and CJK Extension B (U+20000) in Java Modified UTF-8 (CESU-8).
        let sample = "m_😀_𠀀.gguf";
        let encoded = JNIString::from(sample);
        assert!(
            std::str::from_utf8(encoded.to_bytes()).is_err(),
            "Modified UTF-8 surrogate pairs must not be plain UTF-8"
        );

        let fake_jstr = unsafe { JString::from_raw(encoded.as_ptr() as sys_jstring) };
        let got = read_jstring(&mut env, fake_jstr).expect("read_jstring");
        assert_eq!(got, sample);

        let out_raw = to_jstring(&mut env, "llama_😀_𠀀");
        assert!(!out_raw.is_null());
        let out_decoded: Box<JNIString> = unsafe { Box::from_raw(out_raw.cast()) };
        assert_eq!(String::from(*out_decoded), "llama_😀_𠀀");
    }
}
