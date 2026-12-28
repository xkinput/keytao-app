//! Offline speech recognition model management (SenseVoiceSmall).
//!
//! Uses the shared CDN manifest (`models["sensevoice-small"]`) and the existing
//! CDN downloader (`download::download_with_progress`), which verifies size and
//! SHA-256 while streaming. The existing downloader does not support HTTP Range
//! resume; an interrupted download starts fresh while keeping any installed
//! version intact.

use std::{
    fs, io,
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
};

use keytao_core::{
    runtime_log::AppOperation,
    speech_models::{
        self as core_speech, INSTALLED_MANIFEST_FILE, InstalledSpeechModel,
        InstalledSpeechModelManifest, SENSEVOICE_SMALL_FILE, SENSEVOICE_SMALL_FORMAT,
        SENSEVOICE_SMALL_ID,
    },
};
use serde::Serialize;

use crate::{
    Core, CoreError, CoreEvent, Platform,
    cdn::SpeechModelPackage,
    download::{DOWNLOAD_CANCELLED, download_with_progress},
    events::InstallProgress,
    wanxiang,
};

pub const DOWNLOAD_STAGE: &str = "speech-model-download";
pub const DONE_STAGE: &str = "speech-model-done";

const MAX_SPEECH_MODEL_BYTES: u64 = 1024 * 1024 * 1024;
const DISK_HEADROOM_BYTES: u64 = 64 * 1024 * 1024;
const STAGING_PREFIX: &str = ".staging-";

static NEXT_STAGING_ID: AtomicU64 = AtomicU64::new(0);

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum SpeechModelState {
    None,
    Downloading { done: u64, total: u64 },
    Ready { version: String, size: u64 },
    Update { version: String, size: u64 },
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct SpeechModelStatus {
    pub id: String,
    pub state: SpeechModelState,
    pub installed: bool,
    pub installed_version: Option<String>,
    pub installed_size: Option<u64>,
    pub available_version: Option<String>,
    pub available_size: Option<u64>,
    pub model_path: Option<String>,
}

/// Resolves the speech-models root directory for `core` using `keytao-core`.
pub fn models_root(core: &Core, user_root: Option<&Path>) -> PathBuf {
    match core.env().platform {
        Platform::Android => core_speech::android_models_dir(&core.env().data_dir),
        Platform::Ios => user_root
            .map(core_speech::ios_models_dir)
            .unwrap_or_else(|| core_speech::models_dir(&core.env().data_dir)),
        Platform::MacOs | Platform::Windows | Platform::Linux => {
            core_speech::models_dir(&core.env().data_dir)
        }
    }
}

/// Removes leftover staging folders and old version directories that could not
/// be deleted earlier (for example, while still memory-mapped on Windows).
pub fn prune_stale_files(core: &Core, user_root: Option<&Path>) {
    let root = models_root(core, user_root);
    prune_stale_files_in(&root, SENSEVOICE_SMALL_ID);
}

fn prune_stale_files_in(models_root: &Path, model_id: &str) {
    let Some(model_dir) = core_speech::model_dir(models_root, model_id) else {
        return;
    };
    let Ok(entries) = fs::read_dir(&model_dir) else {
        return;
    };
    let active_dir = core_speech::read_installed(models_root, model_id).map(|m| m.dir);
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str == INSTALLED_MANIFEST_FILE || active_dir.as_deref() == Some(name_str) {
            continue;
        }
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        let result = if meta.is_dir() {
            fs::remove_dir_all(&path)
        } else {
            fs::remove_file(&path)
        };
        if let Err(error) = result
            && error.kind() != io::ErrorKind::NotFound
        {
            tracing::debug!(path = %path.display(), %error, "Deferred speech model cleanup will retry at next startup");
        }
    }
}

