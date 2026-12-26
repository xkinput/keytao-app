use crate::package_store::{PackageStore, REPAIR_SOURCE_KEY};
use crate::{Core, CoreError, ReleaseInfo};
use keytao_core::{engine_choice::PackageEngine, runtime_log::AppOperation};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::{BufReader, Read, Seek},
    path::{Path, PathBuf},
};

#[path = "local_import.rs"]
mod local_import;
pub use local_import::{
    LocalImportGroup, LocalImportInspection, import_local_scheme, import_local_scheme_selected,
    inspect_local_scheme,
};
#[path = "git_import.rs"]
pub(crate) mod git_import;
pub use git_import::{GitSchemeConfig, GitSchemeMode, import_git_scheme, sync_git_scheme};
#[path = "package_logos.rs"]
pub mod package_logos;

#[derive(Serialize, Deserialize)]
pub struct PackageMeta {
    pub scheme_key: String,
    #[serde(default, skip_serializing_if = "PackageEngine::is_rime")]
    pub engine: PackageEngine,
    pub version: Option<String>,
    pub installed_at_unix: u64,
    pub source: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selection_base_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git: Option<GitSchemeConfig>,
    pub manifest: BTreeMap<String, String>,
    pub zip_sha256: String,
}

#[derive(Serialize)]
pub struct InstalledPackageInfo {
    pub scheme_key: String,
    pub engine: String,
    pub version: Option<String>,
    pub active: bool,
    pub in_use: bool,
    pub has_package_zip: bool,
    pub supports_user_words: bool,
    pub source: String,
    pub display_name: Option<String>,
    pub logo_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git: Option<GitSchemeConfig>,
}

#[derive(Serialize, Debug, PartialEq, Eq)]
pub struct SchemeUpdateInfo {
    pub scheme_key: String,
    pub installed_version: String,
    pub latest_version: String,
    pub has_update: bool,
}

pub(super) fn has_scheme_update(installed: &str, latest: &str) -> bool {
    let installed = installed.strip_prefix('v').unwrap_or(installed);
    let latest = latest.strip_prefix('v').unwrap_or(latest);
    !installed.is_empty() && !latest.is_empty() && installed != latest
}

async fn download_scheme_package_with<Fetch, FetchFuture, Download, DownloadFuture>(
    core: &Core,
    scheme_key: &str,
    user_root: &Path,
    fetch: Fetch,
    download: Download,
) -> Result<(), CoreError>
where
    Fetch: FnOnce() -> FetchFuture,
    FetchFuture: std::future::Future<Output = Result<(String, String), CoreError>>,
    Download: FnOnce(String) -> DownloadFuture,
    DownloadFuture: std::future::Future<Output = Result<String, CoreError>>,
{
    let scheme_key = crate::scheme::validate_scheme_key(scheme_key).map_err(CoreError::Other)?;
    let (version, url) = fetch().await?;
    let archive_path = download(url.clone()).await?;
    let result = (|| {
        store_cloud_archive_reader(
            core,
            scheme_key,
            Some(&version),
            "official",
            None,
            BufReader::new(fs::File::open(&archive_path)?),
            user_root,
            Some(&url),
        )?;
        core.emit(crate::CoreEvent::InstallProgress(
            crate::events::InstallProgress {
                stage: "done".into(),
                percent: 100,
                message: "下载完成！".into(),
            },
        ));
        Ok(())
    })();
    let _ = crate::package_fs::remove_file(Path::new(&archive_path));
    result
}

async fn latest_package_release(
    core: &Core,
    scheme_key: &str,
    source: &str,
) -> Result<(String, String), CoreError> {
    if scheme_key != "keytao" {
        let release = crate::scheme::fetch_scheme_release(core, scheme_key.into()).await?;
        return Ok((release.version, release.download_url));
    }
    let release = crate::scheme::fetch_latest_release(core).await?;
    keytao_package(core, &release, source).ok_or_else(|| {
        CoreError::Other("The latest scheme has no package for this platform".into())
    })
}

fn keytao_package(core: &Core, release: &ReleaseInfo, source: &str) -> Option<(String, String)> {
    let sources = if source == "github" {
        [release.github.as_ref(), release.gitee.as_ref()]
    } else {
        [release.gitee.as_ref(), release.github.as_ref()]
    };
    sources.into_iter().flatten().find_map(|source| {
        let platform_url = match core.env().platform {
            crate::Platform::Windows => &source.download_urls.windows,
            crate::Platform::MacOs => &source.download_urls.macos,
            crate::Platform::Linux => &source.download_urls.linux,
            crate::Platform::Android => &source.download_urls.android,
            crate::Platform::Ios => &source.download_urls.ios,
        };
        let url = platform_url
            .as_ref()
            .filter(|url| !url.is_empty())
            .or_else(|| source.download_url.as_ref().filter(|url| !url.is_empty()))?;
        Some((source.version.clone(), url.clone()))
    })
}

/// Downloads into the package store without installing or changing the active scheme.
pub async fn download_scheme_package(
    core: &Core,
    scheme_key: &str,
    source: &str,
    user_root: &Path,
) -> Result<(), CoreError> {
    let _operation = AppOperation::start("download_scheme_package");
    crate::package_migration::ensure_before_write(core, user_root).await?;
    if crate::scheme::is_local_scheme_key(scheme_key) {
        if let Some(recommendation) = git_import::recommended_scheme(scheme_key)
            && PackageStore::new(core).read_meta(scheme_key)?.is_none()
        {
            return recommendation.install(core, user_root).await;
        }
        sync_git_scheme(core, user_root, scheme_key).await?;
        return Ok(());
    }
    download_scheme_package_with(
        core,
        scheme_key,
        user_root,
        || latest_package_release(core, scheme_key, source),
        |url| crate::download::download_to_temp(core, url),
    )
    .await
}

async fn check_scheme_updates_with<Fetch, FetchFuture>(
    core: &Core,
    only: Option<&str>,
    mut fetch: Fetch,
) -> Result<Vec<SchemeUpdateInfo>, CoreError>
where
    Fetch: FnMut(String) -> FetchFuture,
    FetchFuture: std::future::Future<Output = Result<String, CoreError>>,
{
    let packages = core.state().installed_packages;
    if let Some(key) = only {
        crate::scheme::validate_scheme_key(key).map_err(CoreError::Other)?;
    }
    let releases = crate::scheme::BUILTIN_SCHEMES
        .iter()
        .copied()
        .filter(|key| only.is_none_or(|target| target == *key))
        .map(|key| {
            let request = fetch(key.to_owned());
            async move { (key, request.await) }
        });
    let mut updates = Vec::new();
    for (key, result) in futures_util::future::join_all(releases).await {
        match result {
            Ok(latest_version) => {
                let latest_version = latest_version.trim();
                if latest_version.is_empty() || latest_version.eq_ignore_ascii_case("unknown") {
                    continue;
                }
                let installed_version = packages
                    .get(key)
                    .and_then(|package| package.version.clone())
                    .unwrap_or_default();
                updates.push(SchemeUpdateInfo {
                    has_update: has_scheme_update(&installed_version, latest_version),
                    scheme_key: key.to_owned(),
                    installed_version,
                    latest_version: latest_version.to_owned(),
                });
            }
            Err(error) if only.is_some() => return Err(error),
            Err(error) => tracing::warn!(scheme_key = key, %error, "Scheme update check failed"),
        }
    }
    for (scheme_key, package) in packages {
        if !crate::scheme::is_local_scheme_key(&scheme_key)
            || only.is_some_and(|target| target != scheme_key)
        {
            continue;
        }
        let git = PackageStore::new(core)
            .read_meta(&scheme_key)
            .ok()
            .flatten()
            .and_then(|meta| meta.git);
        if let Some(git) = git {
            match git_import::check_git_scheme_latest_version(core, &git).await {
                Ok(Some(latest_version)) => {
                    let installed_version = package.version.unwrap_or_default();
                    if installed_version.starts_with("archive-") != latest_version.starts_with("archive-") {
                        if only.is_some() {
                            return Err(CoreError::Other("版本标记不一致，请在「配置 Git 来源」中同步一次后再检查".into()));
                        }
                        continue;
                    }
                    updates.push(SchemeUpdateInfo {
                        has_update: has_scheme_update(&installed_version, &latest_version),
                        scheme_key,
                        installed_version,
                        latest_version,
                    });
                }
                Ok(None) => {}
                Err(error) if only.is_some() => return Err(error),
                Err(error) => tracing::warn!(%scheme_key, %error, "Git scheme update check failed"),
            }
        }
    }
    updates.sort_by(|a, b| a.scheme_key.cmp(&b.scheme_key));
    Ok(updates)
}

fn preferred_download_source(core: &Core) -> String {
    core.state().scheme_sync_settings["download_source"]
        .as_str()
        .unwrap_or("gitee")
        .to_owned()
}

pub async fn check_scheme_updates(
    core: &Core,
    only: Option<&str>,
) -> Result<Vec<SchemeUpdateInfo>, CoreError> {
    check_scheme_updates_with(core, only, |scheme_key| async move {
        if scheme_key == "keytao" {
            let release = crate::scheme::fetch_latest_release_with(core, only.is_none()).await?;
            let source = preferred_download_source(core);
            Ok(keytao_package(core, &release, &source)
                .map(|(version, _)| version)
                .unwrap_or_default())
        } else {
            Ok(crate::scheme::fetch_scheme_release(core, scheme_key)
                .await?
                .version)
        }
    })
    .await
}

pub(crate) fn sha256_reader(mut reader: impl Read) -> std::io::Result<String> {
    let mut digest = Sha256::new();
    let mut buffer = [0u8; 64 * 1024];
    loop {
        let read = reader.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        digest.update(&buffer[..read]);
    }
    Ok(format!("{:x}", digest.finalize()))
}

#[cfg(test)]
pub(crate) fn stored_archive(
    core: &Core,
    scheme_key: &str,
) -> Result<(Vec<u8>, PackageMeta), CoreError> {
    let (files, meta) = PackageStore::new(core).read_files(scheme_key)?;
    Ok((archive_from_files(&files)?, meta))
}

pub(crate) fn archive_from_files(files: &[(String, Vec<u8>)]) -> Result<Vec<u8>, CoreError> {
    use std::io::Write;
    let mut archive = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    for (path, bytes) in files {
        archive
            .start_file(path, zip::write::SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Stored))
            .map_err(|error| CoreError::Other(error.to_string()))?;
        archive.write_all(bytes)?;
    }
    Ok(archive
        .finish()
        .map_err(|error| CoreError::Other(error.to_string()))?
        .into_inner())
}

