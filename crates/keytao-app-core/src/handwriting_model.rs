//! On-demand handwriting model downloader (Android `handwriting-small`, iPhone `handwriting-tiny`).
//!
//! Built on top of [`crate::download::download_with_progress_in_dir`] and
//! [`crate::http_client`]. Single file per platform, verified by exact byte size
//! and SHA-256 before atomic rename, protected against concurrent App/keyboard
//! processes with an advisory file lock. Desktop platforms do not download any
//! handwriting model.

use std::{
    collections::HashMap,
    fs::{self, File, OpenOptions},
    io::{self, Read},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant, SystemTime},
};

use serde::Serialize;
use sha2::{Digest, Sha256};

use crate::{
    Core, CoreEvent,
    cdn::CdnFile,
    download::{DOWNLOAD_CANCELLED, download_with_progress_in_dir},
    events::InstallProgress,
    http_client::{ClientProfile, cached_client},
};

pub const MODELS_DIR_NAME: &str = "handwriting-models";
pub const DOWNLOAD_STAGE: &str = "handwriting-model-download";
pub const DONE_STAGE: &str = "handwriting-model-done";

const LOCK_FILE_NAME: &str = ".lock";
const DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(120);
const LOCK_POLL_INTERVAL: Duration = Duration::from_millis(25);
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

/// Platform model spec for the current target (`None` on desktop).
pub fn current_platform_target() -> Option<ModelTarget> {
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        let spec = keytao_handwriting::current_platform_model()?;
        Some(ModelTarget {
            id: spec.id.to_string(),
            file_name: spec.file_name.to_string(),
            size: spec.size,
            sha256: spec.sha256.to_string(),
            url: spec.url(),
        })
    }
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        None
    }
}

/// Android handwriting-models root inside `context.dataDir` (`no_backup/handwriting-models`).
pub fn android_models_dir(app_data_dir: &Path) -> PathBuf {
    app_data_dir.join("no_backup").join(MODELS_DIR_NAME)
}

/// iOS handwriting-models root beside `speech-models` inside the App Group container.
pub fn ios_models_dir(user_root: &Path) -> PathBuf {
    user_root
        .parent()
        .unwrap_or(user_root)
        .join(MODELS_DIR_NAME)
}

/// Resolve the handwriting models directory for the Flutter App (`Core`).
pub fn models_dir_for_core(core: &Core, user_root: Option<&Path>) -> Option<PathBuf> {
    match core.env().platform {
        crate::Platform::Android => Some(android_models_dir(&core.env().data_dir)),
        crate::Platform::Ios => user_root
            .map(ios_models_dir)
            .or_else(|| Some(core.env().data_dir.join(MODELS_DIR_NAME))),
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

fn sha256_file_hex(path: &Path) -> io::Result<(u64, String)> {
    let mut file = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        total += n as u64;
    }
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    Ok((total, hex))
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
            guard
                .verified_cache
                .insert(key, (len, modified, hex));
            true
        }
        _ => false,
    }
}

/// Clean up leftover temp files and unexpected/stale model files in `models_dir`.
fn cleanup_leftovers(models_dir: &Path, keep_file_name: &str) {
    let Ok(entries) = fs::read_dir(models_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if name == LOCK_FILE_NAME || name == keep_file_name {
            continue;
        }
        let path = entry.path();
        if let Ok(meta) = fs::symlink_metadata(&path) {
            if meta.is_dir() {
                let _ = fs::remove_dir_all(&path);
            } else {
                let _ = fs::remove_file(&path);
            }
        }
    }
}

struct DirFileLock {
    _file: File,
}

impl DirFileLock {
    async fn acquire(models_dir: &Path) -> Result<Self, String> {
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
            match file.try_lock() {
                Ok(()) => return Ok(Self { _file: file }),
                Err(std::fs::TryLockError::WouldBlock) => {
                    if Instant::now() >= deadline {
                        return Err("手写模型正在被另一进程更新，请稍后重试".to_string());
                    }
                    tokio::time::sleep(LOCK_POLL_INTERVAL).await;
                }
                Err(std::fs::TryLockError::Error(err))
                    if err.kind() == io::ErrorKind::Unsupported =>
                {
                    return Ok(Self { _file: file });
                }
                Err(_) => return Err("无法锁定手写模型目录".to_string()),
            }
        }
    }
}