fn build_status(
    installed: Option<InstalledSpeechModel>,
    active_download: Option<(u64, u64)>,
    remote: Option<&SpeechModelPackage>,
) -> SpeechModelStatus {
    let available_version = remote.map(|pkg| pkg.version.clone());
    let available_size = remote.and_then(|pkg| pkg.file.size);
    let state = if let Some((done, total)) = active_download {
        SpeechModelState::Downloading { done, total }
    } else if let Some(ref current) = installed {
        let has_update = remote.is_some_and(|pkg| {
            pkg.version != current.version
                || pkg
                    .file
                    .sha256
                    .as_deref()
                    .is_some_and(|sha| !sha.eq_ignore_ascii_case(&current.sha256))
        });
        if has_update {
            let pkg = remote.unwrap();
            SpeechModelState::Update {
                version: pkg.version.clone(),
                size: pkg.file.size.unwrap_or(current.size),
            }
        } else {
            SpeechModelState::Ready {
                version: current.version.clone(),
                size: current.size,
            }
        }
    } else {
        SpeechModelState::None
    };

    SpeechModelStatus {
        id: SENSEVOICE_SMALL_ID.into(),
        state,
        installed: installed.is_some(),
        installed_version: installed.as_ref().map(|m| m.version.clone()),
        installed_size: installed.as_ref().map(|m| m.size),
        available_version,
        available_size,
        model_path: installed.map(|m| m.model_path.to_string_lossy().into_owned()),
    }
}

/// Returns the current SenseVoice status. When `check_remote` is true, reads
/// the CDN manifest to discover size and available updates; network errors are
/// ignored so offline status checks still succeed.
pub async fn status(
    core: &Core,
    user_root: Option<&Path>,
    check_remote: bool,
) -> Result<SpeechModelStatus, CoreError> {
    let root = models_root(core, user_root);
    let installed = core_speech::read_installed(&root, SENSEVOICE_SMALL_ID);
    let active = core.speech_download_progress();
    let remote = if check_remote {
        crate::cdn::speech_model_package(SENSEVOICE_SMALL_ID, SENSEVOICE_SMALL_FORMAT)
            .await
            .ok()
            .flatten()
    } else {
        None
    };
    Ok(build_status(installed, active, remote.as_ref()))
}

/// Cancels an active SenseVoice model download, if any.
pub fn cancel(core: &Core) {
    core.cancel_speech_download();
}

/// Downloads or updates SenseVoiceSmall from our CDN.
pub async fn download(
    core: &Core,
    user_root: Option<&Path>,
) -> Result<SpeechModelStatus, CoreError> {
    download_with_space(core, user_root, available_space_for_path).await
}

async fn download_with_space<F>(
    core: &Core,
    user_root: Option<&Path>,
    free_space: F,
) -> Result<SpeechModelStatus, CoreError>
where
    F: Fn(&Path) -> Result<u64, String>,
{
    let _guard = core.speech_model_lock.lock().await;
    let root = models_root(core, user_root);
    let result: Result<SpeechModelStatus, String> = AppOperation::run_async(
        "download_speech_model",
        download_inner(core, &root, &free_space),
    )
    .await;
    result.map_err(CoreError::Other)
}

struct ActiveDownloadGuard<'a>(&'a Core);

impl Drop for ActiveDownloadGuard<'_> {
    fn drop(&mut self) {
        self.0.set_speech_download_progress(None);
    }
}

