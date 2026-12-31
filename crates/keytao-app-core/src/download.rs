use crate::{
    Core, CoreError, CoreEvent, cdn::CdnFile, events::InstallProgress,
    generic_rime::DEFAULT_MAX_EXPANDED_BYTES,
};
use futures_util::StreamExt;
use keytao_core::runtime_log::AppOperation;
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{self, Seek, Write},
    path::Path,
    time::{Duration, SystemTime},
};

pub use keytao_core::runtime_log::DOWNLOAD_CANCELLED;
const STALE_SCRATCH_AGE: Duration = Duration::from_secs(10 * 60);
const STALE_SCRATCH_DIR_PREFIXES: &[&str] = &[
    ".tmp",
    ".git-scheme-",
    ".local-archive-",
    ".repair-",
    ".keytao-exact-bundled-",
    "local-scheme-",
];

pub(crate) fn emit_progress(core: &Core, stage: &str, percent: u32, message: &str) {
    core.emit(CoreEvent::InstallProgress(InstallProgress {
        stage: stage.to_string(),
        percent,
        message: message.to_string(),
    }));
}

/// Downloads the archive of a built-in scheme. `url` is the address that the CDN manifest
/// publishes for it; every other address is refused.
pub async fn download_to_temp(core: &Core, url: String) -> Result<String, CoreError> {
    let mut cancel = core.download_cancel.subscribe();
    cancel.borrow_and_update();
    let result: Result<_, String> = AppOperation::run_async("download_scheme_archive", async {
        emit_progress(core, "downloading", 0, "正在下载...");
        if !crate::cdn::is_cdn_url(&url)? {
            crate::cdn::forget_manifests().await;
            return Err(crate::cdn::INVALID_FILE.into());
        }
        let manifest = tokio::select! {
            biased;
            _ = cancel.changed() => return Err(DOWNLOAD_CANCELLED.to_string()),
            manifest = crate::cdn::schemes_manifest() => manifest?,
        };
        let (key, entry) = manifest
            .schemes
            .into_iter()
            .find(|(_, entry)| entry.file.url == url)
            .ok_or("方案版本已变化，请重试")?;
        let mut temp =
            download_cdn_to_temp(core, &entry.file, &mut cancel, DEFAULT_MAX_EXPANDED_BYTES).await?;

        if key == crate::rime_snow::SCHEMA_ID {
            let bytes = crate::rime_snow::prepare_archive(
                core,
                std::fs::read(temp.path()).map_err(|e| e.to_string())?,
            )
            .map_err(|e| e.to_string())?;
            temp.as_file_mut().set_len(0).map_err(|e| e.to_string())?;
            temp.as_file_mut().rewind().map_err(|e| e.to_string())?;
            temp.write_all(&bytes).map_err(|e| e.to_string())?;
        }
        let temp_path = core.env().cache_dir.join("keytao_download.zip");
        temp.persist(&temp_path)
            .map_err(|e| format!("保存临时文件失败: {e}"))?;

        emit_progress(core, "extracting", 60, "下载完成，准备解压...");
        Ok(temp_path.to_string_lossy().into_owned())
    })
    .await;
    result.map_err(CoreError::Other)
}

pub(crate) async fn download_cdn_to_temp(
    core: &Core,
    file: &CdnFile,
    cancel: &mut tokio::sync::watch::Receiver<u64>,
    max_size: u64,
) -> Result<tempfile::NamedTempFile, String> {
    let result =
        download_to_temp_with(core, file.request()?, cancel, Some(file), Some(max_size)).await;
    if result.as_ref().is_err_and(|error| error != DOWNLOAD_CANCELLED) {
        crate::cdn::forget_manifests().await;
    }
    result.map(|(temp, _)| temp)
}

