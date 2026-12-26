use super::{AppUpdateInfo, RELEASES, includes_prereleases, parse_version, update_runtime};
use crate::{
    AppRuntime, Core,
    download::{download_with_progress, emit_progress},
    http_client::{ClientProfile, cached_client},
};
use keytao_core::runtime_log::AppOperation;
use reqwest::{Client, redirect::Policy};
use semver::Version;
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Read, Seek},
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};

const MAX_PACKAGE_BYTES: u64 = 512 * 1024 * 1024;
const MAX_ASSET_PAGE_BYTES: usize = 512 * 1024;
const STALE_TEMP_AGE: Duration = Duration::from_secs(10 * 60);
const PACKAGE_ASSET_SUFFIXES: &[&str] = &[
    "-macos.dmg",
    "-macos-arm64.dmg",
    "-macos-x86_64.dmg",
    "-windows-x64-setup.exe",
    "-linux-x64.deb",
    "-linux-arm64.deb",
    "-linux-x64.rpm",
    "-linux-arm64.rpm",
    "-android-arm64-release.apk",
    "-android-arm-release.apk",
    "-android-x86_64-release.apk",
];

pub(crate) struct VerifiedPackage {
    runtime: AppRuntime,
    version: Version,
    path: PathBuf,
    digest: [u8; 32],
}

pub(super) fn install_mode(info: &AppUpdateInfo) -> &'static str {
    if info.requires_uninstall {
        return "uninstall_required";
    }
    let current_runtime =
        AppRuntime::from_str_opt(&info.current_runtime).unwrap_or(AppRuntime::Flutter);
    match package_suffix(current_runtime) {
        None => "link",
        #[cfg(windows)]
        Some(_) if super::windows::can_restart(current_runtime) => "restart",
        #[cfg(target_os = "linux")]
        Some(suffix)
            if linux_can_upgrade(&info.current_version, &info.latest_version)
                && super::linux::can_install(suffix) =>
        {
            "restart"
        }
        #[cfg(target_os = "macos")]
        Some(_) if super::macos::can_install() => "restart",
        Some(_) => "package",
    }
}

#[cfg(any(target_os = "linux", test))]
fn linux_can_upgrade(current: &str, latest: &str) -> bool {
    let (Some(current), Some(latest)) = (parse_version(current), parse_version(latest)) else {
        return false;
    };
    // The existing DEB and RPM headers sort same-base prereleases above stable.
    current.pre.is_empty()
        || !latest.pre.is_empty()
        || (current.major, current.minor, current.patch)
            != (latest.major, latest.minor, latest.patch)
}

#[cfg_attr(not(target_os = "linux"), allow(unused_variables))]
fn package_suffix(runtime: AppRuntime) -> Option<&'static str> {
    match (std::env::consts::OS, std::env::consts::ARCH) {
        ("macos", "aarch64") => Some("macos-arm64.dmg"),
        ("macos", "x86_64") => Some("macos-x86_64.dmg"),
        ("windows", "aarch64" | "x86_64") => Some("windows-x64-setup.exe"),
        ("android", "aarch64") => Some("android-arm64-release.apk"),
        ("android", "arm") => Some("android-arm-release.apk"),
        ("android", "x86_64") => Some("android-x86_64-release.apk"),
        #[cfg(target_os = "linux")]
        ("linux", arch @ ("x86_64" | "aarch64")) => super::linux::package_suffix(arch, runtime),
        _ => None,
    }
}

fn validate_version_for_runtime(
    current: &str,
    current_runtime: AppRuntime,
    target_runtime: AppRuntime,
    requested: &str,
    include_prereleases: bool,
) -> Result<Version, String> {
    let current = parse_version(current).ok_or("无法识别当前 KeyTao 版本")?;
    let requested = Version::parse(requested).map_err(|_| "升级版本号无效")?;
    if !include_prereleases && !requested.pre.is_empty() {
        return Err("升级版本不适用于当前 KeyTao 通道".into());
    }
    if target_runtime == current_runtime && requested <= current {
        return Err("升级版本不适用于当前 KeyTao".into());
    }
    Ok(requested)
}

