use std::ffi::{CString, c_char, c_int, c_void};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::sync::Arc;
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use crate::mic::{AudioChunk, CHUNK_SAMPLES, MicError, PendingMic, SAMPLE_RATE, StopSignal};

const PA_SAMPLE_S16LE: c_int = 3;
const PA_STREAM_RECORD: c_int = 2;
const PA_ERR_ACCESS: c_int = 1;
const PULSE_SIMPLE_SONAME: &str = "libpulse-simple.so.0";

/// Cap post-finish catch-up at 250 ms so we stay within the helper's 300 ms channel drain window.
const FINISH_DRAIN_CAP_MS: u64 = 250;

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

type PaSimpleGetLatencyFn = unsafe extern "C" fn(s: *mut PaSimple, error: *mut c_int) -> u64;

type PaSimpleFreeFn = unsafe extern "C" fn(s: *mut PaSimple);

struct PulseLib {
    handle: *mut c_void,
    new_fn: PaSimpleNewFn,
    read_fn: PaSimpleReadFn,
    get_latency_fn: Option<PaSimpleGetLatencyFn>,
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
        let latency_sym = load_symbol(handle, b"pa_simple_get_latency\0");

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
        let get_latency_fn: Option<PaSimpleGetLatencyFn> =
            latency_sym.map(|p| unsafe { std::mem::transmute(p) });