/// Export only the installed source files. Runtime data belongs to the user's input session.
pub fn export_scheme_package_zip(
    core: &Core,
    key: &str,
    destination: &Path,
) -> Result<(), CoreError> {
    use std::io::Write;

    let store = PackageStore::new(core);
    let parent = destination.parent()
        .ok_or_else(|| CoreError::Other("请选择 ZIP 保存位置".into()))?;
    if !destination.extension().is_some_and(|ext| ext.eq_ignore_ascii_case("zip")) {
        return Err(CoreError::Other("请使用 .zip 扩展名".into()));
    }
    let parent = parent.canonicalize()?;
    if parent.starts_with(store.checked_root()?.canonicalize()?) {
        return Err(CoreError::Other("请选择方案存储目录以外的保存位置".into()));
    }
    let mut output = tempfile::NamedTempFile::new_in(parent)?;
    store.with_source_inventory(key, |stored, paths| {
        let mut zip = zip::ZipWriter::new(output.as_file_mut());
        let options = zip::write::SimpleFileOptions::default()
            .compression_method(zip::CompressionMethod::Deflated);
        let mut buffer = [0u8; 64 * 1024];
        for (entry, path) in stored.files.iter().zip(paths) {
            zip.start_file(&entry.path, options)
                .map_err(std::io::Error::other)?;
            let mut source = fs::File::open(&path)?.take(entry.size.saturating_add(1));
            let mut digest = Sha256::new();
            let mut size = 0;
            loop {
                let n = source.read(&mut buffer)?;
                if n == 0 {
                    break;
                }
                zip.write_all(&buffer[..n])?;
                digest.update(&buffer[..n]);
                size += n as u64;
            }
            if size != entry.size || format!("{:x}", digest.finalize()) != entry.sha256 {
                return Err(CoreError::Other(format!("方案文件校验失败：{}", entry.path)));
            }
        }
        zip.finish().map_err(std::io::Error::other)?;
        Ok(())
    })?;
    output.as_file().sync_all()?;
    output.persist(destination).map_err(|error| error.error)?;
    Ok(())
}

#[cfg(test)]
pub(crate) fn store_cloud_archive(
    core: &Core,
    scheme_key: &str,
    version: Option<&str>,
    source: &str,
    display_name: Option<&str>,
    zip_bytes: &[u8],
    user_root: &Path,
) -> Result<String, CoreError> {
    // Cloud fixtures seed stored sources without simulating an explicit import.
    REPAIR_SOURCE_KEY.sync_scope(scheme_key.to_owned(), || {
        store_cloud_archive_reader(
            core,
            scheme_key,
            version,
            source,
            display_name,
            std::io::Cursor::new(zip_bytes),
            user_root,
            None,
        )
    })
}

pub(crate) fn store_cloud_archive_reader(
    core: &Core,
    scheme_key: &str,
    version: Option<&str>,
    source: &str,
    display_name: Option<&str>,
    reader: impl Read + Seek,
    user_root: &Path,
    origin: Option<&str>,
) -> Result<String, CoreError> {
    let _operation = AppOperation::start("store_cloud_archive");
    let scheme_key = crate::scheme::validate_scheme_key(scheme_key).map_err(CoreError::Other)?;
    let store = PackageStore::new(core);
    let dir = store.checked_root()?;
    let mut archive =
        zip::ZipArchive::new(reader).map_err(|error| CoreError::Other(error.to_string()))?;
    let mut expanded = 0u64;
    if archive.len() > 10_000 {
        return Err(CoreError::Other("方案包文件过多".into()));
    }
    let paths = checked_archive_paths(
        &mut archive,
        if source == "official" {
            &dir
        } else {
            user_root
        },
    )
    .map_err(CoreError::Other)?;
    for relative in paths {
        let file = archive
            .by_name(&relative)
            .map_err(|error| CoreError::Other(error.to_string()))?;
        expanded = expanded.saturating_add(file.size());
        if expanded > 512 * 1024 * 1024 {
            return Err(CoreError::Other("方案包解压后过大（超过 512 MB 限制）".into()));
        }
    }
    let mut reader = archive.into_inner();
    reader.rewind()?;
    let digest = sha256_reader(&mut reader)?;
    reader.rewind()?;
    // Allocate under the store lock so concurrent downloads cannot claim the same key.
    let store_guard = core
        .pending_package
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let state = core.state();
    let occupied = |key: &str| {
        state.installed_packages.contains_key(key)
            || store.package_path(key).exists()
            || store.metadata_path(key).exists()
    };
    let mut key = scheme_key.to_owned();
    let existing = store
        .read_metadata_bytes(scheme_key)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<PackageMeta>(&bytes).ok())
        .filter(|meta| meta.zip_sha256.eq_ignore_ascii_case(&digest));
    let preserve_cloud_id = existing.is_some();
    if crate::scheme::is_local_scheme_key(scheme_key) && occupied(scheme_key) {
        if existing.is_none() {
            let mut number = 2u64;
            while occupied(&key) {
                let suffix = format!("-{number}");
                let base = &scheme_key[..scheme_key.len().min(106 - suffix.len())];
                key = format!("{base}{suffix}");
                number += 1;
            }
        }
    }
    let scheme_key = key.as_str();
    let meta = PackageMeta {
        scheme_key: scheme_key.into(),
        engine: PackageEngine::Rime,
        version: version.map(str::to_owned),
        installed_at_unix: std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs(),
        source: if scheme_key == "keytao"
            && ((source == "official" && origin.is_some())
                || (source == "cloud" && existing.as_ref().is_some_and(|meta| meta.source == "official")))
        {
            // A cloud copy retains official provenance only for the exact verified archive.
            "official"
        } else if source == "official" {
            existing
                .as_ref()
                .map_or(source, |meta| meta.source.as_str())
        } else if crate::scheme::is_local_scheme_key(scheme_key) {
            "local"
        } else {
            source
        }
        .into(),
        display_name: if source == "official" {
            existing.as_ref().and_then(|meta| meta.display_name.clone())
        } else if crate::scheme::is_local_scheme_key(scheme_key) {
            existing
                .as_ref()
                .and_then(|meta| meta.display_name.clone())
                .or_else(|| display_name.map(str::to_owned))
        } else {
            // Built-in names and variants resolve through the UI catalogue.
            None
        },
        selection_base_version: None,
        git: existing.and_then(|meta| meta.git),
        manifest: BTreeMap::new(),
        zip_sha256: digest,
    };
    fs::create_dir_all(&dir)?;
    store.write_downloaded_archive(reader, &meta, origin)?;
    core.update_state(|state| {
        state.installed_packages.insert(
            scheme_key.into(),
            crate::state::InstalledPackage {
                version: version.map(str::to_owned),
            },
        );
        if source == "official" && !preserve_cloud_id {
            state.scheme_cloud_ids.remove(scheme_key);
        }
    })?;
    drop(store_guard);
    crate::user_words::remember_reconciliation(core, scheme_key, user_root, false);
    Ok(key)
}

pub(crate) fn excluded_from_manifest(relative: &str) -> bool {
    matches!(
        relative.rsplit('/').next().unwrap_or(relative),
        "default.custom.yaml" | "default-custom.yaml"
    ) || relative == "rime.lua"
        || crate::package_activation::user_file(relative)
}

pub fn list_installed_packages(core: &Core) -> Result<Vec<InstalledPackageInfo>, CoreError> {
    crate::addon_store::migrate_snow_package(core)?;
    package_logos::prune_package_logo_cache(core);
    PackageStore::new(core).list_installed_packages()
}

pub async fn remove_scheme_package(
    core: &Core,
    scheme_key: &str,
    host: &impl crate::scheme_host::SchemeHost,
) -> Result<Vec<String>, CoreError> {
    let scheme_key = crate::scheme::validate_scheme_key(scheme_key).map_err(CoreError::Other)?;
    let root = host.user_root().map_err(CoreError::Other)?;
    crate::package_migration::ensure_before_write(core, &root).await?;
    let store = PackageStore::new(core);
    store.checked_root()?;
    let mut clear_active = false;
    if keytao_core::RuntimeDirs::active_package_key(&root).as_deref() == Some(scheme_key) {
        let mut installed: BTreeSet<_> = core.state().installed_packages.into_keys().collect();
        installed.extend(
            crate::runtime_materialize::installed_addons(&store)?
                .into_iter()
                .map(str::to_owned),
        );
        installed.remove(scheme_key);
        if crate::libjd::input_engine(&root) == PackageEngine::LibjdEngine {
            installed.retain(|key| crate::libjd::imported_package_ready(core, key));
        }
        clear_active = true;
        for replacement in installed {
            match host.switch_package(&replacement).await {
                Ok(()) => {
                    clear_active = false;
                    break;
                }
                Err(error) => {
                    if !crate::scheme::is_local_scheme_key(scheme_key)
                        || !store.read_meta(scheme_key)?.is_some_and(|meta| meta.git.is_some())
                    {
                        return Err(CoreError::Other(error));
                    }
                    tracing::warn!(
                        %scheme_key, %replacement, %error,
                        "Failed to switch to a replacement while uninstalling a Git scheme"
                    );
                }
            }
        }
    }
    with_uninstall_lock(&root, scheme_key, clear_active, || {
        let namespace = if scheme_key.starts_with("local-") { "local" } else { "cloud" };
        let projected = safe_path(&root, &format!("scheme-packages/{namespace}/{scheme_key}"))?;
        let owner = safe_path(&projected, ".keytao-source-projection")?;
        let source_backup = match fs::read(&owner) {
            Ok(bytes) if bytes == b"1\n" => {
                let backup = tempfile::tempdir_in(root.join("runtime"))
                    .map_err(|error| error.to_string())?;
                crate::package_fs::rename(&projected, &backup.path().join("source"))
                    .map_err(|error| error.to_string())?;
                Some(backup)
            }
            Ok(_) => None,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
            Err(error) => return Err(error.to_string()),
        };
        let removed = uninstall_runtime(core, &root, scheme_key, || {
            store.remove(scheme_key).map_err(|error| error.to_string())
        });
        if let Err(error) = removed {
            if let Some(backup) = source_backup
                && let Err(restore) = crate::package_fs::rename(&backup.path().join("source"), &projected)
            {
                return Err(format!(
                    "{error}; restore projected sources: {restore}; backup: {}",
                    backup.keep().display()
                ));
            }
            return Err(error);
        }
        Ok(())
    })
    .map_err(CoreError::Other)?;
    #[cfg(target_os = "windows")]
    crate::windows_public_schemas::remove_isolated_package_cache(scheme_key);
    #[cfg(any(target_os = "android", target_os = "ios"))]
    crate::runtime_materialize::isolated_packages(core, &root)?;
    Ok(Vec::new())
}