#[cfg(test)]
fn validate_version(
    current: &str,
    requested: &str,
    include_prereleases: bool,
) -> Result<Version, String> {
    validate_version_for_runtime(
        current,
        AppRuntime::Flutter,
        AppRuntime::Flutter,
        requested,
        include_prereleases,
    )
}

fn asset_href(tag: &str, filename: &str) -> String {
    format!("href=\"/xkinput/keytao-app/releases/download/{tag}/{filename}\"")
}

fn asset_digest(page: &str, tag: &str, filename: &str) -> Option<[u8; 32]> {
    // shortcut: read GitHub's asset markup until releases provide a checksum file.
    let href = asset_href(tag, filename);
    let label = format!("aria-label=\"Copy to clipboard digest for {filename}\"");
    let mut items = page.split("<li ").skip(1).filter_map(|item| {
        let item = item.split_once("</li>")?.0;
        item.contains(&href).then_some(item)
    });
    let item = items.next()?;
    if items.next().is_some() {
        return None;
    }
    let digest = item.split("<clipboard-copy ").skip(1).find_map(|copy| {
        let attributes = copy.split_once('>')?.0;
        if !attributes.contains(&label) {
            return None;
        }
        attributes
            .split_once(" value=\"sha256:")?
            .1
            .split_once('"')
            .map(|(value, _)| value)
    })?;
    if digest.len() != 64 || !digest.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return None;
    }
    let mut bytes = [0; 32];
    for (index, byte) in bytes.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&digest[index * 2..index * 2 + 2], 16).ok()?;
    }
    Some(bytes)
}

fn package_asset_for_runtime(
    page: &str,
    tag: &str,
    runtime: AppRuntime,
    version: &Version,
    suffix: &str,
) -> Option<(String, [u8; 32])> {
    let prefix = runtime.asset_prefix();
    let mut filename = format!("{prefix}{version}-{suffix}");
    if matches!(suffix, "macos-arm64.dmg" | "macos-x86_64.dmg")
        && !page.contains(&asset_href(tag, &filename))
    {
        filename = format!("{prefix}{version}-macos.dmg");
    }
    let digest = asset_digest(page, tag, &filename)?;
    Some((filename, digest))
}

#[cfg(test)]
fn package_asset(
    page: &str,
    tag: &str,
    version: &Version,
    suffix: &str,
) -> Option<(String, [u8; 32])> {
    package_asset_for_runtime(page, tag, AppRuntime::Flutter, version, suffix)
}

fn client() -> Result<Client, String> {
    cached_client(ClientProfile::UpdatePackage, || {
        let builder = Client::builder()
            .user_agent("keytao-app-updater")
            .connect_timeout(Duration::from_secs(8))
            .read_timeout(Duration::from_secs(30))
            .https_only(cfg!(not(test)))
            .redirect(Policy::custom(|attempt| {
                if attempt.previous().len() < 5
                    && crate::cdn::is_allowed_update_redirect_host(attempt.url())
                {
                    attempt.follow()
                } else {
                    attempt.error("Unexpected KeyTao update redirect")
                }
            }));
        #[cfg(test)]
        let builder = builder.no_proxy();
        builder
    })
}

fn cdn_package_asset_for_runtime(
    index: &crate::cdn::AppReleaseIndex,
    cdn_base: &str,
    tag: &str,
    runtime: AppRuntime,
    version: &Version,
    suffix: &str,
) -> Option<(String, [u8; 32], String)> {
    let release = index.releases.iter().find(|rel| rel.tag == tag)?;
    let prefix = runtime.asset_prefix();
    let preferred = format!("{prefix}{version}-{suffix}");
    let asset = release
        .assets
        .iter()
        .find(|item| item.name == preferred)
        .or_else(|| {
            matches!(suffix, "macos-arm64.dmg" | "macos-x86_64.dmg").then(|| {
                let universal = format!("{prefix}{version}-macos.dmg");
                release.assets.iter().find(|item| item.name == universal)
            })?
        })?;
    let digest = crate::cdn::parse_sha256_hex(&asset.sha256)?;
    if !crate::cdn::is_allowed_cdn_asset_url(&asset.url, cdn_base) {
        return None;
    }
    Some((asset.name.clone(), digest, asset.url.clone()))
}

