//! On-demand handwriting model downloader (Android `handwriting-small`, iPhone `handwriting-tiny`).
//!
//! Built on top of [`crate::download::download_with_progress_in_dir_with_prefix`]
//! and [`crate::http_client`]. Single file per platform, verified by exact byte
//! size and SHA-256 before atomic rename. Android coordinates App and `:ime`
//! processes with an advisory file lock; iOS never uses `flock` (avoiding
//! `0xdead10cc` kills in the App Group shared container) and relies on unique
//! temp files + atomic rename + 1-hour leftover cleanup. Desktop platforms do
//! not download any handwriting model.

use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant, SystemTime},
};
#[cfg(not(target_os = "ios"))]
use std::fs::{File, OpenOptions};

use serde::Serialize;

pub use keytao_handwriting::model_spec::{
    MODELS_DIR_NAME, android_models_dir, ios_models_dir, sha256_file_hex,
};

use crate::{
    Core, CoreEvent,
    cdn::CdnFile,
    download::{DOWNLOAD_CANCELLED, download_with_progress_in_dir_with_prefix},
    events::InstallProgress,
    http_client::{ClientProfile, cached_client},
};

pub const DOWNLOAD_STAGE: &str = "handwriting-model-download";
pub const DONE_STAGE: &str = "handwriting-model-done";
pub const SHARED_CONTAINER_ERROR: &str = "无法访问共享容器";

#[cfg(not(target_os = "ios"))]
const LOCK_FILE_NAME: &str = ".lock";
/// Prefix owned exclusively by Rust downloads so cleanup never touches files
/// staged elsewhere or belonging to another implementation (e.g. iOS Swift).
const RUST_TEMP_PREFIX: &str = ".keytao-hw-dl-";
/// On iOS (no `flock`), only remove temp leftovers older than one hour so a
/// concurrent download in another process is never disturbed.
#[cfg(any(target_os = "ios", test))]
const TEMP_LEFTOVER_MAX_AGE: Duration = Duration::from_secs(60 * 60);
/// Match `cdn.rs`: no short wall-clock total timeout; rely on 30 s data/read timeout.
const FILE_TIMEOUT: Duration = Duration::from_secs(24 * 60 * 60);
#[cfg(not(target_os = "ios"))]
const LOCK_POLL_INTERVAL: Duration = Duration::from_millis(25);
#[cfg(not(target_os = "ios"))]
const LOCK_TIMEOUT: Duration = Duration::from_secs(120);
const MAX_HANDWRITING_MODEL_BYTES: u64 = 32 * 1024 * 1024;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ModelTarget {
    pub id: String,
    pub file_name: String,
    pub size: u64,
    pub sha256: String,
    pub url: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HandwritingModelStatus {
    /// `"missing"` | `"downloading"` | `"ready"` | `"failed"` | `"unsupported"`
    pub state: String,
    pub id: String,
    pub file_name: String,
    pub size: u64,
    pub done: u64,
    pub total: u64,
    pub path: Option<String>,
    pub error: Option<String>,
}

impl HandwritingModelStatus {
    pub fn unsupported() -> Self {
        Self {
            state: "unsupported".into(),
            id: String::new(),
            file_name: String::new(),
            size: 0,
            done: 0,
            total: 0,
            path: None,
            error: None,
        }
    }

    pub fn failed(target: &ModelTarget, error: impl Into<String>) -> Self {
        Self {
            state: "failed".into(),
            id: target.id.clone(),
            file_name: target.file_name.clone(),
            size: target.size,
            done: 0,
            total: target.size,
            path: None,
            error: Some(error.into()),
        }
    }
}

struct ActiveRun {
    done: Arc<AtomicU64>,
    total: u64,
    cancel_tx: tokio::sync::watch::Sender<u64>,
    finished: Arc<tokio::sync::Notify>,
}

#[derive(Default)]
struct ManagerState {
    active: HashMap<PathBuf, Arc<ActiveRun>>,
    last_error: HashMap<PathBuf, String>,
    verified_cache: HashMap<PathBuf, (u64, Option<SystemTime>, String)>,
}

static MANAGER: OnceLock<Mutex<ManagerState>> = OnceLock::new();

fn manager() -> &'static Mutex<ManagerState> {
    MANAGER.get_or_init(|| Mutex::new(ManagerState::default()))
}

fn dir_key(dir: &Path) -> PathBuf {
    if let Ok(canon) = fs::canonicalize(dir) {
        return canon;
    }
    let mut cur = dir;
    let mut tail: Vec<&std::ffi::OsStr> = Vec::new();
    while let Some(parent) = cur.parent() {
        if let Some(name) = cur.file_name() {
            tail.push(name);
        }
        if let Ok(mut canon) = fs::canonicalize(parent) {
            for seg in tail.into_iter().rev() {
                canon.push(seg);
            }
            return canon;
        }
        cur = parent;
    }
    dir.to_path_buf()
}

fn target_from_spec(spec: &keytao_handwriting::ModelSpec) -> ModelTarget {
    ModelTarget {
        id: spec.id.to_string(),
        file_name: spec.file_name.to_string(),
        size: spec.size,
        sha256: spec.sha256.to_string(),
        url: spec.url(),
    }
}

/// Platform model spec for the current target (`None` on desktop).
pub fn current_platform_target() -> Option<ModelTarget> {
    keytao_handwriting::current_platform_model().map(target_from_spec)
}