async fn download_inner<F>(
    core: &Core,
    models_root: &Path,
    free_space: &F,
) -> Result<SpeechModelStatus, String>
where
    F: Fn(&Path) -> Result<u64, String>,
{
    let mut cancel = core.subscribe_speech_download_cancel();

    let package = tokio::select! {
        biased;
        _ = cancel.changed() => return Err(DOWNLOAD_CANCELLED.into()),
        lookup = crate::cdn::speech_model_package(SENSEVOICE_SMALL_ID, SENSEVOICE_SMALL_FORMAT) => lookup?,
    }
    .ok_or_else(|| "当前没有可用的语音模型版本，请稍后重试".to_owned())?;

    let expected_size = package.file.size.ok_or(crate::cdn::INVALID_FILE)?;
    let expected_sha256 = package
        .file
        .sha256
        .clone()
        .ok_or(crate::cdn::INVALID_FILE)?;
    let request = package.file.request()?;

    let model_dir = core_speech::model_dir(models_root, SENSEVOICE_SMALL_ID)
        .ok_or_else(|| "语音模型目录无效".to_owned())?;
    verify_free_space(&model_dir, expected_size, free_space)?;
    verify_free_space(&core.env().cache_dir, expected_size, free_space)?;

    core.set_speech_download_progress(Some((0, expected_size)));
    let _active = ActiveDownloadGuard(core);
    emit_download_progress(core, 0, expected_size);

    let mut last_percent = 0u32;
    let mut last_mb = 0u64;
    let temp = match download_with_progress(
        core,
        request,
        &mut cancel,
        Some(&package.file),
        Some(MAX_SPEECH_MODEL_BYTES),
        |done, total| {
            let total = if total > 0 { total } else { expected_size };
            core.set_speech_download_progress(Some((done, total)));
            let percent = progress_percent(done, total);
            let done_mb = done / 1_000_000;
            if done == total || percent != last_percent || done_mb != last_mb {
                last_percent = percent;
                last_mb = done_mb;
                emit_download_progress(core, done, total);
            }
        },
    )
    .await
    {
        Ok((temp, _)) => temp,
        Err(error) => {
            if error != DOWNLOAD_CANCELLED {
                crate::cdn::forget_manifests().await;
            }
            return Err(short_chinese_error(error));
        }
    };

    if cancel.has_changed().unwrap_or(false) {
        return Err(DOWNLOAD_CANCELLED.into());
    }

    let previous = core_speech::read_installed(models_root, SENSEVOICE_SMALL_ID);
    let dir_name = choose_version_dir(
        &package.version,
        &expected_sha256,
        previous.as_ref().map(|m| m.dir.as_str()),
    );
    let file_name = if core_speech::is_safe_segment(&package.file_name) {
        package.file_name.clone()
    } else {
        SENSEVOICE_SMALL_FILE.to_owned()
    };

    fs::create_dir_all(&model_dir).map_err(|_| "无法创建语音模型目录，请检查存储权限".to_owned())?;
    let staging = create_staging_dir(&model_dir)?;
    let stage_guard = DirCleanupGuard::new(staging.clone());
    let staged_file = staging.join(&file_name);
    persist_or_copy(temp, &staged_file)?;

    let target_dir = model_dir.join(&dir_name);
    if target_dir.exists() && previous.as_ref().map(|m| m.dir.as_str()) != Some(dir_name.as_str()) {
        let _ = fs::remove_dir_all(&target_dir);
    }
    fs::rename(&staging, &target_dir)
        .map_err(|_| "保存语音模型失败，请检查存储空间后重试".to_owned())?;
    stage_guard.disarm();

    let manifest = InstalledSpeechModelManifest {
        version: package.version.clone(),
        dir: dir_name.clone(),
        file_name,
        size: expected_size,
        sha256: expected_sha256.to_ascii_lowercase(),
        format: package.format.clone(),
    };
    let manifest_bytes =
        serde_json::to_vec_pretty(&manifest).map_err(|_| "保存语音模型记录失败".to_owned())?;
    let manifest_file = core_speech::manifest_path(models_root, SENSEVOICE_SMALL_ID)
        .ok_or_else(|| "语音模型记录路径无效".to_owned())?;
    if let Err(error) = keytao_core::write_file_atomic(&manifest_file, &manifest_bytes) {
        let _ = fs::remove_dir_all(&target_dir);
        tracing::warn!(%error, "Failed to write speech model manifest");
        return Err("保存语音模型记录失败，请重试".into());
    }

    // Best-effort removal of superseded versions and staging folders; on
    // Windows an open/mapped old file is left for startup cleanup.
    prune_stale_files_in(models_root, SENSEVOICE_SMALL_ID);

    drop(_active);
    core.emit(CoreEvent::InstallProgress(InstallProgress {
        stage: DONE_STAGE.into(),
        percent: 100,
        message: "SenseVoice 模型已就绪".into(),
    }));

    let installed = core_speech::read_installed(models_root, SENSEVOICE_SMALL_ID);
    Ok(build_status(installed, None, Some(&package)))
}

/// Deletes the installed SenseVoice model.
pub async fn delete(
    core: &Core,
    user_root: Option<&Path>,
) -> Result<SpeechModelStatus, CoreError> {
    let _guard = core.speech_model_lock.lock().await;
    let root = models_root(core, user_root);
    let result: Result<(), String> = (|| {
        let manifest_file = core_speech::manifest_path(&root, SENSEVOICE_SMALL_ID)
            .ok_or_else(|| "语音模型记录路径无效".to_owned())?;
        match fs::remove_file(&manifest_file) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(_) => return Err("删除语音模型失败，请重试".into()),
        }
        prune_stale_files_in(&root, SENSEVOICE_SMALL_ID);
        Ok(())
    })();
    result.map_err(CoreError::Other)?;
    status(core, user_root, true).await
}