pub(crate) fn unique_migration_dir(root: &Path, prefix: &str) -> Result<PathBuf, String> {
    let ts = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    let base = safe_path(root, "migrations")?;
    fs::create_dir_all(&base)
        .map_err(|error| crate::package_fs::context("创建备份目录", &base, error).to_string())?;
    for attempt in 0u32..100 {
        let suffix = if attempt == 0 {
            format!("{prefix}-{ts}")
        } else {
            format!("{prefix}-{ts}-{attempt}")
        };
        let candidate = safe_path(&base, &suffix)?;
        match fs::create_dir(&candidate) {
            Ok(()) => return Ok(candidate),
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => {
                return Err(crate::package_fs::context("创建备份目录", &candidate, error).to_string());
            }
        }
    }
    Err(format!("无法在 {} 创建 {prefix} 备份目录", base.display()))
}

fn strip_ephemeral_runtime_artifacts(dir: &Path, preserve_user_manifest: bool) {
    #[derive(serde::Deserialize)]
    struct RuntimeManifest {
        #[serde(default)]
        owned: BTreeMap<String, String>,
        #[serde(default)]
        generated: BTreeMap<String, String>,
        #[serde(default)]
        user_owned: BTreeMap<String, String>,
    }

    let mut keep_manifest = false;
    let sync_dir = crate::runtime_materialize::legacy_sync_dir(dir).unwrap_or_else(|_| dir.join("sync"));
    if let Ok(manifest_path) = safe_path(dir, keytao_core::RuntimeDirs::MANIFEST_FILE)
        && let Ok(bytes) = fs::read(manifest_path)
        && let Ok(manifest) = serde_json::from_slice::<RuntimeManifest>(&bytes)
    {
        keep_manifest = preserve_user_manifest && !manifest.user_owned.is_empty();
        for (relative, expected) in manifest.owned.into_iter().chain(manifest.generated) {
            if manifest.user_owned.contains_key(&relative)
                || dir.join(&relative).starts_with(&sync_dir)
                || Path::new(&relative)
                    .iter()
                    .next()
                    .is_some_and(|name| name.eq_ignore_ascii_case("sync"))
            {
                continue;
            }
            if let Ok(path) = safe_path(dir, &relative)
                && fs::symlink_metadata(&path).is_ok_and(|meta| meta.is_file())
                && let Ok(file) = fs::File::open(&path)
                && sha256_reader(file).is_ok_and(|actual| actual == expected)
            {
                let _ = crate::package_fs::remove_file(&path);
            }
        }
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if name.eq_ignore_ascii_case("sync") || sync_dir.starts_with(entry.path()) {
            continue;
        }
        let name_str = name.to_string_lossy();
        let path = entry.path();
        if name_str == "build" || name_str == "previous-build"
            || name_str.starts_with(".keytao-build-")
            || name_str == ".keytao-materialize.lock"
            || name_str == keytao_core::RuntimeDirs::UNINSTALL_PENDING
            || name_str == crate::rime_sync::INSTALLATION_LOCK
            || (name_str == keytao_core::RuntimeDirs::MANIFEST_FILE && !keep_manifest)
            || name_str == ".keytao-runtime.pending.json"
            || name_str == ".keytao-runtime-manifest.json"
            || name_str == ".keytao-runtime-pending.json"
            || name_str.starts_with(".keytao-inputs-")
            || name_str.starts_with(".keytao-staged-inputs-")
            || name_str.starts_with(".keytao-materialize-")
        {
            if path.is_dir() {
                let _ = crate::package_fs::remove_dir_all(&path);
            } else {
                let _ = crate::package_fs::remove_file(&path);
            }
        } else if fs::symlink_metadata(&path).is_ok_and(|m| m.is_dir() && !crate::package_fs::is_link(&m))
            && !dir_has_any_file(&path)
        {
            let _ = crate::package_fs::remove_dir_all(&path);
        }
    }
}

fn dir_has_any_file(dir: &Path) -> bool {
    let entries = match fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(error) => return error.kind() != std::io::ErrorKind::NotFound,
    };
    for entry in entries {
        let Ok(entry) = entry else {
            return true;
        };
        let path = entry.path();
        let Ok(metadata) = fs::symlink_metadata(&path) else { return true };
        if entry.file_name().eq_ignore_ascii_case("sync") || !metadata.is_dir()
            || crate::package_fs::is_link(&metadata)
        {
            return true;
        }
        if dir_has_any_file(&path) {
            return true;
        }
    }
    false
}

type BackupSource = (PathBuf, PathBuf);

fn runtime_entries_without_sync(runtime: &Path) -> Result<Vec<fs::DirEntry>, String> {
    let entries = match fs::read_dir(runtime) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error.to_string()),
    };
    entries
        .filter(|entry| {
            entry
                .as_ref()
                .map_or(true, |entry| !entry.file_name().eq_ignore_ascii_case("sync"))
        })
        .collect::<Result<_, _>>()
        .map_err(|error| error.to_string())
}

fn runtime_backup_sources(runtime: &Path, relative: &str) -> Result<Vec<BackupSource>, String> {
    Ok(runtime_entries_without_sync(runtime)?
        .into_iter()
        .map(|entry| (entry.path(), Path::new(relative).join(entry.file_name())))
        .collect())
}

fn prune_runtime_dir(runtime: &Path) -> Result<(), String> {
    crate::package_fs::clear_readonly(runtime).map_err(|error| error.to_string())?;
    match fs::remove_dir(runtime) {
        Ok(()) => Ok(()),
        Err(error)
            if matches!(
                error.kind(),
                std::io::ErrorKind::NotFound | std::io::ErrorKind::DirectoryNotEmpty
            ) =>
        {
            Ok(())
        }
        Err(error) => Err(error.to_string()),
    }
}

fn mobile_picker_source(origin: &str) -> bool {
    let Some(id) = Path::new(origin)
        .parent()
        .and_then(Path::file_name)
        .and_then(|name| name.to_str())
        .and_then(|name| name.strip_prefix("local-scheme-"))
    else {
        return false;
    };
    id.len() == 36 && id.bytes().enumerate().all(|(index, byte)| match index {
        8 | 13 | 18 | 23 => byte == b'-',
        _ => byte.is_ascii_hexdigit(),
    })
}

fn uninstall_backup_path(core: &Core, base: &Path, key: &str) -> Result<PathBuf, String> {
    if !crate::scheme::is_local_scheme_key(key) {
        return Ok(base.to_owned());
    }
    // Local keys are allocated from the folder name and can be reused by an unrelated import.
    let bytes = PackageStore::new(core).read_metadata_bytes(key).map_err(|e| e.to_string())?;
    let stored: crate::package_store::StoredPackage =
        serde_json::from_slice(&bytes).map_err(|e| e.to_string())?;
    let mobile = matches!(core.env().platform, crate::Platform::Android | crate::Platform::Ios);
    // Native pickers copy the selected directory or ZIP below a fresh local-scheme-<UUID>.
    // The imported archive uses sorted paths and fixed timestamps on both platforms.
    let source = stored.origin.as_deref().filter(|origin| !mobile || !mobile_picker_source(origin));
    let origin = stored.meta.git.as_ref().map(|git| git.repo_url.as_str())
        .or(source).unwrap_or(&stored.meta.zip_sha256);
    let digest = sha256_reader(origin.as_bytes()).map_err(|e| e.to_string())?;
    safe_path(base, &digest)
}

fn restore_runtime_backup(root: &Path, key: &str, backup: &Path, runtime: &Path) -> Result<(), String> {
    if !backup.try_exists().map_err(|e| e.to_string())? {
        return Ok(());
    }
    // A crash after moving a deferred archive can leave its marker inside the backup.
    let marker = safe_path(backup, keytao_core::RuntimeDirs::UNINSTALL_PENDING)?;
    match crate::package_fs::remove_file(&marker) {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error.to_string()),
    }
    fs::create_dir_all(runtime.parent().unwrap()).map_err(|e| e.to_string())?;
    if !runtime.try_exists().map_err(|e| e.to_string())? {
        return crate::package_fs::rename(backup, runtime).map_err(|e| e.to_string());
    }
    // Installation may have already created files. Keep live entries, including entire
    // LevelDB directories, intact and retain any conflicting older copy as a recovery backup.
    for entry in fs::read_dir(backup).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        let target = runtime.join(entry.file_name());
        match fs::symlink_metadata(&target) {
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                crate::package_fs::rename(&entry.path(), &target).map_err(|e| e.to_string())?;
            }
            Err(e) => return Err(e.to_string()),
        }
    }
    if fs::read_dir(backup).map_err(|e| e.to_string())?.next().is_some() {
        let recovery = unique_migration_dir(root, &format!("removed-{key}"))?;
        crate::package_fs::rename(backup, &recovery.join("conflicts")).map_err(|e| e.to_string())?;
    } else {
        fs::remove_dir(backup).map_err(|e| e.to_string())?;
    }
    Ok(())
}

pub(crate) fn pending_uninstall_backup(root: &Path, key: &str) -> Result<Option<PathBuf>, String> {
    let marker = safe_path(
        root,
        &format!("runtime/{key}/{}", keytao_core::RuntimeDirs::UNINSTALL_PENDING),
    )?;
    match fs::symlink_metadata(&marker) {
        Ok(metadata) if metadata.is_file() && !crate::package_fs::is_link(&metadata) => {}
        Ok(_) => return Err("待归档的方案来源标记无效".into()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.to_string()),
    }
    let mut origin = String::new();
    fs::File::open(&marker)
        .and_then(|file| file.take(65).read_to_string(&mut origin))
        .map_err(|error| error.to_string())?;
    let base = safe_path(root, &format!("migrations/uninstalled/{key}"))?;
    if crate::scheme::is_local_scheme_key(key) {
        if origin.len() != 64 || !origin.bytes().all(|byte| byte.is_ascii_hexdigit()) {
            return Err("待归档的方案来源标记无效".into());
        }
        Ok(Some(safe_path(&base, &origin)?))
    } else if origin.is_empty() {
        Ok(Some(base))
    } else {
        Err("待归档的方案来源标记无效".into())
    }
}