fn target_for_platform(platform: crate::Platform) -> Option<ModelTarget> {
    match platform {
        crate::Platform::Android => Some(target_from_spec(&keytao_handwriting::SMALL_MODEL)),
        crate::Platform::Ios => Some(target_from_spec(&keytao_handwriting::TINY_MODEL)),
        _ => None,
    }
}

/// Resolve the handwriting models directory for the Flutter App (`Core`).
///
/// On iOS, the App Group `user_root` is mandatory so both the containing App
/// and keyboard extension see the same file; never falls back to the private
/// App sandbox.
pub fn models_dir_for_core(core: &Core, user_root: Option<&Path>) -> Option<PathBuf> {
    match core.env().platform {
        crate::Platform::Android => Some(android_models_dir(&core.env().data_dir)),
        crate::Platform::Ios => user_root.map(ios_models_dir),
        _ => None,
    }
}

fn exclude_from_ios_backup(path: &Path) {
    #[cfg(target_os = "ios")]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        // Standard Apple binary plist for NSURLIsExcludedFromBackupKey ("com.apple.backupd").
        const XATTR_NAME: &str = "com.apple.metadata:com_apple_backup_excludeItem";
        const VALUE: &[u8] = b"bplist00_\x10\x11com.apple.backupd\x08\x00\x00\x00\x00\x00\x00\x01\x01\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x1c";
        if let (Ok(c_path), Ok(c_name)) = (
            CString::new(path.as_os_str().as_bytes()),
            CString::new(XATTR_NAME),
        ) {
            unsafe {
                let _ = libc::setxattr(
                    c_path.as_ptr(),
                    c_name.as_ptr(),
                    VALUE.as_ptr().cast(),
                    VALUE.len(),
                    0,
                    0,
                );
            }
        }
    }
    #[cfg(not(target_os = "ios"))]
    {
        let _ = path;
    }
}

/// Check whether `models_dir/<file_name>` exists and matches `target.size` and `target.sha256`.
/// Uses an in-process `(len, mtime)` cache to avoid re-hashing on frequent polls while
/// still re-verifying whenever size or mtime changes.
pub fn is_valid_installed(models_dir: &Path, target: &ModelTarget) -> bool {
    let path = models_dir.join(&target.file_name);
    let Ok(meta) = fs::symlink_metadata(&path) else {
        return false;
    };
    if !meta.is_file() || meta.len() != target.size {
        return false;
    }
    let modified = meta.modified().ok();
    let key = dir_key(models_dir);
    {
        let guard = manager().lock().unwrap_or_else(|e| e.into_inner());
        if let Some((len, cached_mod, sha)) = guard.verified_cache.get(&key) {
            if *len == target.size
                && *cached_mod == modified
                && sha.eq_ignore_ascii_case(&target.sha256)
            {
                return true;
            }
        }
    }
    match sha256_file_hex(&path) {
        Ok((len, hex)) if len == target.size && hex.eq_ignore_ascii_case(&target.sha256) => {
            let mut guard = manager().lock().unwrap_or_else(|e| e.into_inner());
            guard.verified_cache.insert(key, (len, modified, hex));
            true
        }
        _ => false,
    }
}

/// Clean up leftover temp files created by Rust (`RUST_TEMP_PREFIX`).
/// When `min_age` is `Some(d)`, only files whose mtime is older than `d` are
/// removed (used on iOS where no file lock is held). Never deletes `.lock`,
/// the existing model file, or unrelated files.
fn cleanup_rust_temp_leftovers_with_age(models_dir: &Path, min_age: Option<Duration>) {
    let Ok(entries) = fs::read_dir(models_dir) else {
        return;
    };
    let now = SystemTime::now();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if !name.starts_with(RUST_TEMP_PREFIX) {
            continue;
        }
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        if let Some(max_age) = min_age {
            let Ok(modified) = meta.modified() else {
                continue;
            };
            let Ok(age) = now.duration_since(modified) else {
                continue;
            };
            if age < max_age {
                continue;
            }
        }
        let _ = fs::remove_file(&path);
    }
}

fn cleanup_rust_temp_leftovers(models_dir: &Path) {
    #[cfg(target_os = "ios")]
    cleanup_rust_temp_leftovers_with_age(models_dir, Some(TEMP_LEFTOVER_MAX_AGE));
    #[cfg(not(target_os = "ios"))]
    cleanup_rust_temp_leftovers_with_age(models_dir, None);
}

/// On Android/Unix (not iOS): if another process currently holds `.lock`,
/// return the current byte size of its in-progress Rust temp file. Uses a
/// shared non-blocking try-lock (`LOCK_SH`) so concurrent status readers never
/// collide with each other.
///
/// On iOS: never touches `.lock` (`0xdead10cc` safety); returns `None` so iOS
/// status reports only `ready`, `missing`, own `downloading`, or `failed`.
fn probe_other_process_download_bytes(models_dir: &Path) -> Option<u64> {
    #[cfg(target_os = "ios")]
    {
        let _ = models_dir;
        None
    }
    #[cfg(not(target_os = "ios"))]
    {
        let lock_path = models_dir.join(LOCK_FILE_NAME);
        let file = OpenOptions::new().read(true).open(&lock_path).ok()?;
        match file.try_lock_shared() {
            Ok(()) => None,
            Err(std::fs::TryLockError::WouldBlock) => {
                let mut best = 0u64;
                if let Ok(entries) = fs::read_dir(models_dir) {
                    for entry in entries.flatten() {
                        let name = entry.file_name();
                        if !name.to_string_lossy().starts_with(RUST_TEMP_PREFIX) {
                            continue;
                        }
                        if let Ok(meta) = fs::symlink_metadata(entry.path())
                            && meta.is_file()
                        {
                            best = best.max(meta.len());
                        }
                    }
                }
                Some(best)
            }
            Err(std::fs::TryLockError::Error(_)) => None,
        }
    }
}