fn short_chinese_error(raw: &str) -> String {
    if raw == DOWNLOAD_CANCELLED {
        return DOWNLOAD_CANCELLED.to_string();
    }
    if raw.contains("校验") || raw.contains("digest") || raw.contains("sha256") {
        return "文件校验失败，请重试".to_string();
    }
    if raw.contains("大小") {
        return "文件大小不符，请重试".to_string();
    }
    if raw.contains("超时") {
        return "下载超时，请重试".to_string();
    }
    if raw.contains("HTTP") {
        return raw.to_string();
    }
    if raw.starts_with("下载") || raw.starts_with("无法") || raw.starts_with("保存") {
        return raw.to_string();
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
        run.finished.notified().await;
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
    let _lock = DirFileLock::acquire(models_dir).await?;
    let key = dir_key(models_dir);

    // Another process may have completed the download while we waited for `.lock`.
    if is_valid_installed(models_dir, target) {
        cleanup_leftovers(models_dir, &target.file_name);
        return Ok(());
    }

    // Remove any broken/stale leftovers before streaming the new file.
    {
        let mut guard = manager().lock().unwrap_or_else(|e| e.into_inner());
        guard.verified_cache.remove(&key);
    }
    let final_path = models_dir.join(&target.file_name);
    if final_path.exists() {
        let _ = fs::remove_file(&final_path);
    }
    cleanup_leftovers(models_dir, &target.file_name);

    let client = cached_client(ClientProfile::Cdn { timeout: DOWNLOAD_TIMEOUT }, || {
        reqwest::Client::builder()
            .user_agent("KeyTao-CDN-Client/1.0")
            .connect_timeout(Duration::from_secs(10))
            .read_timeout(Duration::from_secs(30))
            .timeout(DOWNLOAD_TIMEOUT)
            .redirect(reqwest::redirect::Policy::none())
            .https_only(cfg!(not(test)))
    })?;
    let request = client.get(&target.url);
    let expected = CdnFile {
        url: target.url.clone(),
        size: Some(target.size),
        sha256: Some(target.sha256.clone()),
    };
    let mut cancel_rx = run.cancel_tx.subscribe();
    cancel_rx.borrow_and_update();

    let done_counter = Arc::clone(&run.done);
    let mut last_emit = Instant::now() - Duration::from_secs(1);
    let (temp, _headers) = download_with_progress_in_dir(
        models_dir,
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

    // Size and SHA-256 were verified while streaming by `download_with_progress_in_dir`.
    // Atomically move into place on the same filesystem.
    temp.persist(&final_path)
        .map_err(|e| format!("保存手写模型失败: {}", e.error))?;
    exclude_from_ios_backup(&final_path);
    cleanup_leftovers(models_dir, &target.file_name);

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

/// Delete the installed handwriting model and any leftovers in `models_dir`.
pub async fn delete_in_dir(models_dir: &Path, target: &ModelTarget) -> HandwritingModelStatus {
    cancel_in_dir(Some(models_dir));
    let key = dir_key(models_dir);
    let active = {
        let guard = manager().lock().unwrap_or_else(|e| e.into_inner());
        guard.active.get(&key).cloned()
    };
    if let Some(run) = active {
        run.finished.notified().await;
    }

    if models_dir.exists() {
        if let Ok(_lock) = DirFileLock::acquire(models_dir).await {
            let final_path = models_dir.join(&target.file_name);
            let _ = fs::remove_file(&final_path);
            cleanup_leftovers(models_dir, "");
        }
    }
    {
        let mut guard = manager().lock().unwrap_or_else(|e| e.into_inner());
        guard.verified_cache.remove(&key);
        guard.last_error.remove(&key);
    }
    status_in_dir(models_dir, target)
}

// ── Public Core-level entry points for Flutter bridge ────────────────────────

pub fn status(core: &Core, user_root: Option<&Path>) -> HandwritingModelStatus {
    let (Some(target), Some(dir)) = (
        current_platform_target(),
        models_dir_for_core(core, user_root),
    ) else {
        return HandwritingModelStatus::unsupported();
    };
    status_in_dir(&dir, &target)
}

pub async fn download(core: &Core, user_root: Option<&Path>) -> HandwritingModelStatus {
    let (Some(target), Some(dir)) = (
        current_platform_target(),
        models_dir_for_core(core, user_root),
    ) else {
        return HandwritingModelStatus::unsupported();
    };
    download_in_dir(&dir, &target, Some(core)).await
}

pub fn cancel(core: &Core, user_root: Option<&Path>) {
    let dir = models_dir_for_core(core, user_root);
    cancel_in_dir(dir.as_deref());
}

pub async fn delete(core: &Core, user_root: Option<&Path>) -> HandwritingModelStatus {
    let (Some(target), Some(dir)) = (
        current_platform_target(),
        models_dir_for_core(core, user_root),
    ) else {
        return HandwritingModelStatus::unsupported();
    };
    delete_in_dir(&dir, &target).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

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
            file_name: "ppocrv6-test.onnx".into(),
            size: payload.len() as u64,
            sha256: sha256_hex(payload),
            url,
        }
    }

    #[tokio::test]
    async fn downloads_verifies_replaces_broken_file_and_deletes() {
        let dir = tempfile::tempdir().unwrap();
        let models_dir = dir.path().join("handwriting-models");
        let payload = vec![0x5Au8; 16 * 1024];
        let hits = Arc::new(AtomicUsize::new(0));
        let (url, server) = spawn_server(payload.clone(), None, Arc::clone(&hits)).await;
        let target = target_for(url, &payload);

        // 1. Missing initially.
        assert_eq!(status_in_dir(&models_dir, &target).state, "missing");

        // 2. Broken file with wrong content (even same size) counts as missing and is replaced.
        fs::create_dir_all(&models_dir).unwrap();
        fs::write(models_dir.join(&target.file_name), vec![0x00u8; payload.len()]).unwrap();
        fs::write(models_dir.join("stale.part"), b"leftover").unwrap();
        assert_eq!(status_in_dir(&models_dir, &target).state, "missing");

        let st = download_in_dir(&models_dir, &target, None).await;
        assert_eq!(st.state, "ready");
        assert_eq!(st.size, payload.len() as u64);
        assert_eq!(fs::read(models_dir.join(&target.file_name)).unwrap(), payload);
        assert!(!models_dir.join("stale.part").exists(), "leftovers must be cleaned");
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        // 3. Repeated start when already ready does not hit the server again.
        let again = download_in_dir(&models_dir, &target, None).await;
        assert_eq!(again.state, "ready");
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        // 4. Delete removes the file and returns to missing.
        let del = delete_in_dir(&models_dir, &target).await;
        assert_eq!(del.state, "missing");
        assert!(!models_dir.join(&target.file_name).exists());

        server.abort();
    }

    #[tokio::test]
    async fn rejects_wrong_size_and_wrong_hash_leaving_no_final_file() {
        let dir = tempfile::tempdir().unwrap();
        let models_dir = dir.path().join("handwriting-models");
        let real_payload = vec![0x11u8; 8192];
        let hits = Arc::new(AtomicUsize::new(0));
        let (url, server) = spawn_server(real_payload.clone(), None, Arc::clone(&hits)).await;

        // Wrong expected size
        let mut bad_size = target_for(url.clone(), &real_payload);
        bad_size.size += 100;
        let st_size = download_in_dir(&models_dir, &bad_size, None).await;
        assert_eq!(st_size.state, "failed");
        assert!(st_size.error.as_deref().is_some_and(|e| e.contains("大小")));
        assert!(!models_dir.join(&bad_size.file_name).exists());

        // Wrong expected SHA-256 (same size)
        let mut bad_hash = target_for(url, &real_payload);
        bad_hash.sha256 = "0".repeat(64);
        let st_hash = download_in_dir(&models_dir, &bad_hash, None).await;
        assert_eq!(st_hash.state, "failed");
        assert!(st_hash.error.as_deref().is_some_and(|e| e.contains("校验")));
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

        // Wait until status reports downloading, then cancel.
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
        assert_eq!(hits.load(Ordering::SeqCst), 1, "single-flight must avoid duplicate download");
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

        // Simulate another process (e.g. IME keyboard) holding `.lock` while finishing its download.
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
        // Other process writes final verified file and releases lock.
        fs::write(models_dir.join(&target.file_name), &payload).unwrap();
        drop(lock_file);

        let st = waiter.await.unwrap();
        assert_eq!(st.state, "ready");
        assert_eq!(hits.load(Ordering::SeqCst), 0, "must reuse file written by other process");

        server.abort();
    }
}