fn available_space_for_path(path: &Path) -> Result<u64, String> {
    let mut probe = path;
    while !probe.exists() {
        let Some(parent) = probe.parent() else {
            break;
        };
        if parent == probe {
            break;
        }
        probe = parent;
    }
    wanxiang::available_disk_space(probe)
}

fn verify_free_space<F>(path: &Path, expected_size: u64, free_space: &F) -> Result<(), String>
where
    F: Fn(&Path) -> Result<u64, String>,
{
    let available = free_space(path).map_err(|_| "无法检查磁盘空间，请重试".to_owned())?;
    let required = expected_size.saturating_add(DISK_HEADROOM_BYTES);
    if available < required {
        return Err(format!(
            "磁盘空间不足，至少需要 {} MB",
            required.div_ceil(1_000_000)
        ));
    }
    Ok(())
}

fn progress_percent(done: u64, total: u64) -> u32 {
    if total == 0 {
        0
    } else {
        (done.saturating_mul(100) / total).min(100) as u32
    }
}

fn emit_download_progress(core: &Core, done: u64, total: u64) {
    let total_mb = total.div_ceil(1_000_000).max(1);
    let done_mb = ((done as f64) / 1_000_000.0).round() as u64;
    let done_mb = done_mb.min(total_mb);
    core.emit(CoreEvent::InstallProgress(InstallProgress {
        stage: DOWNLOAD_STAGE.into(),
        percent: progress_percent(done, total),
        message: format!("正在下载 {done_mb} / {total_mb} MB"),
    }));
}

fn short_chinese_error(error: String) -> String {
    if error == DOWNLOAD_CANCELLED {
        return error;
    }
    if error.contains("校验失败") {
        return crate::cdn::DIGEST_MISMATCH.into();
    }
    if error.contains("HTTP 404") {
        return "语音模型文件不存在，请稍后重试".into();
    }
    if error.contains("无法连接") {
        return "无法连接下载服务器，请检查网络后重试".into();
    }
    if error.contains("超时") {
        return "下载超时，请检查网络后重试".into();
    }
    if error.contains("下载中断") || error.contains("大小与发布记录不符") {
        return "下载中断，请检查网络后重试".into();
    }
    if error.contains("磁盘空间不足") || error.contains("No space left") {
        return "磁盘空间不足，请清理空间后重试".into();
    }
    error
}

fn choose_version_dir(version: &str, sha256: &str, current_dir: Option<&str>) -> String {
    let base: String = version
        .chars()
        .map(|ch| {
            if ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.') {
                ch
            } else {
                '-'
            }
        })
        .collect();
    let base = base.trim_matches('.').trim_matches('-');
    let short_hash = &sha256[..sha256.len().min(8)].to_ascii_lowercase();
    let candidate = if base.is_empty() || !core_speech::is_safe_segment(base) {
        format!("v-{short_hash}")
    } else if base.len() > 80 {
        format!("{}-{short_hash}", &base[..64])
    } else {
        base.to_owned()
    };
    if current_dir == Some(candidate.as_str()) {
        format!("{candidate}-{short_hash}")
    } else {
        candidate
    }
}

fn create_staging_dir(model_dir: &Path) -> Result<PathBuf, String> {
    let pid = std::process::id();
    for _ in 0..32 {
        let seq = NEXT_STAGING_ID.fetch_add(1, Ordering::Relaxed);
        let candidate = model_dir.join(format!("{STAGING_PREFIX}{pid}-{seq}"));
        match fs::create_dir(&candidate) {
            Ok(()) => return Ok(candidate),
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(_) => return Err("无法创建临时下载目录，请重试".into()),
        }
    }
    Err("无法创建临时下载目录，请重试".into())
}

fn persist_or_copy(mut temp: tempfile::NamedTempFile, destination: &Path) -> Result<(), String> {
    temp.as_file_mut()
        .sync_all()
        .map_err(|_| "保存语音模型失败，请检查存储空间后重试".to_owned())?;
    match temp.persist(destination) {
        Ok(_) => Ok(()),
        Err(persist_err) => {
            // Cross-device rename (e.g. separate cache/data filesystems): copy into staging dir.
            fs::copy(persist_err.file.path(), destination)
                .map_err(|_| "保存语音模型失败，请检查存储空间后重试".to_owned())?;
            let file = fs::File::open(destination)
                .map_err(|_| "保存语音模型失败，请重试".to_owned())?;
            let _ = file.sync_all();
            Ok(())
        }
    }
}