pub(crate) async fn download_to_temp_with(
    core: &Core,
    request: reqwest::RequestBuilder,
    cancel: &mut tokio::sync::watch::Receiver<u64>,
    expected: Option<&CdnFile>,
    max_size: Option<u64>,
) -> Result<(tempfile::NamedTempFile, reqwest::header::HeaderMap), String> {
    emit_progress(core, "downloading", 0, "正在下载...");
    download_with_progress(
        core,
        request,
        cancel,
        expected,
        max_size,
        |downloaded, total_size| {
            if total_size > 0 {
                let percent = (downloaded.saturating_mul(60) / total_size).min(60) as u32;
                emit_progress(
                    core,
                    "downloading",
                    percent,
                    &format!(
                        "正在下载... {:.1}MB / {:.1}MB",
                        downloaded as f64 / 1_048_576.0,
                        total_size as f64 / 1_048_576.0
                    ),
                );
            }
        },
    )
    .await
}

pub(crate) async fn download_with_progress(
    core: &Core,
    request: reqwest::RequestBuilder,
    cancel: &mut tokio::sync::watch::Receiver<u64>,
    expected: Option<&CdnFile>,
    max_size: Option<u64>,
    progress: impl FnMut(u64, u64),
) -> Result<(tempfile::NamedTempFile, reqwest::header::HeaderMap), String> {
    download_with_progress_in_dir(
        &core.env().cache_dir,
        request,
        cancel,
        expected,
        max_size,
        progress,
    )
    .await
}

pub(crate) async fn download_with_progress_in_dir(
    temp_dir: &Path,
    request: reqwest::RequestBuilder,
    cancel: &mut tokio::sync::watch::Receiver<u64>,
    expected: Option<&CdnFile>,
    max_size: Option<u64>,
    progress: impl FnMut(u64, u64),
) -> Result<(tempfile::NamedTempFile, reqwest::header::HeaderMap), String> {
    download_with_progress_in_dir_with_prefix(
        temp_dir,
        ".tmp",
        request,
        cancel,
        expected,
        max_size,
        progress,
    )
    .await
}

pub(crate) async fn download_with_progress_in_dir_with_prefix(
    temp_dir: &Path,
    temp_prefix: &str,
    request: reqwest::RequestBuilder,
    cancel: &mut tokio::sync::watch::Receiver<u64>,
    expected: Option<&CdnFile>,
    max_size: Option<u64>,
    mut progress: impl FnMut(u64, u64),
) -> Result<(tempfile::NamedTempFile, reqwest::header::HeaderMap), String> {
    let send = async {
        if expected.is_some() {
            return crate::cdn::send(request).await;
        }
        send_get_with_retry(request)
            .await
            .map_err(|e| format!("下载失败: {}", e.without_url()))
    };
    let response = tokio::select! {
        biased;
        _ = cancel.changed() => return Err(DOWNLOAD_CANCELLED.to_string()),
        response = send => response?,
    };
    if !response.status().is_success() {
        return Err(format!("下载失败，HTTP {}", response.status().as_u16()));
    }

    let expected_size = expected.and_then(|file| file.size);
    let total_size = expected_size
        .or_else(|| response.content_length())
        .unwrap_or(0);
    if max_size.is_some_and(|limit| total_size > limit) {
        return Err("下载文件超过大小限制".into());
    }
    if let (Some(expected_len), Some(content_len)) = (expected_size, response.content_length())
        && content_len != expected_len
    {
        return Err("下载大小与发布记录不符".into());
    }
    let mut downloaded = 0u64;
    let mut digest = Sha256::new();
    std::fs::create_dir_all(temp_dir).map_err(|e| e.to_string())?;
    let mut temp = tempfile::Builder::new()
        .prefix(temp_prefix)
        .tempfile_in(temp_dir)
        .map_err(|e| format!("保存临时文件失败: {e}"))?;
    let headers = response.headers().clone();
    let mut stream = response.bytes_stream();
    while let Some(chunk) = tokio::select! {
        biased;
        _ = cancel.changed() => return Err(DOWNLOAD_CANCELLED.to_string()),
        chunk = tokio::time::timeout(Duration::from_secs(30), stream.next()) =>
            chunk.map_err(|_| "下载超时：30 秒内未收到数据".to_string())?,
    } {
        let chunk = chunk.map_err(|e| format!("下载中断: {}", e.without_url()))?;
        downloaded += chunk.len() as u64;
        if max_size.is_some_and(|limit| downloaded > limit) {
            return Err("下载文件超过大小限制".into());
        }
        if expected_size.is_some_and(|size| downloaded > size) {
            return Err("下载大小与发布记录不符".into());
        }
        digest.update(&chunk);
        temp.write_all(&chunk)
            .map_err(|e| format!("保存临时文件失败: {e}"))?;
        progress(downloaded, total_size);
    }
    if expected_size.is_some_and(|size| downloaded != size) {
        return Err("下载大小与发布记录不符".into());
    }
    if expected.is_some_and(|file| !file.matches(&digest.finalize())) {
        return Err(crate::cdn::DIGEST_MISMATCH.into());
    }
    Ok((temp, headers))
}