pub(crate) fn reclaim_pending_uninstall(root: &Path, key: &str, runtime: &Path) -> Result<bool, String> {
    let Some(backup) = pending_uninstall_backup(root, key)? else {
        return Ok(false);
    };
    if backup.try_exists().map_err(|error| error.to_string())? {
        return Err(format!("方案备份已存在：{}", backup.display()));
    }
    fs::create_dir_all(backup.parent().unwrap()).map_err(|error| error.to_string())?;
    let lease = crate::runtime_materialize::lock_runtime(runtime, false).map_err(|error| error.to_string())?;
    drop(lease);
    crate::package_fs::rename(runtime, &backup).map_err(|error| error.to_string())?;
    finish_runtime_archive(&backup);
    Ok(true)
}

pub(crate) fn restore_uninstalled_runtime(core: &Core, root: &Path, key: &str) -> Result<(), String> {
    let base = safe_path(root, &format!("migrations/uninstalled/{key}"))?;
    let pending = pending_uninstall_backup(root, key)?;
    if pending.is_none() && !base.try_exists().map_err(|e| e.to_string())? {
        return Ok(());
    }
    let backup = uninstall_backup_path(core, &base, key)?;
    let runtime = safe_path(root, &format!("runtime/{key}"))?;
    if let Some(previous) = pending {
        if previous == backup {
            // Reinstalling the same sources can reuse their learning in place.
            let marker = safe_path(&runtime, keytao_core::RuntimeDirs::UNINSTALL_PENDING)?;
            crate::package_fs::remove_file(&marker).map_err(|error| error.to_string())?;
        } else {
            reclaim_pending_uninstall(root, key, &runtime)?;
        }
    }
    restore_runtime_backup(root, key, &backup, &runtime)
}

pub(crate) fn uninstall_runtime(
    core: &Core, root: &Path, key: &str, remove_sources: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    uninstall_runtime_with(core, root, key, remove_sources, cfg!(windows), |from, to| {
        let result = crate::package_fs::rename(from, to);
        #[cfg(target_os = "windows")]
        if result.as_ref().err().is_some_and(crate::package_fs::windows_access_error)
            && crate::windows_public_schemas::is_default_user_root(root)
        {
            match crate::ime_status::windows::with_released_runtime(|| {
                crate::package_fs::rename(from, to)
            }) {
                Ok(()) => return Ok(()),
                Err(error) => tracing::warn!(%error, "Could not release the runtime for uninstall"),
            }
        }
        result
    })
}

fn uninstall_runtime_with(
    core: &Core,
    root: &Path,
    key: &str,
    remove_sources: impl FnOnce() -> Result<(), String>,
    defer_locked_runtime: bool,
    archive_runtime: impl FnOnce(&Path, &Path) -> std::io::Result<()>,
) -> Result<(), String> {
    let runtime = safe_path(root, &format!("runtime/{key}"))?;
    let remove = || crate::libjd::without_package_engine(root, key, remove_sources);
    if !runtime.try_exists().map_err(|e| e.to_string())? {
        return remove();
    }
    let base = safe_path(root, &format!("migrations/uninstalled/{key}"))?;
    let backup = uninstall_backup_path(core, &base, key)?;
    let pending = pending_uninstall_backup(root, key)?;
    if pending.as_ref().is_some_and(|origin| origin != &backup) {
        return remove();
    }
    crate::package_fs::clear_readonly(&runtime).map_err(|e| e.to_string())?;
    let lease = crate::runtime_materialize::lock_runtime(&runtime, false).map_err(|e| e.to_string())?;
    restore_runtime_backup(root, key, &backup, &runtime)?;
    fs::create_dir_all(backup.parent().unwrap()).map_err(|e| e.to_string())?;
    // Windows cannot move a directory with open files. The uninstall locks still serialize this move.
    drop(lease);
    if let Err(error) = archive_runtime(&runtime, &backup) {
        if !defer_locked_runtime || !crate::package_fs::windows_access_error(&error) {
            return Err(error.to_string());
        }
        let marker = safe_path(&runtime, keytao_core::RuntimeDirs::UNINSTALL_PENDING)?;
        if pending.is_none() {
            let origin = backup.strip_prefix(&base).unwrap().to_str().unwrap();
            crate::scheme_files::write_file_atomic(&marker, origin.as_bytes())
                .map_err(|marker_error| format!("{error}；记录待归档目录失败：{marker_error}"))?;
        }
        if let Err(error) = remove() {
            if pending.is_none() {
                crate::package_fs::remove_file(&marker)
                    .map_err(|rollback| format!("{error}；恢复运行目录状态失败：{rollback}"))?;
            }
            return Err(error);
        }
        tracing::info!(%key, %error, "Scheme removed; runtime archive deferred until it is released");
        return Ok(());
    }
    if let Err(error) = remove() {
        crate::package_fs::rename(&backup, &runtime).map_err(|restore| {
            format!("{error}; restore runtime: {restore}; backup: {}", backup.display())
        })?;
        return Err(error);
    }
    finish_runtime_archive(&backup);
    Ok(())
}

fn finish_runtime_archive(backup: &Path) {
    strip_ephemeral_runtime_artifacts(backup, true);
    if !dir_has_any_file(backup) {
        let _ = crate::package_fs::remove_dir_all(backup);
    }
}

type ActiveManifestBackup = (PathBuf, Option<Vec<u8>>);

fn clear_active_package_unlocked(
    root: &Path,
    keys: &[&str],
) -> Result<Option<ActiveManifestBackup>, String> {
    use keytao_core::RuntimeDirs;
    let Some(current) = RuntimeDirs::active_package_key(root) else {
        return Ok(None);
    };
    if !keys.contains(&current.as_str()) {
        return Ok(None);
    }
    let path = safe_path(root, "scheme-packages/active-manifest.json")?;
    let previous = match fs::read(&path) {
        Ok(bytes) => Some(bytes),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => return Err(error.to_string()),
    };
    let mut manifest: serde_json::Map<String, serde_json::Value> = previous
        .as_deref()
        .map(serde_json::from_slice)
        .transpose()
        .map_err(|error| error.to_string())?
        .unwrap_or_default();
    manifest.insert("active_package".into(), serde_json::Value::Null);
    if RuntimeDirs::migration_complete(root) {
        manifest.insert("runtime_migration_version".into(), 1.into());
    }
    fs::create_dir_all(path.parent().unwrap()).map_err(|error| error.to_string())?;
    let bytes = serde_json::to_vec(&manifest).map_err(|error| error.to_string())?;
    crate::scheme_files::write_file_atomic(&path, &bytes).map_err(|error| error.to_string())?;
    Ok(Some((path, previous)))
}

struct RepairMove {
    source: PathBuf,
    saved: PathBuf,
    parking: Option<tempfile::TempDir>,
}

fn rename_repair_path(from: &Path, to: &Path) -> std::io::Result<()> {
    crate::package_fs::retry_windows(|| fs::rename(from, to)).map_err(|error| {
        crate::package_fs::context(&format!("重命名 {} →", from.display()), to, error)
    })
}

impl RepairMove {
    fn restore(self) -> std::io::Result<()> {
        let result = rename_repair_path(&self.saved, &self.source);
        if result.is_err()
            && let Some(parking) = self.parking
        {
            let _ = parking.keep();
        }
        result
    }
}

fn restore_backup_moves(moves: Vec<RepairMove>) -> Vec<String> {
    moves
        .into_iter()
        .rev()
        .filter_map(|moved| moved.restore().err().map(|error| error.to_string()))
        .collect()
}

fn backup_repair_path(
    source: PathBuf,
    target: &Path,
    rename: impl FnOnce(&Path, &Path) -> std::io::Result<()>,
) -> Result<RepairMove, CoreError> {
    fs::create_dir_all(target.parent().unwrap())?;
    match rename(&source, target) {
        Ok(()) => Ok(RepairMove {
            source,
            saved: target.to_owned(),
            parking: None,
        }),
        Err(error) if error.kind() == std::io::ErrorKind::CrossesDevices => {
            // Keep the intact original on its filesystem until the repair commits.
            let parking = tempfile::tempdir_in(source.parent().unwrap())?;
            let saved = parking.path().join("original");
            crate::package_migration::copy_repair_backup(&source, target)?;
            rename_repair_path(&source, &saved)?;
            Ok(RepairMove {
                source,
                saved,
                parking: Some(parking),
            })
        }
        Err(error) => Err(error.into()),
    }
}

fn prune_stale_repair_stages(cache: &Path) {
    const MAX_AGE: std::time::Duration = std::time::Duration::from_secs(5 * 60);
    let Ok(entries) = fs::read_dir(cache) else {
        return;
    };
    for entry in entries.flatten() {
        if !entry.file_name().to_string_lossy().starts_with(".repair-")
            || !entry.file_type().is_ok_and(|kind| kind.is_dir())
            || !entry
                .metadata()
                .and_then(|meta| meta.modified())
                .ok()
                .and_then(|modified| modified.elapsed().ok())
                .is_some_and(|age| age > MAX_AGE)
        {
            continue;
        }
        let path = entry.path();
        let lease_path = path.join("lease");
        let lease = match fs::symlink_metadata(&lease_path) {
            Ok(meta) if meta.is_file() => match fs::File::options().write(true).open(lease_path) {
                Ok(lease) if keytao_core::lock_file(&lease, false).is_ok() => Some(lease),
                _ => continue,
            },
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
            _ => continue,
        };
        drop(lease);
        let _ = crate::package_fs::remove_dir_all(&path);
    }
}

pub async fn repair_package_for_redeploy(
    core: &Core,
    root: &Path,
    package_key: &str,
) -> Result<Option<String>, CoreError> {
    repair_package_with_mode(core, root, package_key, RepairMode::BackUpRuntime).await
}

pub(crate) async fn repair_package_source_for_redeploy(
    core: &Core,
    root: &Path,
    package_key: &str,
) -> Result<(), CoreError> {
    repair_package_with_mode(core, root, package_key, RepairMode::SourceOnly)
        .await
        .map(|_| ())
}

#[derive(Clone, Copy)]
pub(crate) enum RepairMode {
    SourceOnly,
    BackUpRuntime,
}