        Ok(Self {
            handle,
            new_fn,
            read_fn,
            get_latency_fn,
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

pub fn start_open_mic() -> Result<PendingMic, MicError> {
    let (ready_tx, ready_rx) = mpsc::sync_channel::<Result<(), MicError>>(1);
    let (audio_tx, audio_rx) = mpsc::channel::<AudioChunk>();
    let (done_tx, done_rx) = mpsc::sync_channel::<()>(1);
    let stop = StopSignal::new();
    let stop_w = Arc::clone(&stop);

    thread::Builder::new()
        .name("keytao-voice-pulse".into())
        .spawn(move || {
            capture_thread(ready_tx, audio_tx, stop_w, done_tx);
        })
        .map_err(|_| MicError::Failed)?;

    Ok(PendingMic::new(ready_rx, audio_rx, stop, done_rx))
}

fn capture_thread(
    ready_tx: mpsc::SyncSender<Result<(), MicError>>,
    audio_tx: mpsc::Sender<AudioChunk>,
    stop: Arc<StopSignal>,
    done_tx: mpsc::SyncSender<()>,
) {
    // Bound first so it is dropped last (after `pa_simple_free` and `dlclose`).
    let _done = done_tx;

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

    if stop.is_stopped() || ready_tx.send(Ok(())).is_err() {
        // SAFETY: `stream` is non-null and owned solely by this thread; freed before `lib` drops.
        unsafe { (lib.free_fn)(stream) };
        return;
    }

    let stream_started = Instant::now();
    let mut samples_read: u64 = 0;
    let mut drain_target: Option<(u64, Instant)> = None;
    let mut buf = vec![0u8; CHUNK_SAMPLES * 2];

    loop {
        if stop.is_cancel() {
            break;
        }
        if let Some(finish_at) = stop.finish_at() {
            let (target_samples, deadline) = *drain_target.get_or_insert_with(|| {
                let elapsed_samples = ((finish_at.saturating_duration_since(stream_started))
                    .as_secs_f64()
                    * SAMPLE_RATE as f64)
                    .ceil() as u64;
                let latency_samples = lib.get_latency_fn.map_or(0, |f| {
                    let mut lat_err: c_int = 0;
                    // SAFETY: `stream` is a valid `PaSimple` handle owned on this thread.
                    let usec = unsafe { f(stream, &mut lat_err) };
                    if lat_err != 0 || usec == u64::MAX {
                        0
                    } else {
                        usec.saturating_mul(SAMPLE_RATE as u64).div_ceil(1_000_000)
                    }
                });
                let desired = elapsed_samples.max(samples_read.saturating_add(latency_samples));
                let max_extra = (SAMPLE_RATE as u64) * FINISH_DRAIN_CAP_MS / 1000;
                (
                    desired.min(samples_read.saturating_add(max_extra)),
                    finish_at + Duration::from_millis(FINISH_DRAIN_CAP_MS),
                )
            });
            if samples_read >= target_samples || Instant::now() >= deadline {
                break;
            }
        }

        let mut read_err: c_int = 0;
        // SAFETY: `stream` is valid and `buf` is writable for `buf.len()` bytes.
        let rc = unsafe { (lib.read_fn)(stream, buf.as_mut_ptr().cast(), buf.len(), &mut read_err) };
        if rc < 0 {
            let _ = audio_tx.send(AudioChunk::DeviceLost);
            break;
        }
        if stop.is_cancel() {
            break;
        }
        let mut samples = Vec::with_capacity(CHUNK_SAMPLES);
        for &pair in buf.as_chunks::<2>().0 {
            samples.push(i16::from_le_bytes(pair));
        }
        samples_read += samples.len() as u64;
        if audio_tx.send(AudioChunk::Samples(samples)).is_err() {
            break;
        }
    }

    // SAFETY: `stream` is non-null, no longer read, and freed before `lib` is `dlclose`d on drop.
    unsafe { (lib.free_fn)(stream) };
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::PathBuf;
    use std::process::Command;
    use std::sync::Mutex;

    static PULSE_ENV_LOCK: Mutex<()> = Mutex::new(());

    const FAKE_PULSE_C: &str = r#"
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>

typedef struct {
    int mode;
    uint32_t chunks_read;
    uint64_t latency_us;
} FakePa;

static void append_log(const char *ev) {
    const char *log_path = getenv("KEYTAO_FAKE_PULSE_LOG");
    if (!log_path || !log_path[0]) return;
    FILE *f = fopen(log_path, "a");
    if (f) {
        fprintf(f, "%s\n", ev);
        fclose(f);
    }
}

void *pa_simple_new(
    const char *server,
    const char *name,
    int dir,
    const char *dev,
    const char *stream_name,
    const void *ss,
    const void *map,
    const void *attr,
    int *error
) {
    (void)server; (void)name; (void)dir; (void)dev; (void)stream_name;
    (void)ss; (void)map; (void)attr;
    const char *mode = getenv("KEYTAO_FAKE_PULSE_MODE");
    if (!mode) mode = "normal";
    if (strcmp(mode, "hang_new") == 0) {
        append_log("new_hang");
        for (;;) sleep(60);
    }
    if (strcmp(mode, "err_access") == 0) {
        if (error) *error = 1;
        return NULL;
    }
    FakePa *pa = (FakePa *)calloc(1, sizeof(FakePa));
    if (!pa) return NULL;
    if (strcmp(mode, "hang_read") == 0) pa->mode = 1;
    else if (strcmp(mode, "fail_read") == 0) pa->mode = 2;
    else if (strcmp(mode, "delayed_tail") == 0) {
        pa->mode = 3;
        pa->latency_us = 80000; /* 80 ms = 4 chunks of 20 ms buffered */
    } else pa->mode = 0;
    append_log("new");
    return pa;
}

int pa_simple_read(void *s, void *data, size_t bytes, int *error) {
    FakePa *pa = (FakePa *)s;
    if (pa->mode == 1) {
        append_log("read_hang");
        for (;;) sleep(60);
    }
    if (pa->mode == 2) {
        if (error) *error = 5;
        append_log("read_fail");
        return -1;
    }
    usleep(10000);
    int16_t *out = (int16_t *)data;
    size_t n = bytes / 2;
    int16_t tag = (int16_t)(pa->chunks_read + 1);
    for (size_t i = 0; i < n; i++) out[i] = tag;
    pa->chunks_read++;
    return 0;
}

uint64_t pa_simple_get_latency(void *s, int *error) {
    FakePa *pa = (FakePa *)s;
    if (error) *error = 0;
    return pa->latency_us;
}

void pa_simple_free(void *s) {
    append_log("free");
    free(s);
}
"#;

    struct FakePulseLib {
        c_path: PathBuf,
        lib_path: PathBuf,
        log_path: PathBuf,
    }

    impl FakePulseLib {
        fn build(tag: &str) -> Self {
            let dir = std::env::temp_dir();
            let pid = std::process::id();
            let ext = if cfg!(target_os = "macos") { "dylib" } else { "so" };
            let c_path = dir.join(format!("keytao-fake-pulse-{pid}-{tag}.c"));
            let lib_path = dir.join(format!("keytao-fake-pulse-{pid}-{tag}.{ext}"));
            let log_path = dir.join(format!("keytao-fake-pulse-{pid}-{tag}.log"));
            let _ = fs::remove_file(&log_path);
            fs::write(&c_path, FAKE_PULSE_C).expect("write fake pulse C source");
            let status = Command::new("cc")
                .args(["-shared", "-fPIC", "-O1"])
                .arg(&c_path)
                .arg("-o")
                .arg(&lib_path)
                .status()
                .expect("run cc to compile fake libpulse-simple");
            assert!(status.success(), "cc failed to compile fake libpulse-simple");
            Self {
                c_path,
                lib_path,
                log_path,
            }
        }

        fn log(&self) -> String {
            fs::read_to_string(&self.log_path).unwrap_or_default()
        }
    }

    impl Drop for FakePulseLib {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.c_path);
            let _ = fs::remove_file(&self.lib_path);
            let _ = fs::remove_file(&self.log_path);
        }
    }

    fn set_env(lib: &FakePulseLib, mode: &str) {
        // SAFETY: Serialized by `PULSE_ENV_LOCK` across all tests in this module.
        unsafe {
            std::env::set_var("KEYTAO_PULSE_SIMPLE", &lib.lib_path);
            std::env::set_var("KEYTAO_FAKE_PULSE_MODE", mode);
            std::env::set_var("KEYTAO_FAKE_PULSE_LOG", &lib.log_path);
        }
    }

    fn clear_env() {
        // SAFETY: Serialized by `PULSE_ENV_LOCK` across all tests in this module.
        unsafe {
            std::env::remove_var("KEYTAO_PULSE_SIMPLE");
            std::env::remove_var("KEYTAO_FAKE_PULSE_MODE");
            std::env::remove_var("KEYTAO_FAKE_PULSE_LOG");
        }
    }

    #[test]
    fn fake_pulse_normal_and_finish_drain() {
        let _guard = PULSE_ENV_LOCK.lock().unwrap();
        let lib = FakePulseLib::build("normal");
        set_env(&lib, "normal");

        let pending = start_open_mic().expect("spawn");
        let stream = pending
            .wait_timeout(Duration::from_secs(2))
            .expect("normal open must succeed");
        let first = stream
            .rx
            .recv_timeout(Duration::from_secs(1))
            .expect("first chunk");
        assert!(matches!(first, AudioChunk::Samples(ref s) if s.len() == CHUNK_SAMPLES && s[0] == 1));
        assert!(stream.close(Duration::from_millis(300)), "normal close must finish cleanly");
        assert!(lib.log().contains("new") && lib.log().contains("free"));

        // Finish drain with buffered latency reads remaining chunks before closing.
        let lib2 = FakePulseLib::build("tail");
        set_env(&lib2, "delayed_tail");
        let pending2 = start_open_mic().expect("spawn");
        let stream2 = pending2
            .wait_timeout(Duration::from_secs(2))
            .expect("delayed_tail open");
        let first2 = stream2
            .rx
            .recv_timeout(Duration::from_secs(1))
            .expect("first chunk");
        assert!(matches!(first2, AudioChunk::Samples(ref s) if s[0] == 1));
        stream2.request_finish();
        let mut drained = 0usize;
        let deadline = Instant::now() + Duration::from_millis(300);
        while let Some(rem) = deadline.checked_duration_since(Instant::now()) {
            match stream2.rx.recv_timeout(rem) {
                Ok(AudioChunk::Samples(_)) => drained += 1,
                _ => break,
            }
        }
        assert!(
            drained >= 4,
            "finish drain must read buffered latency chunks (>= 4), got {drained}"
        );
        assert!(stream2.close(Duration::from_millis(300)));
        assert!(lib2.log().contains("free"));
        clear_env();
    }

    #[test]
    fn fake_pulse_new_hangs_times_out_and_reports_hung() {
        let _guard = PULSE_ENV_LOCK.lock().unwrap();
        let lib = FakePulseLib::build("hang_new");
        set_env(&lib, "hang_new");

        let t0 = Instant::now();
        let pending = start_open_mic().expect("spawn");
        let res = pending.wait_timeout(Duration::from_millis(120));
        let elapsed = t0.elapsed();
        assert!(
            elapsed < Duration::from_millis(400),
            "hang_new wait_timeout blocked for {elapsed:?}"
        );
        assert!(matches!(res, Err((MicError::NoMicrophone, true))));
        clear_env();
    }

    #[test]
    fn fake_pulse_read_hangs_close_does_not_deadlock() {
        let _guard = PULSE_ENV_LOCK.lock().unwrap();
        let lib = FakePulseLib::build("hang_read");
        set_env(&lib, "hang_read");

        let pending = start_open_mic().expect("spawn");
        let stream = pending
            .wait_timeout(Duration::from_secs(2))
            .expect("open succeeds before read hangs");
        thread::sleep(Duration::from_millis(30));

        let t0 = Instant::now();
        let closed = stream.close(Duration::from_millis(120));
        let elapsed = t0.elapsed();
        assert!(!closed, "hung pa_simple_read must report closed=false");
        assert!(
            elapsed < Duration::from_millis(300),
            "close() must respect timeout, took {elapsed:?}"
        );
        clear_env();
    }

    #[test]
    fn fake_pulse_read_fails_emits_device_lost() {
        let _guard = PULSE_ENV_LOCK.lock().unwrap();
        let lib = FakePulseLib::build("fail_read");
        set_env(&lib, "fail_read");

        let pending = start_open_mic().expect("spawn");
        let stream = pending
            .wait_timeout(Duration::from_secs(2))
            .expect("open succeeds before read fails");
        let chunk = stream
            .rx
            .recv_timeout(Duration::from_secs(1))
            .expect("device lost chunk");
        assert!(matches!(chunk, AudioChunk::DeviceLost));
        assert!(stream.close(Duration::from_millis(300)));
        assert!(lib.log().contains("free"));
        clear_env();
    }
}