async fn fetch_package_asset(
    client: &Client,
    tag: &str,
    runtime: AppRuntime,
    version: &Version,
    suffix: &str,
) -> Result<Option<(String, [u8; 32])>, String> {
    let mut response = client
        .get(format!("{RELEASES}/expanded_assets/{tag}"))
        .timeout(Duration::from_secs(12))
        .send()
        .await
        .map_err(|error| error.without_url().to_string())?;
    if response.status() == reqwest::StatusCode::NOT_FOUND {
        return Ok(None);
    }
    response = response
        .error_for_status()
        .map_err(|error| error.without_url().to_string())?;
    let mut page = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|error| error.without_url().to_string())?
    {
        if page.len() + chunk.len() > MAX_ASSET_PAGE_BYTES {
            return Err("GitHub 发布资产列表超过大小限制".into());
        }
        page.extend_from_slice(&chunk);
    }
    Ok(package_asset_for_runtime(
        &String::from_utf8_lossy(&page),
        tag,
        runtime,
        version,
        suffix,
    ))
}

fn verified_file(path: &Path, digest: [u8; 32]) -> Result<File, String> {
    if !fs::symlink_metadata(path).is_ok_and(|meta| meta.is_file()) {
        return Err("升级包不存在或文件类型不正确".into());
    }
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        // Keep the same verified file in place through ShellExecute.
        options.share_mode(1);
    }
    let mut file = options.open(path).map_err(|error| error.to_string())?;
    verify_contents(&mut file, digest)?;
    Ok(file)
}

fn verify_contents(file: &mut File, digest: [u8; 32]) -> Result<(), String> {
    file.rewind().map_err(|error| error.to_string())?;
    let mut hash = Sha256::new();
    let size = std::io::copy(&mut file.take(MAX_PACKAGE_BYTES + 1), &mut hash)
        .map_err(|error| error.to_string())?;
    if size == 0 || size > MAX_PACKAGE_BYTES || <[u8; 32]>::from(hash.finalize()) != digest {
        return Err("升级包 SHA-256 校验失败，请重新下载".into());
    }
    Ok(())
}

fn persist_verified_package(
    mut temp: tempfile::NamedTempFile,
    target: &Path,
    digest: [u8; 32],
) -> Result<(), String> {
    verify_contents(temp.as_file_mut(), digest)?;
    temp.as_file()
        .sync_all()
        .map_err(|error| error.to_string())?;
    temp.persist(target).map_err(|error| error.to_string())?;
    Ok(())
}

fn verified_update_cache(cache_root: &Path) -> Result<Option<PathBuf>, String> {
    let cache = cache_root.join("app-updates");
    for dir in [cache_root, cache.as_path()] {
        match fs::symlink_metadata(dir) {
            Ok(meta) if meta.is_dir() && !crate::package_fs::is_link(&meta) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            _ => return Err("升级包缓存目录无效".into()),
        }
    }
    Ok(Some(cache))
}

fn cached_package_version_for_runtime(name: &str, runtime: AppRuntime) -> Option<Version> {
    let name = name.strip_prefix(runtime.asset_prefix())?;
    let release = PACKAGE_ASSET_SUFFIXES
        .iter()
        .find_map(|suffix| name.strip_suffix(suffix))?;
    let version = parse_version(release)?;
    (version.to_string() == release).then_some(version)
}

fn is_stale_temp_entry(name: &str, meta: &fs::Metadata, now: SystemTime) -> bool {
    name.starts_with(".tmp")
        && meta
            .modified()
            .ok()
            .and_then(|modified| now.duration_since(modified).ok())
            .is_some_and(|age| age >= STALE_TEMP_AGE)
}