async fn repair_package_with_mode(
    core: &Core,
    root: &Path,
    package_key: &str,
    mode: RepairMode,
) -> Result<Option<String>, CoreError> {
    let wanxiang_variant = (package_key == crate::wanxiang::SCHEMA_ID)
        .then(|| {
            crate::wanxiang::wanxiang_status(core, root)
                .ok()
                .map(|status| status.variant)
                .filter(|variant| !variant.is_empty())
        })
        .flatten();
    repair_package_for_redeploy_with(
        core,
        root,
        package_key,
        mode,
        async move |core, root, key| {
            if crate::scheme::is_local_scheme_key(&key) {
                sync_git_scheme(core, root, &key).await?;
                return Ok(());
            }
            if crate::addon_store::IDS.contains(&key.as_str())
                && key != crate::rime_snow::SCHEMA_ID
            {
                let res = match key.as_str() {
                    crate::rime_ice::SCHEMA_ID => {
                        crate::rime_ice::reinstall_store_only(core, root).await
                    }
                    crate::wanxiang::SCHEMA_ID => {
                        crate::wanxiang::reinstall_store_only(core, root, wanxiang_variant.as_deref())
                            .await
                    }
                    crate::rime_mint::SCHEMA_ID => {
                        crate::rime_mint::reinstall_store_only(core, root).await
                    }
                    crate::rime_frost::SCHEMA_ID => {
                        crate::rime_frost::reinstall_store_only(core, root).await
                    }
                    crate::rime_lssp::SCHEMA_ID => {
                        crate::rime_lssp::reinstall_store_only(core, root).await
                    }
                    _ => Err(format!("不支持自动重下附加方案：{key}")),
                };
                return res.map_err(CoreError::Other);
            }
            let source = preferred_download_source(core);
            match download_scheme_package(core, &key, &source, root).await {
                Ok(()) => Ok(()),
                Err(first_err) if key == "keytao" => {
                    let fallback = if source == "github" { "gitee" } else { "github" };
                    download_scheme_package(core, &key, fallback, root)
                        .await
                        .map_err(|_| first_err)
                }
                Err(err) => Err(err),
            }
        },
    )
    .await
}

pub(crate) async fn repair_package_for_redeploy_with(
    core: &Core,
    root: &Path,
    package_key: &str,
    mode: RepairMode,
    download_fresh: impl AsyncFnOnce(&Core, &Path, String) -> Result<(), CoreError>,
) -> Result<Option<String>, CoreError> {
    let _operation = AppOperation::start("repair_scheme_package");
    let key = package_key.strip_prefix("builtin/").unwrap_or(package_key);
    validate_relative(key).map_err(CoreError::Other)?;
    crate::deploy::ensure_not_using_libjd(core, root)?;
    let is_local = crate::scheme::is_local_scheme_key(key);
    if is_local || matches!(mode, RepairMode::SourceOnly) {
        crate::package_migration::ensure_before_write(core, root).await?;
    }
    let store = PackageStore::new(core);

    if is_local {
        let meta = store.read_meta(key)?.ok_or_else(|| {
            CoreError::Other(format!("用户方案 {key} 缺少导入包，请重新导入"))
        })?;
        if meta.git.is_some() {
            repair_git_source(core, key, download_fresh).await?;
        } else {
            store.read_files(key).map_err(|error| {
                CoreError::Other(format!("用户方案 {key} 无法读取导入包，请重新导入：{error}"))
            })?;
        }
        return Ok(None);
    }

    let is_addon =
        crate::addon_store::IDS.contains(&key) && key != crate::rime_snow::SCHEMA_ID;
    let is_cloud_scheme = crate::scheme::validate_scheme_key(key).is_ok();
    if !is_addon && !is_cloud_scheme {
        return Err(CoreError::Other(format!("不支持自动修复方案包：{key}")));
    }
    if matches!(mode, RepairMode::SourceOnly) {
        REPAIR_SOURCE_KEY
            .scope(key.to_owned(), download_fresh(core, root, key.to_owned()))
            .await?;
        return Ok(None);
    }

    // Legacy layout migration has its own backups and must precede the repair transaction.
    crate::package_migration::ensure_before_write(core, root).await?;

    // A downloader can fail after publishing, so keep its store and state isolated.
    let cache = safe_path(root, "cache").map_err(CoreError::Other)?;
    fs::create_dir_all(&cache)?;
    prune_stale_repair_stages(&cache);
    let stage = tempfile::Builder::new().prefix(".repair-").tempdir_in(cache)?;
    let stage_lease = fs::File::create(stage.path().join("lease"))?;
    keytao_core::lock_file(&stage_lease, false)?;
    let mut env = core.env().clone();
    env.data_dir = stage.path().join("data");
    env.cache_dir = stage.path().join("cache");
    let staged_core =
        Core::new_with_download_cancel(
            env,
            core.sink.clone(),
            core.runtime(),
            core.download_cancel.clone(),
        )?;
    let staged_root = stage.path().join("user");
    fs::create_dir(&staged_root)?;
    REPAIR_SOURCE_KEY
        .scope(
            key.to_owned(),
            download_fresh(&staged_core, &staged_root, key.to_owned()),
        )
        .await?;

    let backup_root = keytao_core::isolated_deploy::with_isolated_package_lock(root, || {
        let _store_guard = core
            .pending_package
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let staged_store = PackageStore::new(&staged_core);
        let (fresh, destination, namespace) = if is_addon {
            (
                staged_store.checked_addon_path(key),
                store.checked_addon_path(key),
                "addon-store",
            )
        } else {
            (
                staged_store.checked_package_path(key),
                store.checked_package_path(key),
                "package-store",
            )
        };
        let fresh = fresh.map_err(|error| error.to_string())?;
        let destination = destination.map_err(|error| error.to_string())?;
        let installed = staged_core.state().installed_packages.remove(key);
        if !fresh.is_dir() || (!is_addon && installed.is_none()) {
            return Err(format!("重新下载后缺少方案包：{key}"));
        }
        let parent = destination.parent().unwrap();
        fs::create_dir_all(parent).map_err(|error| error.to_string())?;
        let promotion = tempfile::tempdir_in(parent).map_err(|error| error.to_string())?;
        let prepared = promotion.path().join("package");
        // The user root and the package store may be on separate filesystems.
        crate::package_migration::move_path(&fresh, &prepared).map_err(|error| error.to_string())?;

        // Take care of store paths first because they can be on a different filesystem.
        let mut sources = vec![(destination.clone(), PathBuf::from(format!("{namespace}/{key}")))];
        if key == crate::rime_snow::SCHEMA_ID {
            let addon_dir = store
                .checked_addon_path(key)
                .map_err(|error| error.to_string())?;
            sources.push((addon_dir, PathBuf::from(format!("addon-store/{key}"))));
        }
        let runtime = format!("runtime/{key}");
        let mut runtimes = vec![(safe_path(root, &runtime)?, runtime)];
        if package_key == "builtin/keytao" {
            let builtin_runtime = "runtime/builtin/keytao";
            runtimes.push((safe_path(root, builtin_runtime)?, builtin_runtime.into()));
        }
        for (path, relative) in &runtimes {
            let entries = runtime_backup_sources(path, relative)?;
            if !entries.is_empty() {
                crate::package_fs::clear_readonly(path).map_err(|error| error.to_string())?;
                sources.extend(entries);
            }
        }
        let proj_ns = if is_addon { "addons" } else { "cloud" };
        let projected = safe_path(root, &format!("scheme-packages/{proj_ns}/{key}"))?;
        sources.push((projected, PathBuf::from(format!("projected/{key}"))));

        let mut backup_root = None;
        let mut moves = Vec::new();
        let mut published = false;
        let mut active_manifest = None;
        let result = (|| -> Result<(), String> {
            for (source, relative) in sources {
                match fs::symlink_metadata(&source) {
                    Ok(_) => {}
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
                    Err(error) => {
                        return Err(crate::package_fs::context("读取文件属性", &source, error)
                            .to_string());
                    }
                }
                let backup = match &backup_root {
                    Some(path) => path,
                    None => backup_root.insert(unique_migration_dir(root, &format!("repair-{key}"))?),
                };
                let target = backup.join(relative);
                let moved = backup_repair_path(source.clone(), &target, rename_repair_path)
                    .map_err(|error| {
                        format!("备份 {} → {} 失败：{error}", source.display(), target.display())
                    })?;
                moves.push(moved);
            }
            crate::package_store::publish_directory(&destination, &prepared, |from, to| {
                crate::package_fs::rename(from, to)?;
                published = true;
                Ok(())
            })
            .map_err(|error| error.to_string())?;

            active_manifest = clear_active_package_unlocked(root, &[key, package_key])
                .map_err(|error| format!("清除活动方案清单失败：{error}"))?;
            if let Some(installed) = installed {
                core.update_state(|state| {
                    state.installed_packages.insert(key.into(), installed);
                    state.scheme_cloud_ids.remove(key);
                    if state.active_scheme.as_deref() == Some(key) {
                        state.active_scheme = None;
                    }
                })
                .map_err(|error| format!("保存修复后的应用状态失败：{error}"))?;
            }
            Ok(())
        })();

        if let Err(error) = result {
            let mut rollback_errors = Vec::new();
            if let Some((path, previous)) = active_manifest {
                let restored = match previous {
                    Some(bytes) => crate::scheme_files::write_file_atomic(&path, &bytes),
                    None => crate::package_fs::remove_file(&path),
                };
                if let Err(error) = restored {
                    rollback_errors.push(error.to_string());
                }
            }
            if published {
                let restored = destination.try_exists().and_then(|exists| {
                    if exists {
                        crate::package_fs::rename(&destination, &prepared)
                    } else {
                        Ok(())
                    }
                });
                if let Err(error) = restored {
                    rollback_errors.push(error.to_string());
                }
            }
            rollback_errors.extend(restore_backup_moves(moves));
            if rollback_errors.is_empty() {
                if let Some(path) = &backup_root
                    && let Err(cleanup) = crate::package_fs::remove_dir_all(path)
                {
                    return Err(format!("{error}；已恢复原有方案和运行数据；{cleanup}"));
                }
                return Err(format!("{error}；已恢复原有方案和运行数据"));
            }
            return Err(format!(
                "{error}；修复回滚失败：{}",
                rollback_errors.join("；")
            ));
        }

        for (runtime, relative) in runtimes {
            if let Some(path) = &backup_root {
                strip_ephemeral_runtime_artifacts(&path.join(relative), false);
            }
            let _ = prune_runtime_dir(&runtime);
        }
        Ok(backup_root)
    })
    .map_err(CoreError::Other)?;

    #[cfg(target_os = "windows")]
    crate::windows_public_schemas::remove_isolated_package_cache(key);

    if !is_addon {
        crate::user_words::remember_reconciliation(core, key, root, false);
    }
    Ok(backup_root.and_then(|path| {
        if dir_has_any_file(&path) {
            Some(path.to_string_lossy().into_owned())
        } else {
            let _ = crate::package_fs::remove_dir_all(&path);
            None
        }
    }))
}