#[cfg(target_os = "ios")]
struct DirFileLock;

#[cfg(target_os = "ios")]
impl DirFileLock {
    async fn acquire(
        models_dir: &Path,
        _cancel_rx: Option<&mut tokio::sync::watch::Receiver<u64>>,
    ) -> Result<Self, String> {
        fs::create_dir_all(models_dir).map_err(|_| "无法创建手写模型目录".to_string())?;
        exclude_from_ios_backup(models_dir);
        Ok(Self)
    }
}

#[cfg(not(target_os = "ios"))]
struct DirFileLock {
    _file: File,
}

#[cfg(not(target_os = "ios"))]
impl DirFileLock {
    async fn acquire(
        models_dir: &Path,
        mut cancel_rx: Option<&mut tokio::sync::watch::Receiver<u64>>,
    ) -> Result<Self, String> {
        fs::create_dir_all(models_dir).map_err(|_| "无法创建手写模型目录".to_string())?;
        exclude_from_ios_backup(models_dir);
        let lock_path = models_dir.join(LOCK_FILE_NAME);
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&lock_path)
            .map_err(|_| "无法锁定手写模型目录".to_string())?;
        let deadline = Instant::now() + LOCK_TIMEOUT;
        loop {
            if let Some(rx) = cancel_rx.as_deref_mut()
                && *rx.borrow() != 0
            {
                return Err(DOWNLOAD_CANCELLED.to_string());
            }
            match file.try_lock() {
                Ok(()) => return Ok(Self { _file: file }),
                Err(std::fs::TryLockError::WouldBlock) => {
                    if Instant::now() >= deadline {
                        return Err("手写模型正在被另一进程更新，请稍后重试".to_string());
                    }
                    if let Some(rx) = cancel_rx.as_deref_mut() {
                        tokio::select! {
                            biased;
                            _ = rx.changed() => return Err(DOWNLOAD_CANCELLED.to_string()),
                            _ = tokio::time::sleep(LOCK_POLL_INTERVAL) => {}
                        }
                    } else {
                        tokio::time::sleep(LOCK_POLL_INTERVAL).await;
                    }
                }
                Err(std::fs::TryLockError::Error(err))
                    if err.kind() == std::io::ErrorKind::Unsupported =>
                {
                    return Ok(Self { _file: file });
                }
                Err(_) => return Err("无法锁定手写模型目录".to_string()),
            }
        }
    }
}

/// Convert any internal/OS/reqwest failure string into a short Chinese sentence
/// with no raw English system error text.
fn short_chinese_error(raw: &str) -> String {
    if raw == DOWNLOAD_CANCELLED {
        return DOWNLOAD_CANCELLED.to_string();
    }
    if raw.contains(SHARED_CONTAINER_ERROR) {
        return SHARED_CONTAINER_ERROR.to_string();
    }
    if raw.contains("校验") || raw.contains("digest") || raw.contains("sha256") {
        return "文件校验失败，请重试".to_string();
    }
    if raw.contains("大小") {
        return "文件大小不符，请重试".to_string();
    }
    if raw.contains("超时") || raw.to_ascii_lowercase().contains("timed out") {
        return "下载超时，请重试".to_string();
    }
    let lower = raw.to_ascii_lowercase();
    if lower.contains("no space left")
        || lower.contains("storage full")
        || lower.contains("enospc")
        || raw.contains("空间不足")
    {
        return "存储空间不足，请清理后重试".to_string();
    }
    if raw.contains("另一进程") {
        return "手写模型正在被另一进程更新，请稍后重试".to_string();
    }
    if raw.starts_with("无法创建手写模型目录") || raw.starts_with("无法锁定手写模型目录") {
        return raw.to_string();
    }
    if raw.contains("保存") {
        return "保存文件失败，请重试".to_string();
    }
    if raw.contains("HTTP") {
        return "下载失败，服务器返回错误，请重试".to_string();
    }
    if raw.contains("中断") {
        return "下载中断，请重试".to_string();
    }
    if raw.contains("服务器上的文件信息无效") {
        return "下载地址无效，请稍后重试".to_string();
    }
    "网络异常，请重试".to_string()
}