pub(crate) async fn send_get_with_retry(
    request: reqwest::RequestBuilder,
) -> Result<reqwest::Response, reqwest::Error> {
    let retry = request.try_clone();
    let result = request.send().await;
    if let (Some(retry), Err(error)) = (retry, &result)
        && !error.is_redirect()
        && (error.is_connect() || error.is_timeout() || error.is_request())
    {
        tokio::time::sleep(Duration::from_millis(300)).await;
        return retry.send().await;
    }
    result
}

fn is_aged_scratch(meta: &fs::Metadata, now: SystemTime) -> bool {
    meta.modified()
        .ok()
        .and_then(|modified| now.duration_since(modified).ok())
        .is_some_and(|age| age >= STALE_SCRATCH_AGE)
}

fn classify_scratch_entry(
    name: &str,
    meta: &fs::Metadata,
    now: SystemTime,
) -> Option<bool> {
    if crate::package_fs::is_link(meta) {
        return None;
    }
    if meta.is_file() {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if meta.nlink() != 1 {
                return None;
            }
        }
        if name == "keytao_download.zip" || (name.starts_with(".tmp") && is_aged_scratch(meta, now))
        {
            return Some(false);
        }
        return None;
    }
    if meta.is_dir()
        && STALE_SCRATCH_DIR_PREFIXES
            .iter()
            .any(|prefix| name.starts_with(prefix))
        && is_aged_scratch(meta, now)
    {
        return Some(true);
    }
    None
}

fn prune_stale_download_scratch_at(cache_dir: &Path, now: SystemTime) {
    let Ok(dir_meta) = fs::symlink_metadata(cache_dir) else {
        return;
    };
    if !dir_meta.is_dir() || crate::package_fs::is_link(&dir_meta) {
        return;
    }
    let Ok(entries) = fs::read_dir(cache_dir) else {
        return;
    };
    let candidates: Vec<_> = entries
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name().into_string().ok()?;
            let path = entry.path();
            let meta = fs::symlink_metadata(&path).ok()?;
            let is_dir = classify_scratch_entry(&name, &meta, now)?;
            Some((name, path, is_dir))
        })
        .collect();
    if candidates.is_empty() {
        return;
    }
    let Ok(_lease) = crate::package_fs::file_lease(&cache_dir.join(".scratch.lease"), false) else {
        return;
    };
    for (name, path, _) in candidates {
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        let Some(is_dir) = classify_scratch_entry(&name, &meta, now) else {
            continue;
        };
        let result = if is_dir {
            crate::package_fs::remove_dir_all(&path)
        } else {
            fs::remove_file(&path)
        };
        match result {
            Ok(()) => tracing::info!(path = %path.display(), "Removed stale download scratch"),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => {
                tracing::warn!(path = %path.display(), %error, "Cannot remove stale download scratch")
            }
        }
    }
}