async fn repair_git_source(
    core: &Core,
    key: &str,
    download_fresh: impl AsyncFnOnce(&Core, &Path, String) -> Result<(), CoreError>,
) -> Result<(), CoreError> {
    let store = PackageStore::new(core);
    let (previous, installed) = {
        let _guard = core
            .pending_package
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        store.recover_old(key)?;
        let installed = core
            .state()
            .installed_packages
            .remove(key)
            .ok_or_else(|| CoreError::Other("本地方案不存在".into()))?;
        (store.read_metadata_bytes(key)?, installed)
    };
    let stage = store.stage()?;
    let staged_root = stage.0.join("user");
    fs::create_dir(&staged_root)?;
    let mut env = core.env().clone();
    env.data_dir = stage.0.join("data");
    env.cache_dir = stage.0.join("cache");
    let staged_core =
        Core::new_with_download_cancel(
            env,
            core.sink.clone(),
            core.runtime(),
            core.download_cancel.clone(),
        )?;
    // Keep Git's final source write in the task that holds the repair policy.
    let staged_core = std::sync::Arc::try_unwrap(staged_core)
        .map_err(|_| CoreError::Other("无法隔离 Git 方案修复".into()))?;
    let staged_store = PackageStore::new(&staged_core);
    let staged_metadata = staged_store.checked_metadata_path(key)?;
    fs::create_dir_all(staged_metadata.parent().unwrap())?;
    fs::write(staged_metadata, &previous)?;
    staged_core.update_state(|state| {
        state.installed_packages.insert(key.into(), installed);
    })?;
    REPAIR_SOURCE_KEY
        .scope(
            key.to_owned(),
            download_fresh(&staged_core, &staged_root, key.to_owned()),
        )
        .await?;
    let fresh = staged_store.checked_package_path(key)?;
    PackageStore::file_inventory_at(&fresh, key, false)?;
    let installed = staged_core
        .state()
        .installed_packages
        .remove(key)
        .ok_or_else(|| CoreError::Other("重新下载后缺少 Git 方案包".into()))?;
    let _guard = core
        .pending_package
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    if store.read_metadata_bytes(key)? != previous {
        return Err(CoreError::Other("修复期间本地方案已更新".into()));
    }
    let destination = store.checked_package_path(key)?;
    store.recover_old(key)?;
    crate::libjd::preserve_imported_dictionary(&core.env().data_dir, key)?;
    crate::package_store::publish_directory_then(
        &destination,
        &fresh,
        crate::package_fs::rename,
        || {
            core.update_state(|state| {
                state.installed_packages.insert(key.into(), installed);
                state.scheme_cloud_ids.remove(key);
                if state.active_scheme.as_deref() == Some(key) {
                    state.last_deploy = None;
                }
            })
        },
    )
}

pub(crate) fn with_uninstall_lock(
    root: &Path,
    key: &str,
    clear_active: bool,
    remove: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    let _engine = crate::libjd::lock_engine_selection();
    let _plan = crate::deploy::isolated_plan_lock(root)?;
    keytao_core::isolated_deploy::with_isolated_package_lock(root, || {
        if keytao_core::RuntimeDirs::active_package_key(root).as_deref() != Some(key) {
            return remove();
        }
        if !clear_active {
            return Err("请先切换方案包".into());
        }
        let Some((path, previous)) = clear_active_package_unlocked(root, &[key])? else {
            return remove();
        };
        if let Err(error) = keytao_core::ReloadStamp::write(root).and_then(|_| remove()) {
            let rollback = match previous {
                Some(bytes) => crate::scheme_files::write_file_atomic(&path, &bytes),
                None => fs::remove_file(&path),
            };
            return Err(match rollback {
                Ok(()) => {
                    let _ = keytao_core::ReloadStamp::write(root);
                    error
                }
                Err(rollback) => format!("{error}; restore active package manifest: {rollback}"),
            });
        }
        Ok(())
    })
}

pub(crate) fn validate_relative(relative: &str) -> Result<(), String> {
    if relative.is_empty()
        || relative.contains(['\\', ':', '\0'])
        || relative.split('/').any(|part| {
            part.is_empty()
                || part == "."
                || part == ".."
                || part.ends_with(['.', ' '])
                || part.chars().any(char::is_control)
        })
        || Path::new(relative).is_absolute()
    {
        return Err(format!("Unsafe package path: {relative}"));
    }
    Ok(())
}

pub(crate) fn safe_path(root: &Path, relative: &str) -> Result<PathBuf, String> {
    validate_relative(relative)?;
    let mut path = root.to_owned();
    for part in relative.split('/') {
        path.push(part);
        match fs::symlink_metadata(&path) {
            Ok(metadata) if crate::package_fs::is_link(&metadata) => {
                return Err(format!("Package path contains a symlink: {relative}"));
            }
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => {
                return Err(crate::package_fs::context("读取文件属性", &path, error).to_string());
            }
        }
    }
    Ok(path)
}

pub(crate) fn staging_relative(root: &Path, dirs: &keytao_core::RuntimeDirs) -> String {
    dirs.staging_dir
        .strip_prefix(root)
        .expect("staging directory is inside the control root")
        .to_string_lossy()
        .replace('\\', "/")
}

pub(super) fn checked_archive_paths<R: Read + Seek>(
    archive: &mut zip::ZipArchive<R>,
    root: &Path,
) -> Result<BTreeSet<String>, String> {
    let mut paths = BTreeSet::new();
    let mut names = BTreeSet::new();
    for index in 0..archive.len() {
        let file = archive.by_index(index).map_err(|e| e.to_string())?;
        let relative = file.name().trim_end_matches('/');
        safe_path(root, relative)?;
        if !names.insert(relative.to_lowercase()) {
            return Err(format!(
                "Package contains a case-insensitive duplicate path: {relative}"
            ));
        }
        if file
            .unix_mode()
            .is_some_and(|mode| mode & 0o170000 == 0o120000)
        {
            return Err(format!("Package contains a symlink: {relative}"));
        }
        if !file.is_dir() {
            paths.insert(relative.into());
        }
    }
    Ok(paths)
}