/// Inspect status for a specific directory and model target.
pub fn status_in_dir(models_dir: &Path, target: &ModelTarget) -> HandwritingModelStatus {
    let key = dir_key(models_dir);
    let active_snap = {
        let guard = manager().lock().unwrap_or_else(|e| e.into_inner());
        guard
            .active
            .get(&key)
            .map(|r| (r.done.load(Ordering::Relaxed), r.total))
    };
    if let Some((done, total)) = active_snap {
        return HandwritingModelStatus {
            state: "downloading".into(),
            id: target.id.clone(),
            file_name: target.file_name.clone(),
            size: target.size,
            done,
            total,
            path: None,
            error: None,
        };
    }

    // Checked before the lock: a complete model is ready even while someone still holds it.
    if is_valid_installed(models_dir, target) {
        let path = models_dir.join(&target.file_name);
        let mut guard = manager().lock().unwrap_or_else(|e| e.into_inner());
        guard.last_error.remove(&key);
        return HandwritingModelStatus {
            state: "ready".into(),
            id: target.id.clone(),
            file_name: target.file_name.clone(),
            size: target.size,
            done: target.size,
            total: target.size,
            path: Some(path.to_string_lossy().into_owned()),
            error: None,
        };
    }

    if let Some(other_done) = probe_other_process_download_bytes(models_dir) {
        return HandwritingModelStatus {
            state: "downloading".into(),
            id: target.id.clone(),
            file_name: target.file_name.clone(),
            size: target.size,
            done: other_done.min(target.size),
            total: target.size,
            path: None,
            error: None,
        };
    }

    let last_err = {
        let guard = manager().lock().unwrap_or_else(|e| e.into_inner());
        guard.last_error.get(&key).cloned()
    };
    if let Some(error) = last_err {
        return HandwritingModelStatus {
            state: "failed".into(),
            id: target.id.clone(),
            file_name: target.file_name.clone(),
            size: target.size,
            done: 0,
            total: target.size,
            path: None,
            error: Some(error),
        };
    }

    HandwritingModelStatus {
        state: "missing".into(),
        id: target.id.clone(),
        file_name: target.file_name.clone(),
        size: target.size,
        done: 0,
        total: target.size,
        path: None,
        error: None,
    }
}

/// Download (or join an in-flight download of) `target` into `models_dir`.
///
/// When `core` is `Some`, also emits `InstallProgress` events (`handwriting-model-download` /
/// `handwriting-model-done`) for the Flutter UI.
pub async fn download_in_dir(
    models_dir: &Path,
    target: &ModelTarget,
    core: Option<&Core>,
) -> HandwritingModelStatus {
    if is_valid_installed(models_dir, target) {
        return status_in_dir(models_dir, target);
    }

    let key = dir_key(models_dir);
    let (run, is_owner) = {
        let mut guard = manager().lock().unwrap_or_else(|e| e.into_inner());
        if let Some(existing) = guard.active.get(&key) {
            (Arc::clone(existing), false)
        } else {
            guard.last_error.remove(&key);
            let (cancel_tx, _) = tokio::sync::watch::channel(0u64);
            let run = Arc::new(ActiveRun {
                done: Arc::new(AtomicU64::new(0)),
                total: target.size,
                cancel_tx,
                finished: Arc::new(tokio::sync::Notify::new()),
            });
            guard.active.insert(key.clone(), Arc::clone(&run));
            (run, true)
        }
    };

    if !is_owner {
        let finished = run.finished.notified();
        // The owner may have finished before this waiter was registered.
        let still_running = manager()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .active
            .get(&key)
            .is_some_and(|active| Arc::ptr_eq(active, &run));
        if still_running {
            finished.await;
        }
        return status_in_dir(models_dir, target);
    }

    let result = perform_download_locked(models_dir, target, &run, core).await;

    {
        let mut guard = manager().lock().unwrap_or_else(|e| e.into_inner());
        guard.active.remove(&key);
        match &result {
            Ok(()) => {
                guard.last_error.remove(&key);
            }
            Err(msg) if msg == DOWNLOAD_CANCELLED => {
                guard.last_error.remove(&key);
            }
            Err(msg) => {
                guard.last_error.insert(key.clone(), short_chinese_error(msg));
            }
        }
    }
    run.finished.notify_waiters();

    if let Some(core) = core {
        let (percent, msg) = match &result {
            Ok(()) => (100, "手写识别模型已就绪".to_string()),
            Err(e) if e == DOWNLOAD_CANCELLED => (0, "已取消下载".to_string()),
            Err(e) => (0, short_chinese_error(e)),
        };
        core.emit(CoreEvent::InstallProgress(InstallProgress {
            stage: DONE_STAGE.into(),
            percent,
            message: msg,
        }));
    }

    status_in_dir(models_dir, target)
}