struct DirCleanupGuard {
    path: Option<PathBuf>,
}

impl DirCleanupGuard {
    fn new(path: PathBuf) -> Self {
        Self { path: Some(path) }
    }

    fn disarm(mut self) {
        self.path = None;
    }
}

impl Drop for DirCleanupGuard {
    fn drop(&mut self) {
        if let Some(path) = self.path.take() {
            let _ = fs::remove_dir_all(path);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        AppEnv, EventSink,
        cdn::{
            tests::{TestCdn, assert_only_the_cdn_was_contacted, with},
            with_test_cdn_base,
        },
    };
    use serde_json::{Value, json};
    use std::sync::{Arc, Mutex};
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
    };

    struct CollectSink(Mutex<Vec<InstallProgress>>);

    impl CollectSink {
        fn new() -> Arc<Self> {
            Arc::new(Self(Mutex::new(Vec::new())))
        }

        fn events(&self) -> Vec<InstallProgress> {
            self.0.lock().unwrap().clone()
        }
    }

    impl EventSink for CollectSink {
        fn emit(&self, event: CoreEvent) {
            if let CoreEvent::InstallProgress(progress) = event {
                self.0.lock().unwrap().push(progress);
            }
        }
    }

    fn open_core(dir: &Path, platform: Platform) -> (Arc<Core>, Arc<CollectSink>) {
        let sink = CollectSink::new();
        let core = Core::new(
            AppEnv {
                data_dir: dir.join("data"),
                cache_dir: dir.join("cache"),
                resource_dir: dir.join("resources"),
                app_version: "4.0.0-test".into(),
                platform,
            },
            sink.clone(),
        )
        .unwrap();
        (core, sink)
    }

    fn model_entry(cdn: &TestCdn, name: &str, body: &[u8], version: &str) -> Value {
        with(
            cdn.file(name, body),
            json!({
                "version": version,
                "fileName": SENSEVOICE_SMALL_FILE,
                "source": "https://huggingface.co/FunAudioLLM/SenseVoiceSmall-GGUF",
                "format": SENSEVOICE_SMALL_FORMAT,
                "credit": "SenseVoiceSmall by FunAudioLLM / FunASR, Alibaba Group",
            }),
        )
    }

    async fn set_manifest(cdn: &TestCdn, manifest: Value) {
        cdn.manifest(manifest);
        with_test_cdn_base(&cdn.base, crate::cdn::forget_manifests()).await;
    }

