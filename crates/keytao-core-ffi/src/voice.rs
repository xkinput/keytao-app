//! macOS C FFI bridge for `keytao-voice::Dictation`.
//!
//! Only compiled on macOS (excluded from iOS and Android builds). Handles are
//! opaque monotonic IDs stored in a global table so null, bogus, and freed
//! handles are all harmless no-ops without use-after-free.

use std::collections::HashMap;
use std::os::raw::{c_char, c_void};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

#[cfg(any(debug_assertions, test))]
use keytao_core::speech_models::read_installed;
use keytao_core::speech_models::{SENSEVOICE_SMALL_ID, read_default_installed};
use keytao_voice::{Dictation, HelperSpec};

use crate::{c_string_arg, guard, lock_ignore_poison, to_cstring};

struct VoiceEntry {
    dictation: Option<Mutex<Dictation>>,
}

impl VoiceEntry {
    fn new(dictation: Dictation) -> Self {
        Self {
            dictation: Some(Mutex::new(dictation)),
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Dictation> {
        let mutex = self
            .dictation
            .as_ref()
            .expect("VoiceEntry mutex only taken during Drop");
        lock_ignore_poison(mutex)
    }
}

impl Drop for VoiceEntry {
    fn drop(&mut self) {
        if let Some(dictation) = self.dictation.take() {
            // Always tear down the helper process on a background thread so
            // neither the UI thread nor the CoreAudio sound thread can block.
            // If thread creation fails, dropping the closure drops `dictation`.
            let _ = std::thread::Builder::new()
                .name("keytao-voice-drop".into())
                .spawn(move || drop(dictation));
        }
    }
}

static NEXT_VOICE_HANDLE_ID: AtomicUsize = AtomicUsize::new(1);
static VOICE_HANDLES: OnceLock<Mutex<HashMap<usize, Arc<VoiceEntry>>>> = OnceLock::new();

fn voice_handles() -> &'static Mutex<HashMap<usize, Arc<VoiceEntry>>> {
    VOICE_HANDLES.get_or_init(|| Mutex::new(HashMap::new()))
}

fn lookup_handle(handle: *mut c_void) -> Option<Arc<VoiceEntry>> {
    let id = handle as usize;
    if id == 0 {
        return None;
    }
    lock_ignore_poison(voice_handles()).get(&id).cloned()
}

fn is_valid_helper_path(path: &Path) -> bool {
    path.is_absolute() && std::fs::metadata(path).is_ok_and(|meta| meta.is_file())
}

fn resolve_model_path() -> Option<PathBuf> {
    #[cfg(any(debug_assertions, test))]
    if let Some(override_dir) = std::env::var_os("KEYTAO_SPEECH_MODELS_DIR") {
        if !override_dir.is_empty() {
            let override_path = Path::new(&override_dir);
            if override_path.is_absolute() {
                return read_installed(override_path, SENSEVOICE_SMALL_ID)
                    .map(|installed| installed.model_path);
            }
            return None;
        }
    }
    read_default_installed(SENSEVOICE_SMALL_ID).map(|installed| installed.model_path)
}

/// Create a desktop voice dictation client for `helper_path`.
///
/// No process, thread, or timer is started until the first `keytao_voice_toggle`.
/// Free with `keytao_voice_free()`. Returns null unless `helper_path` is an
/// absolute path to an existing file.
#[no_mangle]
pub extern "C" fn keytao_voice_new(helper_path: *const c_char) -> *mut c_void {
    guard("keytao_voice_new", std::ptr::null_mut(), || {
        let Ok(path_str) = c_string_arg(helper_path, "helper_path") else {
            return std::ptr::null_mut();
        };
        let trimmed = path_str.trim();
        if trimmed.is_empty() {
            return std::ptr::null_mut();
        }
        let path = PathBuf::from(trimmed);
        if !is_valid_helper_path(&path) {
            return std::ptr::null_mut();
        }
        let spec = HelperSpec {
            program: path,
            args: Vec::new(),
            mic: false,
        };
        let dictation = Arc::new(VoiceEntry::new(Dictation::new(spec)));
        let id = NEXT_VOICE_HANDLE_ID.fetch_add(1, Ordering::Relaxed);
        if id == 0 {
            return std::ptr::null_mut();
        }
        lock_ignore_poison(voice_handles()).insert(id, dictation);
        std::ptr::without_provenance_mut(id)
    })
}

/// Destroy a handle created by `keytao_voice_new()`.
/// Null and already-freed handles are harmless no-ops.
#[no_mangle]
pub extern "C" fn keytao_voice_free(handle: *mut c_void) {
    guard("keytao_voice_free", (), || {
        let id = handle as usize;
        if id == 0 {
            return;
        }
        let removed = lock_ignore_poison(voice_handles()).remove(&id);
        drop(removed);
    });
}

/// Toggle dictation on `handle`: start, finish, or restart after an error.
/// Resolves the installed SenseVoice model path in Rust before acquiring the dictation lock.
#[no_mangle]
pub extern "C" fn keytao_voice_toggle(handle: *mut c_void) {
    guard("keytao_voice_toggle", (), || {
        let Some(entry) = lookup_handle(handle) else {
            return;
        };
        // Read the model path from disk before taking the dictation mutex so
        // concurrent audio pushes on the sound thread are never stalled by I/O.
        let model_path = resolve_model_path();
        let mut dictation = entry.lock();
        dictation.toggle(model_path.as_deref());
    });
}

/// Push 16 kHz mono 16-bit PCM samples to the active dictation session.
/// Null/freed handles, null sample pointers, and zero length are harmless no-ops.
///
/// # Safety
/// If `samples` is non-null and `len > 0`, `samples` must point to `len` valid,
/// initialized `i16` values for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn keytao_voice_push(handle: *mut c_void, samples: *const i16, len: usize) {
    guard("keytao_voice_push", (), || {
        if samples.is_null() || len == 0 || len > (isize::MAX as usize / std::mem::size_of::<i16>())
        {
            return;
        }
        let Some(entry) = lookup_handle(handle) else {
            return;
        };
        // SAFETY: Caller promises `samples` points to `len` initialized `i16` values
        // for the duration of this call; null and overflow were checked above.
        let pcm = unsafe { std::slice::from_raw_parts(samples, len) };
        entry.lock().push_audio(pcm);
    });
}