fn remove_cached_file(path: &Path) -> bool {
    match fs::remove_file(path) {
        Ok(()) => {
            tracing::info!(path = %path.display(), "Removed cached app update");
            false
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => false,
        Err(error) => {
            tracing::warn!(path = %path.display(), %error, "Cannot remove cached app update");
            true
        }
    }
}

fn prune_cached_updates_at(
    cache: &Path,
    active_runtime: AppRuntime,
    target_runtime: AppRuntime,
    installed: &Version,
    pending: Option<(AppRuntime, &str)>,
    now: SystemTime,
) -> bool {
    if ![cache.parent().unwrap_or(cache), cache].into_iter().all(|dir| {
        fs::symlink_metadata(dir)
            .is_ok_and(|meta| meta.is_dir() && !crate::package_fs::is_link(&meta))
    }) {
        return false;
    }
    let Ok(entries) = fs::read_dir(cache) else {
        return false;
    };
    let mut flutter_candidates = Vec::new();
    let mut exact_candidates = Vec::new();
    let mut stale_temps = Vec::new();
    for entry in entries.flatten() {
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if !meta.is_file() || crate::package_fs::is_link(&meta) {
            continue;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if meta.nlink() != 1 {
                continue;
            }
        }
        if let Some(version) = cached_package_version_for_runtime(&name, AppRuntime::Flutter) {
            flutter_candidates.push((version, name, path));
        } else if let Some(version) = cached_package_version_for_runtime(&name, AppRuntime::Exact) {
            exact_candidates.push((version, name, path));
        } else if is_stale_temp_entry(&name, &meta, now) {
            stale_temps.push(path);
        }
    }

    let mut had_retryable_error = false;
    for (runtime, candidates) in [
        (AppRuntime::Flutter, &flutter_candidates),
        (AppRuntime::Exact, &exact_candidates),
    ] {
        let keep = pending
            .and_then(|(pending_runtime, name)| (pending_runtime == runtime).then_some(name))
            .or_else(|| {
                if runtime == active_runtime {
                    candidates
                        .iter()
                        .filter(|(version, _, _)| version > installed)
                        .max_by(|a, b| a.0.cmp(&b.0))
                        .map(|(_, name, _)| name.as_str())
                } else if runtime == target_runtime {
                    candidates
                        .iter()
                        .max_by(|a, b| a.0.cmp(&b.0))
                        .map(|(_, name, _)| name.as_str())
                } else {
                    None
                }
            });
        for (_, name, path) in candidates {
            if keep == Some(name.as_str()) {
                continue;
            }
            had_retryable_error |= remove_cached_file(path);
        }
    }
    for path in stale_temps {
        had_retryable_error |= remove_cached_file(&path);
    }
    had_retryable_error
}

pub(crate) fn prune_app_update_cache(core: &Core) {
    let Some(installed) = parse_version(&core.env().app_version) else {
        return;
    };
    let cache_root = core.env().cache_dir.clone();
    let Ok(Some(cache)) = verified_update_cache(&cache_root) else {
        return;
    };
    let active_runtime = core.runtime();
    let target_runtime = update_runtime(core);
    let had_retryable_error =
        if let Ok(_lease) = crate::package_fs::file_lease(&cache.join(".lease"), false) {
            prune_cached_updates_at(
                &cache,
                active_runtime,
                target_runtime,
                &installed,
                None,
                SystemTime::now(),
            )
        } else {
            false
        };
    // On Windows, a silent setup.exe launched with /KEYTAO_RESTART can still be
    // exiting for a few hundred milliseconds after spawning the upgraded app.
    // Retry once shortly after startup so the just-completed installer is removed.
    if had_retryable_error {
        let _ = std::thread::Builder::new()
            .name("keytao-update-prune-retry".into())
            .spawn(move || {
                std::thread::sleep(Duration::from_secs(4));
                let Ok(Some(cache)) = verified_update_cache(&cache_root) else {
                    return;
                };
                if let Ok(_lease) = crate::package_fs::file_lease(&cache.join(".lease"), false) {
                    prune_cached_updates_at(
                        &cache,
                        active_runtime,
                        target_runtime,
                        &installed,
                        None,
                        SystemTime::now(),
                    );
                }
            });
    }
}

async fn download_update_from_url(
    core: &Core,
    client: &Client,
    target_url: String,
    cancel_rx: &mut tokio::sync::watch::Receiver<u64>,
) -> Result<(tempfile::NamedTempFile, reqwest::header::HeaderMap), String> {
    let mut last_percent = 0;
    download_with_progress(
        core,
        client.get(target_url),
        cancel_rx,
        None,
        Some(MAX_PACKAGE_BYTES),
        |received, total| {
            if total != 0 {
                let percent = (received.saturating_mul(100) / total).min(100) as u32;
                if percent != last_percent {
                    last_percent = percent;
                    emit_progress(core, "app_update_downloading", percent, "正在下载升级包");
                }
            }
        },
    )
    .await
}

pub async fn download_app_update(core: &Core, requested: &str) -> Result<bool, String> {
    let _operation = AppOperation::start("download_app_update");
    let mut package = core.app_update_package.lock().await;
    let current_runtime = core.runtime();
    let target_runtime = update_runtime(core);
    let version = validate_version_for_runtime(
        &core.env().app_version,
        current_runtime,
        target_runtime,
        requested,
        includes_prereleases(core),
    )?;
    if super::update_requires_uninstall(
        &core.env().app_version,
        current_runtime,
        target_runtime,
        &version.to_string(),
    ) {
        return Err(
            "跨版本或跨客户端版本线切换不支持一键安装，请先卸载当前版本后再前往发布页手动下载安装"
                .into(),
        );
    }
    let Some(suffix) = tokio::task::spawn_blocking(move || package_suffix(current_runtime))
        .await
        .map_err(|error| error.to_string())?
    else {
        return Ok(false);
    };
    let client = client()?;
    let tag = target_runtime.format_tag(&version);
    let resolved_cdn = if let Some((cdn_base, index)) = crate::cdn::fetch_app_release_index().await {
        cdn_package_asset_for_runtime(&index, &cdn_base, &tag, target_runtime, &version, suffix)
    } else {
        None
    };
    let (filename, digest, cdn_url) = match resolved_cdn {
        Some((filename, digest, cdn_url)) => (filename, digest, Some(cdn_url)),
        None => {
            let Some((filename, digest)) =
                fetch_package_asset(&client, &tag, target_runtime, &version, suffix).await?
            else {
                return Ok(false);
            };
            (filename, digest, None)
        }
    };
    let cache_root = &core.env().cache_dir;
    let cache = cache_root.join("app-updates");
    verified_update_cache(cache_root)?;
    fs::create_dir_all(&cache).map_err(|error| error.to_string())?;
    verified_update_cache(cache_root)?.ok_or("升级包缓存目录无效")?;
    let lease = crate::package_fs::file_lease(&cache.join(".lease"), false)
        .map_err(|error| error.to_string())?;
    let path = cache.join(&filename);
    let cached = {
        let path = path.clone();
        tokio::task::spawn_blocking(move || verified_file(&path, digest).is_ok())
            .await
            .map_err(|error| error.to_string())?
    };
    let temp = if cached {
        None
    } else {
        let (_cancel_sender, mut cancel) = tokio::sync::watch::channel(0);
        let github_url = format!("{RELEASES}/download/{tag}/{filename}");
        emit_progress(core, "app_update_downloading", 0, "正在下载升级包");
        let (temp, _) = if let Some(primary_cdn_url) = cdn_url {
            match download_update_from_url(core, &client, primary_cdn_url, &mut cancel).await {
                Ok(done) => done,
                Err(error) if error == crate::download::DOWNLOAD_CANCELLED => return Err(error),
                Err(error) => {
                    tracing::warn!(%error, "CDN app update download failed; retrying from GitHub Releases");
                    download_update_from_url(core, &client, github_url, &mut cancel).await?
                }
            }
        } else {
            download_update_from_url(core, &client, github_url, &mut cancel).await?
        };
        emit_progress(core, "app_update_verifying", 100, "正在校验升级包");
        Some(temp)
    };
    let target = path.clone();
    let cache_root = cache_root.clone();
    let installed = parse_version(&core.env().app_version);
    tokio::task::spawn_blocking(move || {
        let _lease = lease;
        verified_update_cache(&cache_root)?.ok_or("升级包缓存目录无效")?;
        if let Some(temp) = temp {
            persist_verified_package(temp, &target, digest)?;
        }
        if let Some(installed) = installed {
            prune_cached_updates_at(
                &cache,
                current_runtime,
                target_runtime,
                &installed,
                Some((target_runtime, &filename)),
                SystemTime::now(),
            );
        }
        Ok::<_, String>(())
    })
    .await
    .map_err(|error| error.to_string())??;
    *package = Some(VerifiedPackage {
        runtime: target_runtime,
        version,
        path,
        digest,
    });
    Ok(true)
}

pub async fn open_app_update_package(
    core: &Core,
    requested: &str,
    restart: bool,
) -> Result<String, String> {
    let _operation = AppOperation::start("open_app_update_package");
    #[cfg_attr(not(any(target_os = "linux", target_os = "macos")), allow(unused_mut))]
    let mut package = core.app_update_package.lock().await;
    let target_runtime = update_runtime(core);
    let version = validate_version_for_runtime(
        &core.env().app_version,
        core.runtime(),
        target_runtime,
        requested,
        includes_prereleases(core),
    )?;
    if super::update_requires_uninstall(
        &core.env().app_version,
        core.runtime(),
        target_runtime,
        &version.to_string(),
    ) {
        return Err(
            "跨版本或跨客户端版本线切换不支持一键安装，请先卸载当前版本后再手动安装新版本".into(),
        );
    }
    #[cfg(target_os = "linux")]
    if restart && !linux_can_upgrade(&core.env().app_version, requested) {
        return Err("系统包版本排序需要手动安装此升级包".into());
    }
    let verified = package
        .as_ref()
        .filter(|package| package.runtime == target_runtime && package.version == version)
        .ok_or("请先下载并校验此版本的升级包")?;
    let current_runtime = core.runtime();
    let path = verified.path.clone();
    let digest = verified.digest;
    let installed_path = tokio::task::spawn_blocking(move || {
        let file = verified_file(&path, digest)?;
        #[cfg(windows)]
        {
            let _keep_locked = file;
            super::windows::open_installer(current_runtime, &path, restart)?;
        }
        #[cfg(target_os = "linux")]
        if restart {
            let suffix = package_suffix(current_runtime)
                .ok_or("当前 Linux 安装来源已变化，请重新检查更新")?;
            super::linux::install_update(&path, suffix, digest, file)?;
            remove_cached_file(&path);
        }
        #[cfg(target_os = "macos")]
        if restart {
            let _ = current_runtime;
            super::macos::install_update(&path, digest, file)?;
            remove_cached_file(&path);
        }
        #[cfg(not(any(windows, target_os = "linux", target_os = "macos")))]
        {
            let _keep_verified = file;
            let _ = current_runtime;
            if restart {
                return Err("当前平台需要在系统安装程序中升级".into());
            }
        }
        Ok::<String, String>(path.to_string_lossy().into_owned())
    })
    .await
    .map_err(|error| error.to_string())??;
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if restart {
        *package = None;
    }
    Ok(installed_path)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn release_asset(tag: &str, filename: &str, checksum: &str) -> String {
        format!(
            "<li class=\"asset\"><a href=\"/xkinput/keytao-app/releases/download/{tag}/{filename}\"></a><clipboard-copy aria-label=\"Copy to clipboard digest for {filename}\" value=\"sha256:{checksum}\"></clipboard-copy></li>"
        )
    }

    #[test]
    fn digest_must_belong_to_the_exact_published_asset() {
        let tag = "v1.2.16";
        let filename = "keytao-app-1.2.16-macos.dmg";
        let checksum = "ab".repeat(32);
        let item = release_asset(tag, filename, &checksum);
        assert_eq!(asset_digest(&item, tag, filename), Some([0xab; 32]));
        assert_eq!(
            asset_digest(
                &item.replace("digest for keytao-app", "digest for another"),
                tag,
                filename
            ),
            None
        );
        assert_eq!(
            asset_digest(
                &item.replace(checksum.as_str(), "not-a-digest"),
                tag,
                filename
            ),
            None
        );
        assert_eq!(asset_digest(&item.repeat(2), tag, filename), None);
    }

    #[test]
    fn macos_falls_back_to_universal_only_when_the_architecture_asset_is_missing() {
        let version = Version::new(1, 2, 16);
        let tag = "v1.2.16";
        let universal_name = "keytao-app-1.2.16-macos.dmg";
        let universal = release_asset(tag, universal_name, &"ab".repeat(32));
        for suffix in ["macos-arm64.dmg", "macos-x86_64.dmg"] {
            let filename = format!("keytao-app-{version}-{suffix}");
            let arch_asset = release_asset(tag, &filename, &"cd".repeat(32));
            assert_eq!(
                package_asset(&format!("{universal}{arch_asset}"), tag, &version, suffix),
                Some((filename.clone(), [0xcd; 32]))
            );
            assert_eq!(
                package_asset(&universal, tag, &version, suffix),
                Some((universal_name.to_owned(), [0xab; 32]))
            );
            let invalid_arch_asset = release_asset(tag, &filename, "invalid");
            assert_eq!(
                package_asset(
                    &format!("{universal}{invalid_arch_asset}"),
                    tag,
                    &version,
                    suffix
                ),
                None
            );
        }
    }

    #[test]
    fn verifies_downloaded_bytes_and_rechecks_before_opening() {
        use std::io::Write;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("installer");
        fs::write(&path, b"previous").unwrap();
        let digest = Sha256::digest(b"installer").into();
        let mut temp = tempfile::NamedTempFile::new_in(dir.path()).unwrap();
        temp.write_all(b"bad download").unwrap();
        assert!(persist_verified_package(temp, &path, digest).is_err());
        assert_eq!(fs::read(&path).unwrap(), b"previous");

        let mut temp = tempfile::NamedTempFile::new_in(dir.path()).unwrap();
        temp.write_all(b"installer").unwrap();
        persist_verified_package(temp, &path, digest).unwrap();
        assert!(verified_file(&path, digest).is_ok());
        fs::write(&path, b"tampered!").unwrap();
        assert!(verified_file(&path, digest).is_err());
    }

    #[test]
    fn prunes_all_platform_packages_but_keeps_pending_active_temps_and_foreign_paths() {
        let dir = tempfile::tempdir().unwrap();
        let installed = Version::parse("1.2.18-alpha.10").unwrap();
        let [
            older_dmg,
            current_dmg,
            older_win,
            current_deb,
            older_rpm,
            current_apk,
            pending_dmg,
            newest_dmg,
            old_exact,
            downloading,
            foreign_dmg,
            foreign_exe,
        ] = [
            "keytao-app-1.2.18-alpha.9-macos.dmg",
            "keytao-app-1.2.18-alpha.10-macos-x86_64.dmg",
            "keytao-app-1.2.16-windows-x64-setup.exe",
            "keytao-app-1.2.18-alpha.10-linux-x64.deb",
            "keytao-app-1.2.17-linux-arm64.rpm",
            "keytao-app-1.2.18-alpha.10-android-arm64-release.apk",
            "keytao-app-1.2.18-macos-arm64.dmg",
            "keytao-app-1.2.19-macos-x86_64.dmg",
            "keytao-exact-6.0.0-alpha.1-windows-x64-setup.exe",
            ".tmp123456",
            "keytao-app-personal-macos.dmg",
            "unrelated-setup.exe",
        ];
        for name in [
            older_dmg,
            current_dmg,
            older_win,
            current_deb,
            older_rpm,
            current_apk,
            pending_dmg,
            newest_dmg,
            old_exact,
            downloading,
            foreign_dmg,
            foreign_exe,
        ] {
            fs::write(dir.path().join(name), b"test").unwrap();
        }
        let protected_dir = dir.path().join("keytao-app-1.2.17-macos.dmg");
        fs::create_dir(&protected_dir).unwrap();
        fs::write(protected_dir.join("personal.userdb"), b"dictionary").unwrap();

        let now = SystemTime::now();
        assert!(!prune_cached_updates_at(
            dir.path(),
            AppRuntime::Flutter,
            AppRuntime::Flutter,
            &installed,
            None,
            now,
        ));
        for removed in [
            older_dmg,
            current_dmg,
            older_win,
            current_deb,
            older_rpm,
            current_apk,
            pending_dmg,
            old_exact,
        ] {
            assert!(!dir.path().join(removed).exists(), "{removed}");
        }
        assert!(dir.path().join(newest_dmg).is_file());

        // When a specific pending installer is verified, supersede even higher cached versions.
        let universal = "keytao-app-1.2.18-macos.dmg";
        let newer_win = "keytao-app-1.2.19-windows-x64-setup.exe";
        fs::write(dir.path().join(pending_dmg), b"verified").unwrap();
        fs::write(dir.path().join(universal), b"test").unwrap();
        fs::write(dir.path().join(newer_win), b"test").unwrap();
        assert!(!prune_cached_updates_at(
            dir.path(),
            AppRuntime::Flutter,
            AppRuntime::Flutter,
            &installed,
            Some((AppRuntime::Flutter, pending_dmg)),
            now,
        ));
        assert!(!dir.path().join(newest_dmg).exists());
        assert!(!dir.path().join(universal).exists());
        assert!(!dir.path().join(newer_win).exists());
        for retained in [pending_dmg, downloading, foreign_dmg, foreign_exe] {
            assert!(dir.path().join(retained).is_file(), "{retained}");
        }
        assert_eq!(
            fs::read(protected_dir.join("personal.userdb")).unwrap(),
            b"dictionary"
        );

        // Stale .tmp* files older than STALE_TEMP_AGE are removed, while foreign files stay.
        let future = now + STALE_TEMP_AGE + Duration::from_secs(5);
        assert!(!prune_cached_updates_at(
            dir.path(),
            AppRuntime::Flutter,
            AppRuntime::Flutter,
            &installed,
            Some((AppRuntime::Flutter, pending_dmg)),
            future,
        ));
        assert!(!dir.path().join(downloading).exists());
        for retained in [pending_dmg, foreign_dmg, foreign_exe] {
            assert!(dir.path().join(retained).is_file(), "{retained}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn ignores_symlinked_package_and_cache_directory() {
        use std::os::unix::fs::symlink;

        let dir = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let protected = outside.path().join("dictionary.userdb");
        fs::write(&protected, b"dictionary").unwrap();
        let cache = dir.path().join("app-updates");
        symlink(outside.path(), &cache).unwrap();
        assert!(verified_update_cache(dir.path()).is_err());
        fs::remove_file(&cache).unwrap();
        fs::create_dir(&cache).unwrap();
        let linked = cache.join("keytao-app-1.0.0-macos.dmg");
        symlink(&protected, &linked).unwrap();

        prune_cached_updates_at(
            &cache,
            AppRuntime::Flutter,
            AppRuntime::Flutter,
            &Version::parse("2.0.0").unwrap(),
            None,
            SystemTime::now(),
        );
        assert!(fs::symlink_metadata(&linked).unwrap().file_type().is_symlink());
        assert_eq!(fs::read(protected).unwrap(), b"dictionary");
    }

    #[test]
    fn permits_only_newer_versions_on_the_selected_channel() {
        assert!(validate_version("1.2.16-alpha.5", "1.2.16", false).is_ok());
        assert!(validate_version("1.2.16", "1.2.17-alpha.1", true).is_ok());
        assert!(validate_version("1.2.16", "1.2.17-alpha.1", false).is_err());
        assert!(validate_version("1.2.16-alpha.5", "1.2.17-alpha.1", false).is_err());
        assert!(validate_version("1.2.16", "1.2.16-alpha.5", true).is_err());
        assert!(validate_version("1.2.16", "1.2.16", true).is_err());
        assert!(validate_version("1.2.16", "../../file", true).is_err());
    }

    #[test]
    fn linux_same_base_prerelease_to_stable_uses_manual_install() {
        assert!(!linux_can_upgrade("1.2.16-alpha.5", "1.2.16"));
        assert!(linux_can_upgrade("1.2.16-alpha.5", "1.2.17"));
        assert!(linux_can_upgrade("1.2.16-alpha.5", "1.2.16-alpha.6"));
        assert!(linux_can_upgrade("1.2.16", "1.2.17"));
    }

    #[test]
    fn uninstall_required_forces_manual_uninstall_install_mode() {
        let info = AppUpdateInfo {
            current_version: "2.4.0".into(),
            latest_version: "6.0.0-alpha.1".into(),
            has_update: true,
            release_url: "https://github.com/xkinput/keytao-app/releases/tag/exact-v6.0.0-alpha.1".into(),
            install_mode: None,
            tag_name: "exact-v6.0.0-alpha.1".into(),
            runtime: "exact".into(),
            channel: "alpha".into(),
            current_runtime: "flutter".into(),
            requires_uninstall: true,
        };
        assert_eq!(install_mode(&info), "uninstall_required");
    }
}