    #[tokio::test]
    async fn foreign_or_missing_format_counts_as_no_usable_version() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::MacOs);
        let cdn = TestCdn::start().await;

        for format_patch in [json!({"format": "sensevoice-small-2"}), json!({})] {
            let mut entry = with(
                cdn.file("sv.gguf", b"model-v1"),
                json!({
                    "version": "2026-06-21-aaaa1111",
                    "fileName": SENSEVOICE_SMALL_FILE,
                }),
            );
            entry.as_object_mut().unwrap().remove("format");
            entry = with(entry, format_patch);
            set_manifest(&cdn, json!({"models": {SENSEVOICE_SMALL_ID: entry}})).await;

            let st = with_test_cdn_base(&cdn.base, status(&core, None, true))
                .await
                .unwrap();
            assert_eq!(st.state, SpeechModelState::None);
            assert_eq!(st.available_version, None);
            assert_eq!(st.available_size, None);

            let err = with_test_cdn_base(&cdn.base, download(&core, None))
                .await
                .unwrap_err();
            assert!(err.to_string().contains("没有可用"), "{err}");
        }
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn fallback_url_is_never_used_even_when_only_fallback_is_reachable() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::MacOs);
        let cdn = TestCdn::start().await;

        // Spin up a real reachable server representing Hugging Face fallbackUrl.
        let fallback_hits = Arc::new(AtomicU64::new(0));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let fallback_url = format!("http://{}/sensevoice-small-q8.gguf", listener.local_addr().unwrap());
        let fallback_task = tokio::spawn({
            let hits = fallback_hits.clone();
            async move {
                while let Ok((mut stream, _)) = listener.accept().await {
                    hits.fetch_add(1, Ordering::SeqCst);
                    let mut buf = [0u8; 512];
                    let _ = stream.read(&mut buf).await;
                    let _ = stream
                        .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nbody")
                        .await;
                }
            }
        });

        // Case A: CDN URL returns 404 while fallbackUrl is reachable.
        let body = b"model-bytes-404";
        let entry = with(
            model_entry(&cdn, "missing.gguf", body, "2026-06-21-11112222"),
            json!({
                "url": format!("{}/does-not-exist.gguf", cdn.base),
                "fallbackUrl": fallback_url,
            }),
        );
        set_manifest(&cdn, json!({"models": {SENSEVOICE_SMALL_ID: entry}})).await;

        let err = with_test_cdn_base(&cdn.base, download(&core, None))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("不存在") || err.to_string().contains("404"), "{err}");
        assert_eq!(fallback_hits.load(Ordering::SeqCst), 0);

        // Case B: manifest URL points directly to fallbackUrl (outside CDN).
        let entry_outside = with(
            model_entry(&cdn, "outside.gguf", body, "2026-06-21-11112222"),
            json!({
                "url": fallback_url,
                "fallbackUrl": fallback_url,
            }),
        );
        set_manifest(&cdn, json!({"models": {SENSEVOICE_SMALL_ID: entry_outside}})).await;

        let err = with_test_cdn_base(&cdn.base, download(&core, None))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("没有可用"), "{err}");
        assert_eq!(fallback_hits.load(Ordering::SeqCst), 0);

        fallback_task.abort();
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn download_update_and_delete_preserve_old_state_on_failures() {
        let dir = tempfile::tempdir().unwrap();
        let (core, sink) = open_core(dir.path(), Platform::MacOs);
        let cdn = TestCdn::start().await;

        // 1. Fresh download v1
        let v1_bytes = b"sensevoice-version-1-payload";
        set_manifest(
            &cdn,
            json!({
                "models": {
                    SENSEVOICE_SMALL_ID: model_entry(&cdn, "sv-v1.gguf", v1_bytes, "2026-06-21-11111111")
                }
            }),
        )
        .await;

        let before = with_test_cdn_base(&cdn.base, status(&core, None, true))
            .await
            .unwrap();
        assert_eq!(before.state, SpeechModelState::None);
        assert_eq!(before.available_size, Some(v1_bytes.len() as u64));

        let installed = with_test_cdn_base(&cdn.base, download(&core, None))
            .await
            .unwrap();
        assert_eq!(
            installed.state,
            SpeechModelState::Ready {
                version: "2026-06-21-11111111".into(),
                size: v1_bytes.len() as u64,
            }
        );
        assert!(installed.installed);
        let v1_path = PathBuf::from(installed.model_path.clone().unwrap());
        assert_eq!(fs::read(&v1_path).unwrap(), v1_bytes);
        assert!(sink.events().iter().any(|e| e.stage == DOWNLOAD_STAGE));
        assert!(sink.events().iter().any(|e| e.stage == DONE_STAGE));

        // 2. Wrong hash during update preserves v1 intact
        let v2_bytes = b"sensevoice-version-2-payload-longer";
        let bad_hash = with(
            model_entry(&cdn, "sv-v2.gguf", v2_bytes, "2026-07-01-22222222"),
            json!({"sha256": "ff".repeat(32)}),
        );
        set_manifest(&cdn, json!({"models": {SENSEVOICE_SMALL_ID: bad_hash}})).await;

        let err = with_test_cdn_base(&cdn.base, download(&core, None))
            .await
            .unwrap_err();
        assert_eq!(err.to_string(), crate::cdn::DIGEST_MISMATCH);
        assert_eq!(fs::read(&v1_path).unwrap(), v1_bytes);
        assert_eq!(
            core_speech::read_installed(&models_root(&core, None), SENSEVOICE_SMALL_ID)
                .unwrap()
                .version,
            "2026-06-21-11111111"
        );

        // 3. Full disk check rejects before starting and preserves v1
        set_manifest(
            &cdn,
            json!({
                "models": {
                    SENSEVOICE_SMALL_ID: model_entry(&cdn, "sv-v2.gguf", v2_bytes, "2026-07-01-22222222")
                }
            }),
        )
        .await;
        let _ = cdn.requests();
        let disk_err = with_test_cdn_base(
            &cdn.base,
            download_with_space(&core, None, |_| Ok(1024)),
        )
        .await
        .unwrap_err();
        assert!(disk_err.to_string().contains("磁盘空间不足"), "{disk_err}");
        // Only the manifest was fetched, never the model blob.
        assert!(!cdn.requests().iter().any(|p| p.contains("sv-v2.gguf")));
        assert_eq!(fs::read(&v1_path).unwrap(), v1_bytes);

        // 4. No network (unreachable endpoint) returns short Chinese error and preserves v1
        let closed = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let closed_base = format!("http://{}", closed.local_addr().unwrap());
        drop(closed);
        let net_err = with_test_cdn_base(&closed_base, download(&core, None))
            .await
            .unwrap_err();
        assert!(net_err.to_string().contains("无法连接"), "{net_err}");
        assert_eq!(fs::read(&v1_path).unwrap(), v1_bytes);

        // 5. Status detects available update
        let pending_update = with_test_cdn_base(&cdn.base, status(&core, None, true))
            .await
            .unwrap();
        assert_eq!(
            pending_update.state,
            SpeechModelState::Update {
                version: "2026-07-01-22222222".into(),
                size: v2_bytes.len() as u64,
            }
        );

        // 5. Update downloads v2 beside v1, replaces installed.json, and removes old v1 folder
        let updated = with_test_cdn_base(&cdn.base, download(&core, None))
            .await
            .unwrap();
        assert_eq!(
            updated.state,
            SpeechModelState::Ready {
                version: "2026-07-01-22222222".into(),
                size: v2_bytes.len() as u64,
            }
        );
        let v2_path = PathBuf::from(updated.model_path.clone().unwrap());
        assert_ne!(v1_path.parent(), v2_path.parent());
        assert_eq!(fs::read(&v2_path).unwrap(), v2_bytes);
        assert!(!v1_path.exists());

        // 6. Simulate a leftover old version folder (locked on Windows) and stale staging dir;
        //    next startup cleanup removes both while keeping v2 intact.
        let model_dir = core_speech::model_dir(&models_root(&core, None), SENSEVOICE_SMALL_ID).unwrap();
        let locked_old = model_dir.join("2026-06-21-11111111");
        let stale_stage = model_dir.join(".staging-999-0");
        fs::create_dir_all(&locked_old).unwrap();
        fs::write(locked_old.join(SENSEVOICE_SMALL_FILE), b"old-locked").unwrap();
        fs::create_dir_all(&stale_stage).unwrap();
        fs::write(stale_stage.join(SENSEVOICE_SMALL_FILE), b"half").unwrap();

        prune_stale_files(&core, None);
        assert!(!locked_old.exists());
        assert!(!stale_stage.exists());
        assert!(v2_path.is_file());

        // 7. Delete removes installed.json and version directory
        let deleted = with_test_cdn_base(&cdn.base, delete(&core, None))
            .await
            .unwrap();
        assert_eq!(deleted.state, SpeechModelState::None);
        assert!(!deleted.installed);
        assert!(!v2_path.exists());
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn half_download_and_cancel_leave_old_state_intact() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::MacOs);

        // Truncated HTTP stream (half download)
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let expected_body = b"0123456789abcdef";
        let manifest_body = json!({
            "models": {
                SENSEVOICE_SMALL_ID: {
                    "version": "2026-06-21-half",
                    "fileName": SENSEVOICE_SMALL_FILE,
                    "format": SENSEVOICE_SMALL_FORMAT,
                    "url": format!("{base}/half.gguf"),
                    "size": expected_body.len(),
                    "sha256": format!("{:x}", <sha2::Sha256 as sha2::Digest>::digest(expected_body)),
                }
            }
        })
        .to_string();

        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut req = Vec::new();
                let mut buf = [0u8; 512];
                while !req.ends_with(b"\r\n\r\n") {
                    let n = stream.read(&mut buf).await.unwrap();
                    if n == 0 {
                        break;
                    }
                    req.extend_from_slice(&buf[..n]);
                }
                let head_line = String::from_utf8_lossy(&req);
                if head_line.contains("manifest.json") {
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        manifest_body.len(),
                        manifest_body
                    );
                    let _ = stream.write_all(resp.as_bytes()).await;
                } else {
                    // Send only 5 of 16 bytes and close connection.
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n01234",
                        expected_body.len()
                    );
                    let _ = stream.write_all(resp.as_bytes()).await;
                }
            }
        });

        crate::cdn::forget_manifests().await;
        let err = with_test_cdn_base(&base, download(&core, None))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("下载中断"), "{err}");
        assert_eq!(
            core_speech::read_installed(&models_root(&core, None), SENSEVOICE_SMALL_ID),
            None
        );
        server.await.unwrap();

        // Cancel during a stalled download
        let stall_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let stall_base = format!("http://{}", stall_listener.local_addr().unwrap());
        let task = tokio::spawn({
            let core = core.clone();
            let stall_base = stall_base.clone();
            async move { with_test_cdn_base(&stall_base, download(&core, None)).await }
        });
        let (_conn, _) = tokio::time::timeout(
            std::time::Duration::from_secs(5),
            stall_listener.accept(),
        )
        .await
        .expect("server never accepted connection")
        .unwrap();

        cancel(&core);
        let err = tokio::time::timeout(std::time::Duration::from_secs(2), task)
            .await
            .expect("cancel timed out")
            .unwrap()
            .unwrap_err();
        assert_eq!(err.to_string(), DOWNLOAD_CANCELLED);
        assert_eq!(
            core_speech::read_installed(&models_root(&core, None), SENSEVOICE_SMALL_ID),
            None
        );
    }

    #[tokio::test]
    async fn cleanup_sync_and_backup_do_not_see_speech_model_folder() {
        let dir = tempfile::tempdir().unwrap();
        let user_root = dir.path().join("rime");
        fs::create_dir_all(&user_root).unwrap();
        let (core, _) = open_core(dir.path(), Platform::Android);
        let cdn = TestCdn::start().await;
        let payload = b"sensevoice-model-bytes";
        set_manifest(
            &cdn,
            json!({
                "models": {
                    SENSEVOICE_SMALL_ID: model_entry(&cdn, "sv.gguf", payload, "2026-06-21-33333333")
                }
            }),
        )
        .await;

        let installed = with_test_cdn_base(&cdn.base, download(&core, Some(&user_root)))
            .await
            .unwrap();
        assert!(installed.installed);
        let model_path = PathBuf::from(installed.model_path.unwrap());
        assert!(
            model_path.starts_with(core.env().data_dir.join("no_backup").join("speech-models")),
            "Android model must live in no_backup/speech-models: {}",
            model_path.display()
        );
        assert!(!model_path.starts_with(&user_root));

        // 1. Orphan cleanup (`清理残留文件`) must not see speech models,
        //    neither in app data nor even if a co-located root has `speech-models`.
        let orphans = crate::package_orphans::report(&core, &user_root).unwrap();
        assert!(
            orphans
                .files
                .iter()
                .all(|f| !f.path.contains("speech-models") && !f.path.contains("sensevoice")),
            "unexpected orphan: {:?}",
            orphans.files
        );
        let colocated_speech = user_root.join(core_speech::SPEECH_MODELS_DIR).join("probe.gguf");
        fs::create_dir_all(colocated_speech.parent().unwrap()).unwrap();
        fs::write(&colocated_speech, b"probe").unwrap();
        let orphans_colocated = crate::package_orphans::report(&core, &user_root).unwrap();
        assert!(
            orphans_colocated
                .files
                .iter()
                .all(|f| !f.path.contains("speech-models")),
            "co-located speech-models leaked into orphan cleanup: {:?}",
            orphans_colocated.files
        );
        fs::remove_dir_all(user_root.join(core_speech::SPEECH_MODELS_DIR)).unwrap();

        // 2. Legacy migration backup must not move or archive the speech model.
        fs::write(user_root.join("default.yaml"), "schema_list: []\n").unwrap();
        assert!(crate::package_migration::migrate_if_needed(&core, &user_root, &user_root).unwrap());
        assert!(model_path.is_file(), "migration must leave speech model untouched");
        let migrations_dir = user_root.join("migrations");
        if migrations_dir.is_dir() {
            let mut stack = vec![migrations_dir];
            while let Some(next) = stack.pop() {
                for entry in fs::read_dir(next).unwrap().flatten() {
                    let path = entry.path();
                    assert!(
                        !path.to_string_lossy().contains("sensevoice"),
                        "speech model leaked into backup: {}",
                        path.display()
                    );
                    if path.is_dir() {
                        stack.push(path);
                    }
                }
            }
        }

        // 3. Scheme profile sync export must not include speech models.
        let profile = crate::scheme_sync::export_profile(&core).unwrap();
        let profile_text = serde_json::to_string(&profile).unwrap();
        assert!(!profile_text.contains("sensevoice"));
        assert!(!profile_text.contains("speech-models"));

        assert_only_the_cdn_was_contacted();
    }
}