#[cfg(test)]
#[path = "package_removal_tests.rs"]
mod removal_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        AppEnv, Platform,
        tests::{NullSink, archive_contents, open_android_core as open_core},
    };
    use std::{io::Write, sync::Arc};

    fn legacy_active_state(core: &Core, key: &str, version: &str) {
        core.update_state(|state| {
            state.active_scheme = Some(key.into());
            state.installed_packages.insert(key.into(), crate::state::InstalledPackage {
                version: Some(version.into()),
            });
        }).unwrap();
    }

    #[tokio::test]
    async fn live_install_stores_fresh_package_without_flat_activation() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        let root = dir.path().join("rime");
        fs::create_dir(&root).unwrap();
        let mut files: Vec<(String, Vec<u8>)> = vec![
            (
                "alpha.schema.yaml".into(),
                b"schema: {schema_id: alpha}\n".to_vec(),
            ),
            ("rime.lua".into(), b"return {}".to_vec()),
        ];
        let archive = dir.path().join("download.zip");
        for path in [
            "trime.yaml",
            "trime.custom.yaml",
            "Skin.Trime.YAML",
            "backgrounds/image.png",
        ] {
            files.push((path.into(), b"Trime assets".to_vec()));
        }
        files.sort_by(|a, b| a.0.cmp(&b.0));
        fs::write(&archive, archive_from_files(&files).unwrap()).unwrap();

        crate::install::install_live_scheme(
            &core,
            archive.to_string_lossy().into_owned(),
            &root,
            "xmjd",
            Some("v1"),
        )
        .await
        .unwrap();

        assert!(!root.join("alpha.schema.yaml").exists());
        assert!(!root.join(keytao_core::ACTIVE_SCHEME_MANIFEST).exists());
        assert!(!root.join("build").exists());
        assert!(keytao_core::RuntimeDirs::active_package_key(&root).is_none());
        let (stored, meta) = PackageStore::new(&core).read_files("xmjd").unwrap();
        assert_eq!(stored, files);
        assert_eq!(
            meta.manifest,
            files.iter()
                .filter(|(name, _)| !excluded_from_manifest(name))
                .map(|(name, bytes)| (name.clone(), sha256_reader(bytes.as_slice()).unwrap()))
                .collect(),
        );
        assert_eq!(meta.version.as_deref(), Some("v1"));
    }

    #[test]
    fn download_rejects_corrupt_trime_assets_before_publication() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        let asset = b"Trime assets";
        let mut archive = archive_from_files(&[("trime.yaml".into(), asset.to_vec())]).unwrap();
        let offset = archive
            .windows(asset.len())
            .position(|window| window == asset)
            .unwrap();
        archive[offset] ^= 1;

        let result = store_cloud_archive(
            &core, "xmjd", None, "official", None, &archive, dir.path(),
        );
        assert!(result.unwrap_err().to_string().contains("Invalid checksum"));
        assert!(core.state().installed_packages.is_empty());
        assert!(!PackageStore::new(&core).package_path("xmjd").exists());
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[tokio::test]
    async fn downloaded_package_deploys_nested_lua_and_data() {
        use crate::scheme_host::{SchemeHost, tests::AddonHost};

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();
        let files: &[(&str, &[u8])] = &[
            ("demo.schema.yaml", b"schema: {schema_id: demo, name: Demo}\nengine:\n  processors: [speller, selector, express_editor]\n  segmentors: [abc_segmentor, fallback_segmentor]\n  translators: ['lua_translator@*fixture', table_translator]\nspeller: {alphabet: ab}\ntranslator: {dictionary: demo, enable_user_dict: false}\n"),
            ("demo.dict.yaml", "---\nname: demo\nversion: '1'\n...\n词\tb\n".as_bytes()),
            ("lua/fixture.lua", b"return require('shared.fixture')\n"),
            ("lua/shared/fixture.lua", br#"return function(input, segment)
  if input ~= 'a' then return end
  local file = assert(io.open(rime_api.get_user_data_dir() .. '/assets/runtime/prompt.txt', 'rb'))
  local text = file:read('*a')
  file:close()
  yield(Candidate('fixture', segment.start, segment._end, text, ''))
end
"#),
            ("assets/runtime/prompt.txt", b"asset loaded"),
            ("lua/demo.userdb/CURRENT", b"private"),
        ];
        let files: Vec<_> = files
            .iter()
            .map(|(name, bytes)| (name.to_string(), bytes.to_vec()))
            .collect();
        let archive = archive_from_files(&files).unwrap();
        let key = store_cloud_archive(
            &host.core, "local-demo", Some("v1"), "cloud", None, &archive, root,
        )
        .unwrap();
        host.switch_package(&key).await.unwrap();
        let shared = crate::deploy::deploy_shared_data_dir(&host.core, root);
        let dirs = keytao_core::RuntimeDirs::for_package(root, &shared, &key).unwrap();
        assert!(dirs.user_data_dir.join("lua/shared/fixture.lua").is_file());
        assert!(!dirs.user_data_dir.join("lua/demo.userdb/CURRENT").exists());
        let runtime = keytao_core::ImeRuntime::with_dirs(root, shared.to_string_lossy().into_owned());
        runtime.init().unwrap();
        let session = runtime.create_session().unwrap();
        let state = session.process_key_result(u32::from(b'a'), 0).unwrap().state;
        assert!(state.candidates.iter().any(|candidate| candidate.text == "asset loaded"));
    }

    #[test]
    fn streaming_hash_matches_whole_file_across_chunks() {
        let file = tempfile::NamedTempFile::new().unwrap();
        let bytes: Vec<u8> = (0..(3 * 64 * 1024 + 173))
            .map(|i| (i % 251) as u8)
            .collect();
        fs::write(file.path(), &bytes).unwrap();
        assert_eq!(
            sha256_reader(fs::File::open(file.path()).unwrap()).unwrap(),
            format!("{:x}", Sha256::digest(fs::read(file.path()).unwrap()))
        );
    }

    #[test]
    fn list_packages_skips_corrupt_and_unreadable_metadata() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        let store = PackageStore::new(&core);
        fs::create_dir_all(store.checked_root().unwrap()).unwrap();
        fs::create_dir_all(store.package_path("local-corrupt")).unwrap();
        fs::create_dir_all(store.package_path("local-unreadable")).unwrap();
        fs::write(store.metadata_path("local-corrupt"), "invalid json").unwrap();
        fs::create_dir(store.metadata_path("local-unreadable")).unwrap();
        core.update_state(|state| {
            for key in ["local-corrupt", "local-unreadable", "keytao"] {
                state
                    .installed_packages
                    .insert(key.into(), crate::state::InstalledPackage { version: None });
            }
        })
        .unwrap();
        let packages = list_installed_packages(&core).unwrap();
        assert_eq!(packages.len(), 1);
        assert_eq!(packages[0].scheme_key, "keytao");
        assert_eq!(core.state().installed_packages.len(), 3);
    }

    #[test]
    fn scheme_update_comparison_accepts_tags_dates_equal_and_empty_versions() {
        for (installed, latest, expected) in [
            ("v1.0.0", "1.0.0", false),
            ("1.0.0", "v1.0.0", false),
            ("v1.0.0", "v1.0.1", true),
            ("20261104", "20261105", true),
            ("20261104", "20261104", false),
            ("", "v1", false),
            ("v1", "", false),
            ("v", "v1", false),
            ("", "", false),
        ] {
            assert_eq!(
                has_scheme_update(installed, latest),
                expected,
                "{installed:?} -> {latest:?}"
            );
        }
    }

    #[tokio::test]
    async fn latest_package_release_prefers_selected_source_and_falls_back() {
        for (source, gitee_url, expected_version, expected_url) in [
            ("gitee", Some("gitee-android"), "2", "gitee-android"),
            ("gitee", None, "v2", "github-android"),
            ("gitee", Some(""), "v2", "github-android"),
            ("github", Some("gitee-android"), "v2", "github-android"),
        ] {
            let dir = tempfile::tempdir().unwrap();
            let core = open_core(dir.path());
            fs::create_dir_all(&core.env().cache_dir).unwrap();
            let cache = serde_json::json!({
                "etag": "",
                "cached_at": std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH).unwrap().as_secs(),
                "release": {
                    "version": "v2", "name": "release", "published_at": "", "body": "",
                    "github": { "version": "v2", "download_urls": {
                        "android": "github-android"
                    } },
                    "gitee": { "version": "2", "download_urls": {
                        "android": gitee_url, "macos": "gitee-macos"
                    } }
                }
            });
            fs::write(
                core.env().cache_dir.join("release_cache.json"),
                serde_json::to_vec(&cache).unwrap(),
            )
            .unwrap();

            assert_eq!(
                latest_package_release(&core, "keytao", source)
                    .await
                    .unwrap(),
                (expected_version.into(), expected_url.into()),
                "selected source: {source}, gitee Android asset: {gitee_url:?}"
            );
        }
    }

    #[tokio::test]
    async fn single_keytao_check_rejects_stale_cache() {
        let dir = tempfile::tempdir().unwrap();
        let core = Core::new(
            AppEnv {
                data_dir: dir.path().join("state"),
                cache_dir: dir.path().to_owned(),
                resource_dir: dir.path().join("resources"),
                app_version: "invalid\nuser-agent".into(),
                platform: Platform::Android,
            },
            Arc::new(NullSink),
        )
        .unwrap();
        let cache = serde_json::json!({
            "cached_at": 0,
            "release": {
                "version": "v1", "name": "release", "published_at": "", "body": "",
                "github": null,
                "gitee": { "version": "v1", "download_url": "gitee-zip", "download_urls": {} }
            }
        });
        fs::write(
            core.env().cache_dir.join("release_cache.json"),
            serde_json::to_vec(&cache).unwrap(),
        )
        .unwrap();

        assert!(crate::scheme::build_client(&core).is_err());
        assert!(check_scheme_updates(&core, Some("keytao")).await.is_err());
    }

    #[tokio::test]
    async fn keytao_check_follows_download_source() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        fs::create_dir_all(&core.env().cache_dir).unwrap();
        let cache = serde_json::json!({
            "cached_at": std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH).unwrap().as_secs(),
            "release": {
                "version": "v1", "name": "release", "published_at": "", "body": "",
                "github": { "version": "v2", "download_url": "github-zip", "download_urls": {} },
                "gitee": { "version": "v1", "download_url": "gitee-zip", "download_urls": {} }
            }
        });
        fs::write(
            core.env().cache_dir.join("release_cache.json"),
            serde_json::to_vec(&cache).unwrap(),
        )
        .unwrap();

        let updates = check_scheme_updates(&core, Some("keytao")).await.unwrap();
        assert_eq!(updates.len(), 1);
        assert_eq!(updates[0].latest_version, "v1");

        core.update_state(|state| {
            state.scheme_sync_settings["download_source"] = serde_json::json!("github");
        })
        .unwrap();
        let updates = check_scheme_updates(&core, Some("keytao")).await.unwrap();
        assert_eq!(updates.len(), 1);
        assert_eq!(updates[0].latest_version, "v2");
    }

    #[tokio::test]
    async fn latest_package_release_prefers_universal_download_url_across_platforms() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        fs::create_dir_all(&core.env().cache_dir).unwrap();
        let cache = serde_json::json!({
            "cached_at": std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH).unwrap().as_secs(),
            "release": {
                "version": "v1.3.35", "name": "KeyTao v1.3.35", "published_at": "", "body": "",
                "github": {
                    "version": "v1.3.35",
                    "download_url": "https://github.com/xkinput/KeyTao/releases/download/v1.3.35/keytao-v1.3.35.zip",
                    "download_urls": {}
                },
                "gitee": {
                    "version": "v1.3.35",
                    "download_url": "https://gitee.com/xkinput/KeyTao/releases/download/v1.3.35/keytao-v1.3.35.zip",
                    "download_urls": {}
                }
            }
        });
        fs::write(
            core.env().cache_dir.join("release_cache.json"),
            serde_json::to_vec(&cache).unwrap(),
        )
        .unwrap();

        assert_eq!(
            latest_package_release(&core, "keytao", "gitee").await.unwrap(),
            (
                "v1.3.35".into(),
                "https://gitee.com/xkinput/KeyTao/releases/download/v1.3.35/keytao-v1.3.35.zip"
                    .into()
            )
        );
        assert_eq!(
            latest_package_release(&core, "keytao", "github").await.unwrap(),
            (
                "v1.3.35".into(),
                "https://github.com/xkinput/KeyTao/releases/download/v1.3.35/keytao-v1.3.35.zip"
                    .into()
            )
        );
    }

    #[tokio::test]
    async fn latest_package_release_keeps_legacy_platform_asset_when_present() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        fs::create_dir_all(&core.env().cache_dir).unwrap();
        let cache = serde_json::json!({
            "cached_at": std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH).unwrap().as_secs(),
            "release": {
                "version": "v1.3.34", "name": "KeyTao v1.3.34", "published_at": "", "body": "",
                "github": {
                    "version": "v1.3.34",
                    "download_url": "https://github.com/xkinput/KeyTao/releases/download/v1.3.34/keytao-linux-v1.3.34.zip",
                    "download_urls": {
                        "linux": "https://github.com/xkinput/KeyTao/releases/download/v1.3.34/keytao-linux-v1.3.34.zip",
                        "android": "https://github.com/xkinput/KeyTao/releases/download/v1.3.34/keytao-android-v1.3.34.zip"
                    }
                },
                "gitee": null
            }
        });
        fs::write(
            core.env().cache_dir.join("release_cache.json"),
            serde_json::to_vec(&cache).unwrap(),
        )
        .unwrap();

        assert_eq!(
            latest_package_release(&core, "keytao", "github").await.unwrap(),
            (
                "v1.3.34".into(),
                "https://github.com/xkinput/KeyTao/releases/download/v1.3.34/keytao-android-v1.3.34.zip"
                    .into()
            )
        );
    }

    #[tokio::test]
    async fn download_scheme_package_allows_active_key_without_mutating_user_files() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        legacy_active_state(&core, "keytao", "v1");
        let root = dir.path().join("rime");
        fs::create_dir_all(&root).unwrap();
        fs::write(root.join("user.yaml"), "var: {previously_selected_schema: keytao}").unwrap();
        let archive = dir.path().join("download.zip");
        fs::write(&archive, user_words_package()).unwrap();
        download_scheme_package_with(
            &core,
            "keytao",
            &root,
            || std::future::ready(Ok(("v2".into(), "local-source".into()))),
            |_| std::future::ready(Ok(archive.to_string_lossy().into_owned())),
        )
        .await
        .unwrap();
        assert_eq!(fs::read_to_string(root.join("user.yaml")).unwrap(), "var: {previously_selected_schema: keytao}");
        assert_eq!(core.state().active_scheme.as_deref(), Some("keytao"));
        assert_eq!(
            core.state().installed_packages["keytao"].version.as_deref(),
            Some("v2")
        );
    }

    #[tokio::test]
    async fn download_scheme_package_preserves_rime_and_active_scheme() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        let rime = dir.path().join("rime");
        fs::create_dir_all(&rime).unwrap();
        fs::write(rime.join("keytao.schema.yaml"), "active schema").unwrap();
        fs::write(rime.join("version.txt"), "v1").unwrap();
        legacy_active_state(&core, "keytao", "v1");
        legacy_active_state(&core, "xmjd", "20261104");
        legacy_active_state(&core, "keytao", "v1");
        assert!(!list_installed_packages(&core).unwrap()[1].has_package_zip);

        let archive = dir.path().join("local-source.zip");
        let mut zip = zip::ZipWriter::new(fs::File::create(&archive).unwrap());
        zip.start_file(
            "xmjd6.schema.yaml",
            zip::write::SimpleFileOptions::default(),
        )
        .unwrap();
        zip.write_all(b"schema: xmjd6\n").unwrap();
        zip.finish().unwrap();
        download_scheme_package_with(
            &core,
            "xmjd",
            &rime,
            || std::future::ready(Ok(("20261105".into(), "local-source".into()))),
            |_| std::future::ready(Ok(archive.to_string_lossy().into_owned())),
        )
        .await
        .unwrap();

        assert_eq!(
            fs::read_to_string(rime.join("keytao.schema.yaml")).unwrap(),
            "active schema"
        );
        assert_eq!(fs::read_to_string(rime.join("version.txt")).unwrap(), "v1");
        assert_eq!(fs::read_dir(&rime).unwrap().count(), 2);
        assert_eq!(core.state().active_scheme.as_deref(), Some("keytao"));
        let packages = list_installed_packages(&core).unwrap();
        let updated = packages
            .iter()
            .find(|package| package.scheme_key == "xmjd")
            .unwrap();
        assert_eq!(updated.version.as_deref(), Some("20261105"));
        assert!(updated.has_package_zip);
        assert!(!updated.active);
        let reopened = open_core(dir.path());
        assert_eq!(reopened.state().active_scheme.as_deref(), Some("keytao"));
        assert_eq!(
            reopened.state().installed_packages["xmjd"]
                .version
                .as_deref(),
            Some("20261105")
        );
        let meta: PackageMeta = serde_json::from_slice(
            &fs::read(PackageStore::new(&core).metadata_path("xmjd")).unwrap(),
        )
        .unwrap();
        assert_eq!(meta.version.as_deref(), Some("20261105"));
        assert_eq!(meta.manifest.len(), 1);
        assert!(!PackageStore::new(&core).active_manifest_path().exists());
    }

    #[tokio::test]
    async fn download_scheme_package_preserves_cloud_reference_only_for_identical_archive() {
        for identical in [true, false] {
            let dir = tempfile::tempdir().unwrap();
            let core = open_core(dir.path());
            let root = dir.path().join("rime");
            let original = user_words_package();
            store_cloud_archive(&core, "txjx", Some("v1"), "cloud", None, &original, &root)
                .unwrap();
            let metadata_path = PackageStore::new(&core).metadata_path("txjx");
            let mut previous: serde_json::Value =
                serde_json::from_slice(&fs::read(&metadata_path).unwrap()).unwrap();
            previous["display_name"] = serde_json::json!("Existing name");
            fs::write(&metadata_path, serde_json::to_vec(&previous).unwrap()).unwrap();
            core.update_state(|state| {
                state.scheme_cloud_ids.insert("txjx".into(), "21".into());
            })
            .unwrap();
            let bytes = if identical {
                original.clone()
            } else {
                let mut zip = zip::ZipWriter::new_append(std::io::Cursor::new(original)).unwrap();
                zip.set_comment("Changed archive");
                zip.finish().unwrap().into_inner()
            };
            let archive = dir.path().join("download.zip");
            fs::write(&archive, &bytes).unwrap();

            download_scheme_package_with(
                &core,
                "txjx",
                &root,
                || std::future::ready(Ok(("v2".into(), "local".into()))),
                |_| std::future::ready(Ok(archive.to_string_lossy().into_owned())),
            )
            .await
            .unwrap();

            let (stored, metadata) = stored_archive(&core, "txjx").unwrap();
            assert_eq!(archive_contents(&stored), archive_contents(&bytes));
            assert_eq!(metadata.zip_sha256, format!("{:x}", Sha256::digest(&bytes)));
            assert_eq!(metadata.version.as_deref(), Some("v2"));
            assert_eq!(
                metadata.source,
                if identical { "cloud" } else { "official" }
            );
            assert_eq!(
                metadata.display_name.as_deref(),
                identical.then_some("Existing name")
            );
            assert_eq!(
                core.state()
                    .scheme_cloud_ids
                    .get("txjx")
                    .map(String::as_str),
                identical.then_some("21")
            );
        }
    }

    #[tokio::test]
    async fn download_scheme_package_enforces_archive_expansion_limits() {
        let mut oversized = user_words_package();
        let entry = oversized
            .windows(4)
            .position(|window| window == b"PK\x01\x02")
            .unwrap();
        // Declare an oversized entry without allocating its advertised content.
        oversized[entry + 24..entry + 28]
            .copy_from_slice(&(512u32 * 1024 * 1024 + 1).to_le_bytes());
        let mut zip = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
        for index in 0..10_001 {
            zip.start_file(index.to_string(), zip::write::SimpleFileOptions::default())
                .unwrap();
        }
        let many_files = zip.finish().unwrap().into_inner();
        for (bytes, expected) in [
            (oversized, "方案包解压后过大（超过 512 MB 限制）"),
            (many_files, "方案包文件过多"),
        ] {
            let dir = tempfile::tempdir().unwrap();
            let core = open_core(dir.path());
            let archive = dir.path().join("download.zip");
            fs::write(&archive, bytes).unwrap();

            let error = download_scheme_package_with(
                &core,
                "txjx",
                &dir.path().join("rime"),
                || std::future::ready(Ok(("v2".into(), "local".into()))),
                |_| std::future::ready(Ok(archive.to_string_lossy().into_owned())),
            )
            .await
            .unwrap_err();

            assert_eq!(error.to_string(), expected);
            assert!(core.state().installed_packages.is_empty());
            assert!(!PackageStore::new(&core).package_path("txjx").exists());
        }
    }

    fn user_words_package() -> Vec<u8> {
        let mut archive = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
        for (path, content) in [
            (
                "txjx.schema.yaml",
                "translator:\n  dictionary: txjx.extended\n",
            ),
            (
                "txjx.extended.dict.yaml",
                "---\nname: txjx.extended\nimport_tables: [txjx.phrases, txjx.user]\n...\n",
            ),
            (
                "txjx.phrases.dict.yaml",
                "---\nname: txjx.phrases\n...\nOfficial\taa\nOther\tbb\n",
            ),
            ("txjx.user.dict.yaml", "---\nname: txjx.user\n...\n"),
        ] {
            archive
                .start_file(path, zip::write::SimpleFileOptions::default())
                .unwrap();
            archive.write_all(content.as_bytes()).unwrap();
        }
        archive.finish().unwrap().into_inner()
    }

    fn write_reconciliation_words(root: &Path) {
        fs::create_dir_all(root).unwrap();
        fs::write(
            root.join("txjx.user.dict.yaml"),
            "---\nname: txjx.user\n...\n# Keep this comment\nOfficial\taa\nCustom\tbb\nMine\tcc\n",
        )
        .unwrap();
    }

    #[tokio::test]
    async fn inactive_package_download_reconciles_without_changing_active_scheme() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        legacy_active_state(&core, "keytao", "v1");
        let root = dir.path().join("rime");
        write_reconciliation_words(&root);
        let original = fs::read(root.join("txjx.user.dict.yaml")).unwrap();
        let archive = dir.path().join("new-package.zip");
        fs::write(&archive, user_words_package()).unwrap();
        download_scheme_package_with(
            &core,
            "txjx",
            &root,
            || std::future::ready(Ok(("v2".into(), "local".into()))),
            |_| std::future::ready(Ok(archive.to_string_lossy().into_owned())),
        )
        .await
        .unwrap();
        assert_eq!(core.state().active_scheme.as_deref(), Some("keytao"));
        assert_eq!(
            fs::read(root.join("txjx.user.dict.yaml")).unwrap(),
            original
        );
        let report = crate::user_words::take_user_words_report(&core, "txjx").unwrap();
        assert!(report.removed.is_empty());
        assert_eq!(report.conflicts.len(), 1);
        assert_eq!(report.conflicts[0].entry.word, "Custom");
    }

    #[tokio::test]
    async fn scheme_updates_include_catalogue_versions_and_only_offer_installed_updates() {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        for (scheme_key, version) in [
            ("keytao", "v1.0"),
            ("txjx", "20261104"),
            ("xmjd", "20261104"),
        ] {
            legacy_active_state(&core, scheme_key, version);
        }
        let mut fetched = Vec::new();
        let updates = check_scheme_updates_with(&core, None, |scheme_key| {
            fetched.push(scheme_key.clone());
            std::future::ready(match scheme_key.as_str() {
                "keytao" => Ok("1.0".into()),
                "txjx" => Err(CoreError::Other("Local source failed".into())),
                "xmjd" => Ok("20261105".into()),
                "snow_jiandao" => Ok(" v2.1 ".into()),
                "xmjd-feiding" => Ok("unknown".into()),
                "keydo" => Ok(" ".into()),
                other => panic!("Unexpected source: {other}"),
            })
        })
        .await.unwrap();
        assert_eq!(
            updates,
            vec![
                SchemeUpdateInfo {
                    scheme_key: "keytao".into(),
                    installed_version: "v1.0".into(),
                    latest_version: "1.0".into(),
                    has_update: false
                },
                SchemeUpdateInfo {
                    scheme_key: "snow_jiandao".into(),
                    installed_version: String::new(),
                    latest_version: "v2.1".into(),
                    has_update: false
                },
                SchemeUpdateInfo {
                    scheme_key: "xmjd".into(),
                    installed_version: "20261104".into(),
                    latest_version: "20261105".into(),
                    has_update: true
                },
            ]
        );
        assert_eq!(fetched, crate::scheme::BUILTIN_SCHEMES);
    }
}