pub(crate) fn prune_stale_download_scratch(core: &Core) {
    prune_stale_download_scratch_at(&core.env().cache_dir, SystemTime::now());
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        AppEnv, EventSink, Platform,
        cdn::{
            tests::{TestCdn, with},
            with_test_cdn_base,
        },
    };
    use serde_json::json;
    use std::{path::Path, sync::Arc};
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::{TcpListener, TcpStream},
    };

    struct NullSink;

    impl EventSink for NullSink {
        fn emit(&self, _: CoreEvent) {}
    }

    fn open_core(path: &Path) -> Arc<Core> {
        Core::new(
            AppEnv {
                data_dir: path.into(),
                cache_dir: path.join("cache"),
                resource_dir: path.join("resources"),
                app_version: "test".into(),
                platform: Platform::MacOs,
            },
            Arc::new(NullSink),
        )
        .unwrap()
    }

    async fn download_archive(
        core: &Core,
        cdn: &TestCdn,
        entry: serde_json::Value,
    ) -> Result<String, CoreError> {
        let url = entry["url"].as_str().unwrap().to_owned();
        cdn.manifest(json!({"schemes": {"keytao": entry}}));
        crate::cdn::forget_manifests().await;
        with_test_cdn_base(&cdn.base, download_to_temp(core, url)).await
    }

    async fn read_request_headers(stream: &mut TcpStream) {
        let mut request = Vec::new();
        let mut buffer = [0; 1024];
        while !request.ends_with(b"\r\n\r\n") {
            let count = stream.read(&mut buffer).await.unwrap();
            assert_ne!(count, 0, "request ended prematurely");
            request.extend_from_slice(&buffer[..count]);
        }
    }

    #[tokio::test]
    async fn cancel_download_interrupts_a_stalled_response() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let download = tokio::spawn({
            let core = core.clone();
            async move {
                let archive = format!("{url}/scheme.zip");
                with_test_cdn_base(&url, download_to_temp(&core, archive)).await
            }
        });
        let (_connection, _) = tokio::time::timeout(Duration::from_secs(5), listener.accept())
            .await
            .expect("local server was not connected")
            .unwrap();

        core.cancel_download();
        let error = tokio::time::timeout(Duration::from_secs(1), download)
            .await
            .expect("download cancellation timed out")
            .unwrap()
            .unwrap_err();
        assert_eq!(error.to_string(), DOWNLOAD_CANCELLED);
    }

    #[tokio::test]
    async fn an_address_outside_the_cdn_is_refused_without_a_request() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        let cdn = TestCdn::start().await;
        let url = "https://github.com/xkinput/KeyTao/releases/download/v1/keytao-v1.zip";
        let error = with_test_cdn_base(&cdn.base, download_to_temp(&core, url.into()))
            .await
            .unwrap_err();
        assert_eq!(error.to_string(), crate::cdn::INVALID_FILE);
        assert!(cdn.requests().is_empty());
    }

    #[tokio::test]
    async fn cancel_before_download_does_not_cancel_the_next_download() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        let cdn = TestCdn::start().await;
        let body: Vec<u8> = (0..3 * 65_536 + 31).map(|i| (i % 251) as u8).collect();

        core.cancel_download();
        let path = download_archive(&core, &cdn, cdn.file("scheme.zip", &body)).await.unwrap();
        assert_eq!(std::fs::read(path).unwrap(), body);
    }

    #[tokio::test]
    async fn scheme_download_rejects_an_oversized_archive_before_writing_to_cache() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        let cdn = TestCdn::start().await;
        let size = json!({"size": DEFAULT_MAX_EXPANDED_BYTES + 1});
        let entry = with(cdn.file("scheme.zip", b"content"), size);
        let error = download_archive(&core, &cdn, entry).await.unwrap_err();
        assert_eq!(error.to_string(), "下载文件超过大小限制");
        assert!(!core.env().cache_dir.exists());
    }

    #[tokio::test]
    async fn interrupted_download_keeps_existing_archive_and_removes_partial_file() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        std::fs::create_dir_all(core.env().cache_dir.clone()).unwrap();
        let archive = core.env().cache_dir.join("keytao_download.zip");
        std::fs::write(&archive, b"previous archive").unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let cdn = TestCdn::start().await;
        let request = reqwest::Client::builder()
            .no_proxy()
            .build()
            .unwrap()
            .get(format!("http://{}", listener.local_addr().unwrap()));
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            read_request_headers(&mut stream).await;
            stream
                .write_all(
                    b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\npartial",
                )
                .await
                .unwrap();
        });

        let mut cancel = core.download_cancel.subscribe();
        let error = download_to_temp_with(&core, request, &mut cancel, None, None).await.unwrap_err();
        assert!(error.contains("下载中断"), "{error}");
        server.await.unwrap();

        // The checks of a CDN file: size and digest.
        for change in [json!({"size": 99}), json!({"size": 3}), json!({"sha256": "ab".repeat(32)})] {
            let entry = with(cdn.file("scheme.zip", b"content"), change);
            download_archive(&core, &cdn, entry).await.unwrap_err();
        }
        assert_eq!(std::fs::read(&archive).unwrap(), b"previous archive");
        assert_eq!(
            std::fs::read_dir(core.env().cache_dir.clone())
                .unwrap()
                .count(),
            1
        );
    }

    #[test]
    fn startup_scratch_cleanup_removes_crashed_downloads_and_keeps_app_data() {
        let dir = tempfile::tempdir().unwrap();
        let cache = dir.path();
        fs::write(cache.join("keytao_download.zip"), b"crashed zip").unwrap();
        fs::write(cache.join(".tmpABCDEF"), b"partial download").unwrap();
        fs::write(cache.join("app-state.json"), b"{}").unwrap();
        fs::write(cache.join("release_cache.json"), b"{}").unwrap();
        let git_dir = cache.join(".git-scheme-123456");
        let local_dir = cache.join(".local-archive-123456");
        let repair_dir = cache.join(".repair-123456");
        let android_dir = cache.join("local-scheme-uuid");
        let logs_dir = cache.join("logs");
        for subdir in [&git_dir, &local_dir, &repair_dir, &android_dir, &logs_dir] {
            fs::create_dir_all(subdir).unwrap();
            fs::write(subdir.join("payload"), b"data").unwrap();
        }

        // Fresh .tmp / import directories are untouched on startup, while keytao_download.zip is removed.
        let now = SystemTime::now();
        prune_stale_download_scratch_at(cache, now);
        assert!(!cache.join("keytao_download.zip").exists());
        assert!(cache.join(".tmpABCDEF").is_file());
        for subdir in [&git_dir, &local_dir, &repair_dir, &android_dir, &logs_dir] {
            assert!(subdir.is_dir());
        }

        // Once older than STALE_SCRATCH_AGE, crashed scratch files & directories are removed,
        // while app-state.json, release_cache.json, and logs/ are strictly preserved.
        let future = now + STALE_SCRATCH_AGE + Duration::from_secs(5);
        prune_stale_download_scratch_at(cache, future);
        assert!(!cache.join(".tmpABCDEF").exists());
        for subdir in [&git_dir, &local_dir, &repair_dir, &android_dir] {
            assert!(!subdir.exists(), "{}", subdir.display());
        }
        assert!(cache.join("app-state.json").is_file());
        assert!(cache.join("release_cache.json").is_file());
        assert!(logs_dir.join("payload").is_file());
    }

    #[cfg(unix)]
    #[test]
    fn startup_scratch_cleanup_ignores_symlinks() {
        use std::os::unix::fs::symlink;

        let dir = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let protected = outside.path().join("important.yaml");
        fs::write(&protected, b"keep").unwrap();
        let linked = dir.path().join("keytao_download.zip");
        symlink(&protected, &linked).unwrap();

        prune_stale_download_scratch_at(dir.path(), SystemTime::now() + STALE_SCRATCH_AGE);
        assert!(fs::symlink_metadata(&linked).unwrap().file_type().is_symlink());
        assert_eq!(fs::read(&protected).unwrap(), b"keep");
    }
}