async fn perform_download_locked(
    models_dir: &Path,
    target: &ModelTarget,
    run: &ActiveRun,
    core: Option<&Core>,
) -> Result<(), String> {
    let mut cancel_rx = run.cancel_tx.subscribe();
    if *cancel_rx.borrow_and_update() != 0 {
        return Err(DOWNLOAD_CANCELLED.to_string());
    }

    let _lock = DirFileLock::acquire(models_dir, Some(&mut cancel_rx)).await?;
    let key = dir_key(models_dir);

    // Another process may have completed the download while we waited for `.lock`.
    if is_valid_installed(models_dir, target) {
        cleanup_rust_temp_leftovers(models_dir);
        return Ok(());
    }

    #[cfg(not(test))]
    {
        if !crate::cdn::is_cdn_url(&target.url)? {
            return Err(crate::cdn::INVALID_FILE.into());
        }
    }

    // Do NOT delete any older model file before the new file is complete and verified;
    // clean only stale temp files with our own Rust prefix.
    {
        let mut guard = manager().lock().unwrap_or_else(|e| e.into_inner());
        guard.verified_cache.remove(&key);
    }
    cleanup_rust_temp_leftovers(models_dir);

    let client = cached_client(ClientProfile::Cdn { timeout: FILE_TIMEOUT }, || {
        reqwest::Client::builder()
            .user_agent("KeyTao-CDN-Client/1.0")
            .connect_timeout(Duration::from_secs(10))
            .read_timeout(Duration::from_secs(30))
            .timeout(FILE_TIMEOUT)
            .redirect(reqwest::redirect::Policy::none())
            .https_only(cfg!(not(test)))
    })?;
    let request = client.get(&target.url);
    let expected = CdnFile {
        url: target.url.clone(),
        size: Some(target.size),
        sha256: Some(target.sha256.clone()),
    };

    let done_counter = Arc::clone(&run.done);
    let mut last_emit = Instant::now() - Duration::from_secs(1);
    let (temp, _headers) = download_with_progress_in_dir_with_prefix(
        models_dir,
        RUST_TEMP_PREFIX,
        request,
        &mut cancel_rx,
        Some(&expected),
        Some(MAX_HANDWRITING_MODEL_BYTES),
        |downloaded, total| {
            done_counter.store(downloaded, Ordering::Relaxed);
            if let Some(core) = core {
                let now = Instant::now();
                if downloaded >= total || now.duration_since(last_emit) >= Duration::from_millis(60)
                {
                    last_emit = now;
                    let denom = total.max(target.size).max(1);
                    let percent = ((downloaded.saturating_mul(100)) / denom).min(99) as u32;
                    core.emit(CoreEvent::InstallProgress(InstallProgress {
                        stage: DOWNLOAD_STAGE.into(),
                        percent,
                        message: format!(
                            "正在下载手写识别 {:.1} / {:.1} MB",
                            downloaded as f64 / 1_000_000.0,
                            denom as f64 / 1_000_000.0
                        ),
                    }));
                }
            }
        },
    )
    .await?;

    // Size and SHA-256 were verified while streaming by `download_with_progress_in_dir_with_prefix`.
    // Atomically move into place on the same filesystem, replacing any older model file.
    let final_path = models_dir.join(&target.file_name);
    temp.persist(&final_path)
        .map_err(|e| format!("保存手写模型失败: {}", e.error))?;
    exclude_from_ios_backup(&final_path);
    cleanup_rust_temp_leftovers(models_dir);

    // Populate verified cache immediately.
    if let Ok(meta) = fs::symlink_metadata(&final_path) {
        let mut guard = manager().lock().unwrap_or_else(|e| e.into_inner());
        guard.verified_cache.insert(
            key,
            (meta.len(), meta.modified().ok(), target.sha256.clone()),
        );
    }
    Ok(())
}

/// Cancel any active handwriting model download (for `models_dir`, or all if `None`).
pub fn cancel_in_dir(models_dir: Option<&Path>) {
    let guard = manager().lock().unwrap_or_else(|e| e.into_inner());
    match models_dir {
        Some(dir) => {
            let key = dir_key(dir);
            if let Some(run) = guard.active.get(&key) {
                run.cancel_tx.send_modify(|g| *g = g.wrapping_add(1));
            }
        }
        None => {
            for run in guard.active.values() {
                run.cancel_tx.send_modify(|g| *g = g.wrapping_add(1));
            }
        }
    }
}

// ── Public Core-level entry points for Flutter bridge ────────────────────────

fn resolve_core_target_and_dir(
    core: &Core,
    user_root: Option<&Path>,
) -> Result<(ModelTarget, PathBuf), HandwritingModelStatus> {
    let Some(target) = target_for_platform(core.env().platform) else {
        return Err(HandwritingModelStatus::unsupported());
    };
    let Some(dir) = models_dir_for_core(core, user_root) else {
        return Err(HandwritingModelStatus::failed(
            &target,
            SHARED_CONTAINER_ERROR,
        ));
    };
    Ok((target, dir))
}

pub fn status(core: &Core, user_root: Option<&Path>) -> HandwritingModelStatus {
    let (target, dir) = match resolve_core_target_and_dir(core, user_root) {
        Ok(v) => v,
        Err(st) => return st,
    };
    status_in_dir(&dir, &target)
}

pub async fn download(core: &Core, user_root: Option<&Path>) -> HandwritingModelStatus {
    let (target, dir) = match resolve_core_target_and_dir(core, user_root) {
        Ok(v) => v,
        Err(st) => return st,
    };
    download_in_dir(&dir, &target, Some(core)).await
}