/// Cancel an active dictation or immediately hide an error phase.
#[no_mangle]
pub extern "C" fn keytao_voice_cancel(handle: *mut c_void) {
    guard("keytao_voice_cancel", (), || {
        let Some(entry) = lookup_handle(handle) else {
            return;
        };
        entry.lock().cancel();
    });
}

/// Snapshot the current voice view as JSON (`{epoch, dictation, phase, text, level, active}`).
/// Free the returned string with `keytao_free_string()`. Returns null for invalid handles.
#[no_mangle]
pub extern "C" fn keytao_voice_view_json(handle: *mut c_void) -> *mut c_char {
    guard("keytao_voice_view_json", std::ptr::null_mut(), || {
        let Some(entry) = lookup_handle(handle) else {
            return std::ptr::null_mut();
        };
        let mut dictation = entry.lock();
        let view = dictation.view();
        let active = dictation.is_active();
        let payload = serde_json::json!({
            "epoch": view.epoch,
            "dictation": view.dictation,
            "phase": view.phase,
            "text": view.text,
            "level": view.level,
            "active": active,
        });
        serde_json::to_string(&payload)
            .ok()
            .as_deref()
            .map_or(std::ptr::null_mut(), to_cstring)
    })
}

/// Take the completed recognition text at most once.
/// Free a non-null string with `keytao_free_string()`. Returns null when none is ready.
#[no_mangle]
pub extern "C" fn keytao_voice_take_text(handle: *mut c_void) -> *mut c_char {
    guard("keytao_voice_take_text", std::ptr::null_mut(), || {
        let Some(entry) = lookup_handle(handle) else {
            return std::ptr::null_mut();
        };
        let text = entry.lock().take_text();
        text.as_deref().map_or(std::ptr::null_mut(), to_cstring)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::keytao_free_string;
    use keytao_core::speech_models::{
        InstalledSpeechModelManifest, SENSEVOICE_SMALL_FILE, SENSEVOICE_SMALL_FORMAT,
        manifest_path, version_dir,
    };
    use std::ffi::CString;
    use std::os::unix::fs::PermissionsExt;
    use std::sync::Mutex as StdMutex;
    use std::time::{Duration, Instant};

    static ENV_LOCK: StdMutex<()> = StdMutex::new(());

    fn temp_dir(label: &str) -> PathBuf {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "keytao-ffi-voice-{label}-{}-{now}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_fake_installed_model(models_root: &Path) -> PathBuf {
        let dir_name = "2026-12-29-test";
        let ver = version_dir(models_root, SENSEVOICE_SMALL_ID, dir_name).unwrap();
        std::fs::create_dir_all(&ver).unwrap();
        let file_path = ver.join(SENSEVOICE_SMALL_FILE);
        let payload = b"fake-sensevoice-model";
        std::fs::write(&file_path, payload).unwrap();
        let manifest = InstalledSpeechModelManifest {
            version: dir_name.into(),
            dir: dir_name.into(),
            file_name: SENSEVOICE_SMALL_FILE.into(),
            size: payload.len() as u64,
            sha256: "a".repeat(64),
            format: SENSEVOICE_SMALL_FORMAT.into(),
        };
        let manifest_file = manifest_path(models_root, SENSEVOICE_SMALL_ID).unwrap();
        std::fs::write(&manifest_file, serde_json::to_vec(&manifest).unwrap()).unwrap();
        file_path
    }

    fn write_fake_helper(dir: &Path, name: &str, mode: &str) -> PathBuf {
        let path = dir.join(name);
        let script = format!(
            r#"#!/usr/bin/env python3
import json, struct, sys

mode = {mode:?}
inp = sys.stdin.buffer
out = sys.stdout.buffer

def read_frame():
    hdr = inp.read(5)
    if len(hdr) < 5:
        return None
    ft, ln = struct.unpack('<BI', hdr)
    payload = inp.read(ln)
    if len(payload) < ln:
        return None
    return ft, payload

def write_frame(ft, obj):
    raw = json.dumps(obj, ensure_ascii=False).encode('utf-8')
    out.write(struct.pack('<BI', ft, len(raw)) + raw)
    out.flush()

audio_samples = 0
active_id = 0

while True:
    frame = read_frame()
    if frame is None:
        break
    ft, payload = frame
    if ft == 1:  # start
        msg = json.loads(payload.decode('utf-8'))
        active_id = msg['id']
        audio_samples = 0
        if mode == 'die':
            sys.exit(1)
        if mode == 'garbage':
            out.write(b'\xff\xff\xff\xff\xffbad')
            out.flush()
            sys.exit(0)
        if mode == 'slow_ready':
            import time
            time.sleep(0.25)
            write_frame(0x11, {{'id': active_id}})  # ready
            write_frame(0x12, {{'id': active_id, 'fixed': '慢启动', 'open': '', 'level': 0.5, 'heard': True}})
            continue
        if mode == 'slow_exit':
            write_frame(0x11, {{'id': active_id}})
            while read_frame() is not None:
                pass
            import time
            time.sleep(0.35)
            sys.exit(0)
        write_frame(0x11, {{'id': active_id}})  # ready
        write_frame(0x12, {{'id': active_id, 'fixed': '你好', 'open': '', 'level': 0.4, 'heard': True}})
    elif ft == 2:  # audio
        audio_samples += len(payload) // 2
        if active_id:
            write_frame(0x12, {{'id': active_id, 'fixed': '你好', 'open': f'({{audio_samples}})', 'level': 0.7, 'heard': True}})
    elif ft == 3:  # finish
        msg = json.loads(payload.decode('utf-8'))
        fid = msg['id']
        write_frame(0x13, {{'id': fid, 'text': f'你好世界:{{audio_samples}}'}})
        write_frame(0x14, {{'id': fid, 'text': f'你好世界:{{audio_samples}}'}})
    elif ft == 4:  # cancel
        active_id = 0
"#
        );
        std::fs::write(&path, script).unwrap();
        let mut perms = std::fs::metadata(&path).unwrap().permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&path, perms).unwrap();
        path
    }

    fn read_view(handle: *mut c_void) -> serde_json::Value {
        let ptr = keytao_voice_view_json(handle);
        assert!(!ptr.is_null(), "expected non-null view_json");
        let raw = c_string_arg(ptr, "view_json").unwrap();
        unsafe { keytao_free_string(ptr) };
        serde_json::from_str(&raw).unwrap()
    }

    fn take_text(handle: *mut c_void) -> Option<String> {
        let ptr = keytao_voice_take_text(handle);
        if ptr.is_null() {
            return None;
        }
        let text = c_string_arg(ptr, "take_text").unwrap();
        unsafe { keytao_free_string(ptr) };
        Some(text)
    }

    fn wait_until(timeout: Duration, mut pred: impl FnMut() -> bool) -> bool {
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            if pred() {
                return true;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        pred()
    }

    #[test]
    fn null_and_freed_handles_are_harmless() {
        assert!(keytao_voice_new(std::ptr::null()).is_null());
        let empty = CString::new("   ").unwrap();
        assert!(keytao_voice_new(empty.as_ptr()).is_null());

        let null = std::ptr::null_mut();
        keytao_voice_toggle(null);
        unsafe {
            keytao_voice_push(null, [1i16, 2, 3].as_ptr(), 3);
            keytao_voice_push(null, std::ptr::null(), 3);
        }
        keytao_voice_cancel(null);
        assert!(keytao_voice_view_json(null).is_null());
        assert!(keytao_voice_take_text(null).is_null());
        keytao_voice_free(null);

        let dir = temp_dir("null-freed");
        let helper_file = dir.join("fake-helper");
        std::fs::write(&helper_file, b"#!/bin/sh\n").unwrap();
        let helper = CString::new(helper_file.to_string_lossy().as_ref()).unwrap();
        let handle = keytao_voice_new(helper.as_ptr());
        assert!(!handle.is_null());
        keytao_voice_free(handle);
        // Double free and post-free calls must all be harmless no-ops.
        keytao_voice_free(handle);
        keytao_voice_toggle(handle);
        unsafe { keytao_voice_push(handle, [1i16, 2].as_ptr(), 2) };
        keytao_voice_cancel(handle);
        assert!(keytao_voice_view_json(handle).is_null());
        assert!(keytao_voice_take_text(handle).is_null());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn missing_model_reports_no_model_without_blocking() {
        let _guard = ENV_LOCK.lock().unwrap();
        let dir = temp_dir("no-model");
        unsafe { std::env::set_var("KEYTAO_SPEECH_MODELS_DIR", &dir) };

        let helper_file = dir.join("fake-helper");
        std::fs::write(&helper_file, b"#!/bin/sh\n").unwrap();
        let helper = CString::new(helper_file.to_string_lossy().as_ref()).unwrap();
        let t0 = Instant::now();
        let handle = keytao_voice_new(helper.as_ptr());
        assert!(t0.elapsed() < Duration::from_millis(50));
        assert!(!handle.is_null());

        let t1 = Instant::now();
        keytao_voice_toggle(handle);
        assert!(t1.elapsed() < Duration::from_millis(50));

        let view = read_view(handle);
        assert_eq!(view["phase"], "no_model");
        assert_eq!(view["active"], true);
        assert_eq!(take_text(handle), None);

        keytao_voice_cancel(handle);
        let cleared = read_view(handle);
        assert_eq!(cleared["phase"], "hidden");
        assert_eq!(cleared["active"], false);

        keytao_voice_free(handle);
        unsafe { std::env::remove_var("KEYTAO_SPEECH_MODELS_DIR") };
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn fake_helper_round_trip_push_cancel_crash_and_nonblocking() {
        let _guard = ENV_LOCK.lock().unwrap();
        let dir = temp_dir("roundtrip");
        let models_root = dir.join("models");
        std::fs::create_dir_all(&models_root).unwrap();
        let _model_file = write_fake_installed_model(&models_root);
        let helper_path = write_fake_helper(&dir, "fake-helper.py", "normal");
        unsafe { std::env::set_var("KEYTAO_SPEECH_MODELS_DIR", &models_root) };

        let c_helper = CString::new(helper_path.to_string_lossy().as_ref()).unwrap();
        let handle = keytao_voice_new(c_helper.as_ptr());
        assert!(!handle.is_null());

        // Start listening (must not block).
        let t_toggle = Instant::now();
        keytao_voice_toggle(handle);
        assert!(
            t_toggle.elapsed() < Duration::from_millis(50),
            "keytao_voice_toggle blocked for {:?}",
            t_toggle.elapsed()
        );

        assert!(wait_until(Duration::from_secs(3), || {
            let v = read_view(handle);
            v["phase"] == "listening" && v["text"] == "你好"
        }));

        // Push audio samples (must not block) and verify helper receives them.
        let samples = vec![1000i16; 320];
        let t_push = Instant::now();
        unsafe { keytao_voice_push(handle, samples.as_ptr(), samples.len()) };
        assert!(
            t_push.elapsed() < Duration::from_millis(50),
            "keytao_voice_push blocked for {:?}",
            t_push.elapsed()
        );
        // Null/zero push is harmless.
        unsafe {
            keytao_voice_push(handle, std::ptr::null(), 10);
            keytao_voice_push(handle, samples.as_ptr(), 0);
        }

        assert!(wait_until(Duration::from_secs(3), || {
            let v = read_view(handle);
            v["text"] == "你好(320)"
        }));

        // Toggle to finish -> converting -> done; text handed out once.
        let t_finish = Instant::now();
        keytao_voice_toggle(handle);
        assert!(t_finish.elapsed() < Duration::from_millis(50));

        assert!(wait_until(Duration::from_secs(3), || {
            read_view(handle)["phase"] == "hidden"
        }));
        let t_take = Instant::now();
        let text = take_text(handle);
        assert!(t_take.elapsed() < Duration::from_millis(50));
        assert_eq!(text.as_deref(), Some("你好世界:320"));
        assert_eq!(take_text(handle), None, "take_text must return text once");

        // Second dictation cancelled mid-listening writes nothing.
        keytao_voice_toggle(handle);
        assert!(wait_until(Duration::from_secs(3), || {
            read_view(handle)["phase"] == "listening"
        }));
        let t_cancel = Instant::now();
        keytao_voice_cancel(handle);
        assert!(t_cancel.elapsed() < Duration::from_millis(50));
        assert_eq!(read_view(handle)["phase"], "hidden");
        assert_eq!(take_text(handle), None);

        keytao_voice_free(handle);

        // Crashing helper transitions to failed.
        let die_path = write_fake_helper(&dir, "die-helper.py", "die");
        let c_die = CString::new(die_path.to_string_lossy().as_ref()).unwrap();
        let die_handle = keytao_voice_new(c_die.as_ptr());
        keytao_voice_toggle(die_handle);
        assert!(wait_until(Duration::from_secs(3), || {
            read_view(die_handle)["phase"] == "failed"
        }));
        keytao_voice_free(die_handle);

        // Nonsense frame helper transitions to failed.
        let bad_path = write_fake_helper(&dir, "bad-helper.py", "garbage");
        let c_bad = CString::new(bad_path.to_string_lossy().as_ref()).unwrap();
        let bad_handle = keytao_voice_new(c_bad.as_ptr());
        keytao_voice_toggle(bad_handle);
        assert!(wait_until(Duration::from_secs(3), || {
            read_view(bad_handle)["phase"] == "failed"
        }));
        keytao_voice_free(bad_handle);

        unsafe { std::env::remove_var("KEYTAO_SPEECH_MODELS_DIR") };
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn voice_new_rejects_relative_missing_and_directory_paths() {
        let dir = temp_dir("path-validation");
        let rel = CString::new("keytao-voice").unwrap();
        assert!(
            keytao_voice_new(rel.as_ptr()).is_null(),
            "relative binary name must be rejected"
        );
        let rel_dot = CString::new("./keytao-voice").unwrap();
        assert!(
            keytao_voice_new(rel_dot.as_ptr()).is_null(),
            "relative dot path must be rejected"
        );
        let missing = CString::new(dir.join("missing-helper").to_string_lossy().as_ref()).unwrap();
        assert!(
            keytao_voice_new(missing.as_ptr()).is_null(),
            "nonexistent absolute path must be rejected"
        );
        let dir_c = CString::new(dir.to_string_lossy().as_ref()).unwrap();
        assert!(
            keytao_voice_new(dir_c.as_ptr()).is_null(),
            "directory path must be rejected"
        );

        let file = dir.join("fake-bin");
        std::fs::write(&file, b"#!/bin/sh\n").unwrap();
        let file_c = CString::new(file.to_string_lossy().as_ref()).unwrap();
        let handle = keytao_voice_new(file_c.as_ptr());
        assert!(!handle.is_null(), "existing absolute file must be accepted");
        keytao_voice_free(handle);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn voice_free_and_last_ref_drop_never_block_caller_or_audio_thread() {
        let _guard = ENV_LOCK.lock().unwrap();
        let dir = temp_dir("nonblocking-free");
        let models_root = dir.join("models");
        std::fs::create_dir_all(&models_root).unwrap();
        let _model_file = write_fake_installed_model(&models_root);
        let slow_helper = write_fake_helper(&dir, "slow-helper.py", "slow_exit");
        unsafe { std::env::set_var("KEYTAO_SPEECH_MODELS_DIR", &models_root) };

        let c_helper = CString::new(slow_helper.to_string_lossy().as_ref()).unwrap();
        let handle = keytao_voice_new(c_helper.as_ptr());
        assert!(!handle.is_null());
        keytao_voice_toggle(handle);
        assert!(wait_until(Duration::from_secs(3), || {
            read_view(handle)["phase"] == "listening"
        }));

        // Simulate concurrent sound thread holding the last Arc when keytao_voice_free runs.
        let audio_ref = lookup_handle(handle).expect("handle must exist");
        let t_free = Instant::now();
        keytao_voice_free(handle);
        assert!(
            t_free.elapsed() < Duration::from_millis(50),
            "keytao_voice_free blocked for {:?}",
            t_free.elapsed()
        );

        let t_audio_drop = Instant::now();
        drop(audio_ref);
        assert!(
            t_audio_drop.elapsed() < Duration::from_millis(50),
            "dropping last handle ref on audio thread blocked for {:?}",
            t_audio_drop.elapsed()
        );

        // Also test normal free when caller holds the last ref directly.
        let handle2 = keytao_voice_new(c_helper.as_ptr());
        assert!(!handle2.is_null());
        keytao_voice_toggle(handle2);
        assert!(wait_until(Duration::from_secs(3), || {
            read_view(handle2)["phase"] == "listening"
        }));
        let t_free2 = Instant::now();
        keytao_voice_free(handle2);
        assert!(
            t_free2.elapsed() < Duration::from_millis(50),
            "direct keytao_voice_free blocked for {:?}",
            t_free2.elapsed()
        );

        // Give detached drop threads a moment to reap children before removing temp dir.
        std::thread::sleep(Duration::from_millis(450));
        unsafe { std::env::remove_var("KEYTAO_SPEECH_MODELS_DIR") };
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn view_json_reports_active_during_starting_before_ready() {
        let _guard = ENV_LOCK.lock().unwrap();
        let dir = temp_dir("starting-active");
        let models_root = dir.join("models");
        std::fs::create_dir_all(&models_root).unwrap();
        let _model_file = write_fake_installed_model(&models_root);
        let slow_ready = write_fake_helper(&dir, "slow-ready-helper.py", "slow_ready");
        unsafe { std::env::set_var("KEYTAO_SPEECH_MODELS_DIR", &models_root) };

        let c_helper = CString::new(slow_ready.to_string_lossy().as_ref()).unwrap();
        let handle = keytao_voice_new(c_helper.as_ptr());
        assert!(!handle.is_null());

        let idle_view = read_view(handle);
        assert_eq!(idle_view["phase"], "hidden");
        assert_eq!(idle_view["active"], false);

        keytao_voice_toggle(handle);
        let starting_view = read_view(handle);
        assert_eq!(starting_view["phase"], "hidden");
        assert_eq!(
            starting_view["active"], true,
            "Starting stage must report phase=hidden with active=true"
        );

        assert!(wait_until(Duration::from_secs(3), || {
            let v = read_view(handle);
            v["phase"] == "listening" && v["active"] == true && v["text"] == "慢启动"
        }));

        keytao_voice_cancel(handle);
        let cancelled = read_view(handle);
        assert_eq!(cancelled["phase"], "hidden");
        assert_eq!(cancelled["active"], false);

        keytao_voice_free(handle);
        unsafe { std::env::remove_var("KEYTAO_SPEECH_MODELS_DIR") };
        let _ = std::fs::remove_dir_all(&dir);
    }
}