pub fn cancel(core: &Core, user_root: Option<&Path>) {
    let dir = models_dir_for_core(core, user_root);
    cancel_in_dir(dir.as_deref());
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{AppEnv, EventSink, Platform};
    use sha2::{Digest, Sha256};
    use std::sync::atomic::AtomicUsize;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    struct NullSink;
    impl EventSink for NullSink {
        fn emit(&self, _: CoreEvent) {}
    }

    fn sha256_hex(bytes: &[u8]) -> String {
        let digest = Sha256::digest(bytes);
        let mut hex = String::with_capacity(64);
        for b in digest {
            use std::fmt::Write as _;
            let _ = write!(&mut hex, "{b:02x}");
        }
        hex
    }

    async fn spawn_server(
        body: Vec<u8>,
        chunk_delay: Option<Duration>,
        hits: Arc<AtomicUsize>,
    ) -> (String, tokio::task::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let url = format!("http://127.0.0.1:{}/model.onnx", addr.port());
        let handle = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else {
                    break;
                };
                let body = body.clone();
                let hits = Arc::clone(&hits);
                tokio::spawn(async move {
                    let mut req_buf = [0u8; 1024];
                    let _ = socket.read(&mut req_buf).await;
                    hits.fetch_add(1, Ordering::SeqCst);
                    let header = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    if socket.write_all(header.as_bytes()).await.is_err() {
                        return;
                    }
                    if let Some(delay) = chunk_delay {
                        for chunk in body.chunks(1024) {
                            if socket.write_all(chunk).await.is_err() {
                                return;
                            }
                            let _ = socket.flush().await;
                            tokio::time::sleep(delay).await;
                        }
                    } else {
                        let _ = socket.write_all(&body).await;
                    }
                    let _ = socket.shutdown().await;
                });
            }
        });
        (url, handle)
    }

    fn target_for(url: String, payload: &[u8]) -> ModelTarget {
        ModelTarget {
            id: "handwriting-test".into(),
            file_name: "ppocrv6-test.kthw".into(),
            size: payload.len() as u64,
            sha256: sha256_hex(payload),
            url,
        }
    }

    #[tokio::test]
    async fn downloads_verifies_replaces_broken_file_and_keeps_foreign_files() {
        let dir = tempfile::tempdir().unwrap();
        let models_dir = dir.path().join("handwriting-models");
        let payload = vec![0x5Au8; 16 * 1024];
        let hits = Arc::new(AtomicUsize::new(0));
        let (url, server) = spawn_server(payload.clone(), None, Arc::clone(&hits)).await;
        let target = target_for(url, &payload);

        // 1. Missing initially.
        assert_eq!(status_in_dir(&models_dir, &target).state, "missing");

        // 2. Broken/older file counts as missing and is replaced atomically;
        // only Rust-prefixed temp leftovers are deleted (other files stay untouched).
        fs::create_dir_all(&models_dir).unwrap();
        fs::write(models_dir.join(&target.file_name), vec![0x00u8; payload.len()]).unwrap();
        fs::write(models_dir.join(format!("{RUST_TEMP_PREFIX}stale")), b"leftover").unwrap();
        fs::write(models_dir.join("foreign.keep"), b"keep-me").unwrap();
        assert_eq!(status_in_dir(&models_dir, &target).state, "missing");

        let st = download_in_dir(&models_dir, &target, None).await;
        assert_eq!(st.state, "ready");
        assert_eq!(st.size, payload.len() as u64);
        assert_eq!(fs::read(models_dir.join(&target.file_name)).unwrap(), payload);
        assert!(
            !models_dir.join(format!("{RUST_TEMP_PREFIX}stale")).exists(),
            "Rust temp leftovers must be cleaned"
        );
        assert!(
            models_dir.join("foreign.keep").exists(),
            "unrelated files must not be deleted by Rust cleanup"
        );
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        // 3. Repeated start when already ready does not hit the server again.
        let again = download_in_dir(&models_dir, &target, None).await;
        assert_eq!(again.state, "ready");
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        server.abort();
    }

    #[tokio::test]
    async fn keeps_older_model_file_untouched_when_download_fails() {
        let dir = tempfile::tempdir().unwrap();
        let models_dir = dir.path().join("handwriting-models");
        fs::create_dir_all(&models_dir).unwrap();
        let old_bytes = b"older-version-model-bytes";
        fs::write(models_dir.join("ppocrv6-test.kthw"), old_bytes).unwrap();

        let target = ModelTarget {
            id: "handwriting-test".into(),
            file_name: "ppocrv6-test.kthw".into(),
            size: 1024,
            sha256: "a".repeat(64),
            url: "http://127.0.0.1:1/unreachable.kthw".into(),
        };
        assert_eq!(status_in_dir(&models_dir, &target).state, "missing");
        let st = download_in_dir(&models_dir, &target, None).await;
        assert_eq!(st.state, "failed");
        assert_eq!(
            fs::read(models_dir.join("ppocrv6-test.kthw")).unwrap(),
            old_bytes,
            "old model file must not be deleted before a new one is complete"
        );
    }

    #[tokio::test]
    async fn refuses_mismatched_content_length_before_transfer_and_rejects_wrong_hash() {
        let dir = tempfile::tempdir().unwrap();
        let models_dir = dir.path().join("handwriting-models");
        let real_payload = vec![0x11u8; 8192];
        let hits = Arc::new(AtomicUsize::new(0));
        let (url, server) = spawn_server(real_payload.clone(), None, Arc::clone(&hits)).await;

        // Wrong expected size vs server Content-Length: rejected before writing any temp file.
        let mut bad_size = target_for(url.clone(), &real_payload);
        bad_size.size += 100;
        let st_size = download_in_dir(&models_dir, &bad_size, None).await;
        assert_eq!(st_size.state, "failed");
        assert_eq!(st_size.error.as_deref(), Some("文件大小不符，请重试"));
        assert!(!models_dir.join(&bad_size.file_name).exists());

        // Wrong expected SHA-256 (same size).
        let mut bad_hash = target_for(url, &real_payload);
        bad_hash.sha256 = "0".repeat(64);
        let st_hash = download_in_dir(&models_dir, &bad_hash, None).await;
        assert_eq!(st_hash.state, "failed");
        assert_eq!(st_hash.error.as_deref(), Some("文件校验失败，请重试"));
        assert!(!models_dir.join(&bad_hash.file_name).exists());

        server.abort();
    }

    #[tokio::test]
    async fn cancel_aborts_in_flight_download_and_returns_to_missing() {
        let dir = tempfile::tempdir().unwrap();
        let models_dir = dir.path().join("handwriting-models");
        let payload = vec![0x33u8; 32 * 1024];
        let hits = Arc::new(AtomicUsize::new(0));
        let (url, server) = spawn_server(
            payload.clone(),
            Some(Duration::from_millis(30)),
            Arc::clone(&hits),
        )
        .await;
        let target = target_for(url, &payload);

        let dir_clone = models_dir.clone();
        let target_clone = target.clone();
        let task = tokio::spawn(async move { download_in_dir(&dir_clone, &target_clone, None).await });

        let mut saw_downloading = false;
        for _ in 0..40 {
            let st = status_in_dir(&models_dir, &target);
            if st.state == "downloading" {
                saw_downloading = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(saw_downloading, "expected to observe downloading state");
        cancel_in_dir(Some(&models_dir));

        let final_st = task.await.unwrap();
        assert_eq!(final_st.state, "missing");
        assert!(!models_dir.join(&target.file_name).exists());

        server.abort();
    }

    /// Review proof 4 (MF-3): `cancel_in_dir` must abort immediately while waiting on `.lock`.
    #[tokio::test]
    async fn cancel_aborts_immediately_while_waiting_on_cross_process_lock() {
        let dir = tempfile::tempdir().unwrap();
        let models_dir = dir.path().join("handwriting-models");
        fs::create_dir_all(&models_dir).unwrap();
        let lock_file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(models_dir.join(LOCK_FILE_NAME))
            .unwrap();
        lock_file.lock().unwrap();

        let target = ModelTarget {
            id: "handwriting-small".into(),
            file_name: "ppocrv6-small.kthw".into(),
            size: 100,
            sha256: "0".repeat(64),
            url: "https://127.0.0.1:1/never.kthw".into(),
        };
        let md = models_dir.clone();
        let t = target.clone();
        let handle = tokio::spawn(async move { download_in_dir(&md, &t, None).await });

        let key = dir_key(&models_dir);
        for _ in 0..40 {
            if manager().lock().unwrap().active.contains_key(&key) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(
            manager().lock().unwrap().active.contains_key(&key),
            "download_in_dir did not register active run"
        );
        cancel_in_dir(Some(&models_dir));

        let res = tokio::time::timeout(Duration::from_millis(500), handle).await;
        drop(lock_file);
        assert!(
            res.is_ok(),
            "download_in_dir ignored cancel_in_dir while waiting on cross-process .lock"
        );
    }

    /// Review proof 5 (MF-4): iOS without App Group `user_root` must NOT fall back to private
    /// sandbox and must report explicit Chinese error `无法访问共享容器`.
    #[test]
    fn ios_without_app_group_never_falls_back_to_private_sandbox() {
        let dir = tempfile::tempdir().unwrap();
        let private_data = dir.path().join("app-private-sandbox");
        let core = Core::new(
            AppEnv {
                data_dir: private_data,
                cache_dir: dir.path().join("cache"),
                resource_dir: dir.path().join("resources"),
                app_version: "test".into(),
                platform: Platform::Ios,
            },
            Arc::new(NullSink),
        )
        .unwrap();
        assert_eq!(models_dir_for_core(&core, None), None);
        let st = status(&core, None);
        assert_eq!(st.state, "failed");
        assert_eq!(st.error.as_deref(), Some(SHARED_CONTAINER_ERROR));
    }

    /// Repair 12: Cross-process status reports `downloading` with `done` = temp file size
    /// while another process holds `.lock`, then `missing` or `ready` once it releases.
    #[test]
    fn status_reports_cross_process_downloading_then_missing_or_ready() {
        let dir = tempfile::tempdir().unwrap();
        let models_dir = dir.path().join("handwriting-models");
        fs::create_dir_all(&models_dir).unwrap();
        let payload = vec![0x42u8; 8192];
        let target = target_for("https://dl.keytao.rea.ink/test.onnx".into(), &payload);

        let lock_file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(models_dir.join(LOCK_FILE_NAME))
            .unwrap();
        lock_file.lock().unwrap();

        let temp_path = models_dir.join(format!("{RUST_TEMP_PREFIX}other"));
        fs::write(&temp_path, vec![0x11u8; 3072]).unwrap();

        let st_dl = status_in_dir(&models_dir, &target);
        assert_eq!(st_dl.state, "downloading");
        assert_eq!(st_dl.done, 3072);
        assert_eq!(st_dl.total, payload.len() as u64);

        // Other process cancels/fails and releases lock without final file -> missing.
        fs::remove_file(&temp_path).unwrap();
        drop(lock_file);
        let st_missing = status_in_dir(&models_dir, &target);
        assert_eq!(st_missing.state, "missing");

        // Other process locks again, finishes writing valid model, releases -> ready.
        let lock_file2 = OpenOptions::new()
            .read(true)
            .write(true)
            .open(models_dir.join(LOCK_FILE_NAME))
            .unwrap();
        lock_file2.lock().unwrap();
        fs::write(&temp_path, vec![0x22u8; 6000]).unwrap();
        assert_eq!(status_in_dir(&models_dir, &target).done, 6000);
        fs::write(models_dir.join(&target.file_name), &payload).unwrap();
        fs::remove_file(&temp_path).unwrap();
        assert_eq!(status_in_dir(&models_dir, &target).state, "ready");
        drop(lock_file2);

        let st_ready = status_in_dir(&models_dir, &target);
        assert_eq!(st_ready.state, "ready");
        assert_eq!(st_ready.done, payload.len() as u64);
    }

    #[tokio::test]
    async fn two_concurrent_downloads_share_one_transfer_and_succeed_cleanly() {
        let dir = tempfile::tempdir().unwrap();
        let models_dir = dir.path().join("handwriting-models");
        let payload = vec![0x77u8; 16 * 1024];
        let hits = Arc::new(AtomicUsize::new(0));
        let (url, server) = spawn_server(
            payload.clone(),
            Some(Duration::from_millis(15)),
            Arc::clone(&hits),
        )
        .await;
        let target = target_for(url, &payload);

        let (r1, r2) = tokio::join!(
            download_in_dir(&models_dir, &target, None),
            download_in_dir(&models_dir, &target, None),
        );
        assert_eq!(r1.state, "ready");
        assert_eq!(r2.state, "ready");
        assert_eq!(
            hits.load(Ordering::SeqCst),
            1,
            "single-flight must avoid duplicate download"
        );
        assert_eq!(fs::read(models_dir.join(&target.file_name)).unwrap(), payload);

        server.abort();
    }

    #[tokio::test]
    async fn waits_on_cross_process_lock_and_reuses_file_written_by_other_process() {
        let dir = tempfile::tempdir().unwrap();
        let models_dir = dir.path().join("handwriting-models");
        fs::create_dir_all(&models_dir).unwrap();
        let payload = vec![0x99u8; 8192];
        let hits = Arc::new(AtomicUsize::new(0));
        let (url, server) = spawn_server(payload.clone(), None, Arc::clone(&hits)).await;
        let target = target_for(url, &payload);

        let lock_file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(models_dir.join(LOCK_FILE_NAME))
            .unwrap();
        lock_file.lock().unwrap();

        let models_dir_clone = models_dir.clone();
        let target_clone = target.clone();
        let waiter = tokio::spawn(async move {
            download_in_dir(&models_dir_clone, &target_clone, None).await
        });

        tokio::time::sleep(Duration::from_millis(60)).await;
        fs::write(models_dir.join(&target.file_name), &payload).unwrap();
        drop(lock_file);

        let st = waiter.await.unwrap();
        assert_eq!(st.state, "ready");
        assert_eq!(
            hits.load(Ordering::SeqCst),
            0,
            "must reuse file written by other process"
        );

        server.abort();
    }

    #[test]
    fn short_chinese_error_strips_english_system_details() {
        for raw in [
            "保存临时文件失败: No space left on device (os error 28)",
            "保存手写模型失败: Permission denied (os error 13)",
            "下载中断: error decoding response body",
            "下载失败，HTTP 404 Not Found",
            "request timed out",
        ] {
            let msg = short_chinese_error(raw);
            assert!(
                !msg.chars().any(|c| c.is_ascii_alphabetic()),
                "error leaked ASCII/English text: {raw:?} -> {msg:?}"
            );
        }
    }

    #[test]
    fn concurrent_status_readers_never_falsely_report_downloading() {
        let dir = tempfile::tempdir().unwrap();
        let models_dir = dir.path().join("handwriting-models");
        fs::create_dir_all(&models_dir).unwrap();
        OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(models_dir.join(LOCK_FILE_NAME))
            .unwrap();
        let body = vec![0x42u8; 4096];
        let target = target_for("https://dl.keytao.rea.ink/test.kthw".into(), &body);
        fs::write(models_dir.join(&target.file_name), &body).unwrap();
        assert_eq!(status_in_dir(&models_dir, &target).state, "ready");

        let mut handles = Vec::new();
        for _ in 0..4 {
            let md = models_dir.clone();
            let t = target.clone();
            handles.push(std::thread::spawn(move || {
                for _ in 0..2_000 {
                    assert_eq!(status_in_dir(&md, &t).state, "ready");
                }
            }));
        }
        for h in handles {
            h.join().unwrap();
        }
    }

    #[test]
    fn age_filtered_cleanup_keeps_fresh_temp_files_and_deletes_old_ones() {
        let dir = tempfile::tempdir().unwrap();
        let models_dir = dir.path().join("handwriting-models");
        fs::create_dir_all(&models_dir).unwrap();
        let fresh = models_dir.join(format!("{RUST_TEMP_PREFIX}fresh"));
        let old = models_dir.join(format!("{RUST_TEMP_PREFIX}old"));
        fs::write(&fresh, b"active").unwrap();
        fs::write(&old, b"stale").unwrap();
        let two_hours_ago = SystemTime::now() - Duration::from_secs(2 * 60 * 60);
        let f = OpenOptions::new().write(true).open(&old).unwrap();
        f.set_modified(two_hours_ago).unwrap();
        drop(f);

        cleanup_rust_temp_leftovers_with_age(&models_dir, Some(TEMP_LEFTOVER_MAX_AGE));
        assert!(fresh.exists(), "fresh temp file must be kept");
        assert!(!old.exists(), "temp file older than 1 hour must be removed");
    }
}
