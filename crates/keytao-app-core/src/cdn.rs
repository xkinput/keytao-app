//! The public CDN (`https://dl.keytao.rea.ink`): the only source of built-in schemes, add-ons,
//! models, recommended Git schemes and App releases. Upstream addresses in the manifest are
//! identities and links; nothing is downloaded from them.

use crate::{
    http_client::{ClientProfile, cached_client},
    wanxiang::RemotePackage,
};
use futures_util::StreamExt;
use reqwest::{Client, Url};
use serde::{Deserialize, Deserializer};
use std::{
    collections::{BTreeMap, HashMap},
    sync::LazyLock,
    time::{Duration, Instant},
};
use tokio::sync::Mutex;

pub const DEFAULT_CDN_BASE_URL: &str = "https://dl.keytao.rea.ink";
pub const APP_RELEASE_INDEX_PATH: &str = "releases/app/index.json";
pub const SCHEMES_MANIFEST_PATH: &str = "schemes/manifest.json";
pub(crate) const DIGEST_MISMATCH: &str = "下载文件校验失败，请重试";
pub(crate) const INVALID_FILE: &str = "下载失败：服务器上的文件信息无效，请稍后重试";
const MISSING_ENTRY: &str = "下载服务器上暂时没有这个文件，请稍后重试";

const MAX_MANIFEST_BYTES: usize = 2 * 1024 * 1024;
const MANIFEST_CACHE_TTL: Duration = Duration::from_secs(300);
const MANIFEST_TIMEOUT: Duration = Duration::from_secs(20);
// Models are large; the read timeout ends a stalled download.
const FILE_TIMEOUT: Duration = Duration::from_secs(24 * 60 * 60);

/// A file on the CDN with the size and digest that the manifest publishes for it.
#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq)]
pub struct CdnFile {
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub size: Option<u64>,
    #[serde(default)]
    pub sha256: Option<String>,
}

impl CdnFile {
    pub(crate) fn matches(&self, digest: &[u8]) -> bool {
        self.sha256
            .as_deref()
            .and_then(parse_sha256_hex)
            .is_some_and(|expected| expected == digest)
    }

    /// The one way to request a file: it must be on the CDN and carry a size and a digest.
    pub(crate) fn request(&self) -> Result<reqwest::RequestBuilder, String> {
        if !is_cdn_url(&self.url)?
            || self.size.is_none_or(|size| size == 0)
            || self.sha256.as_deref().and_then(parse_sha256_hex).is_none()
        {
            tracing::warn!(url = %self.url, "CDN manifest entry has no usable file");
            return Err(INVALID_FILE.into());
        }
        Ok(client(FILE_TIMEOUT)?.get(&self.url))
    }
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppReleaseIndex {
    #[serde(default, deserialize_with = "readable_list")]
    pub releases: Vec<CdnAppRelease>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CdnAppRelease {
    pub tag: String,
    #[serde(default)]
    pub version: String,
    #[serde(default)]
    pub runtime: String,
    #[serde(default)]
    pub prerelease: bool,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub published_at: String,
    #[serde(default)]
    pub release_url: String,
    #[serde(default)]
    pub notes: String,
    #[serde(default)]
    pub assets: Vec<CdnReleaseAsset>,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct CdnReleaseAsset {
    pub name: String,
    #[serde(flatten)]
    pub file: CdnFile,
}

/// The CDN changes between App releases: an entry this version cannot read counts as missing
/// and must not take the rest of the file with it.
fn readable<T: serde::de::DeserializeOwned>(name: &str, value: serde_json::Value) -> Option<T> {
    serde_json::from_value(value)
        .map_err(|error| tracing::warn!(name, %error, "skipped an unreadable CDN manifest entry"))
        .ok()
}

fn readable_list<'de, D: Deserializer<'de>, T: serde::de::DeserializeOwned>(
    deserializer: D,
) -> Result<Vec<T>, D::Error> {
    let raw = Vec::<serde_json::Value>::deserialize(deserializer)?;
    Ok(raw.into_iter().filter_map(|value| readable("list", value)).collect())
}

fn readable_map<'de, D: Deserializer<'de>, T: serde::de::DeserializeOwned>(
    deserializer: D,
) -> Result<BTreeMap<String, T>, D::Error> {
    let raw = BTreeMap::<String, serde_json::Value>::deserialize(deserializer)?;
    Ok(raw
        .into_iter()
        .filter_map(|(name, value)| readable(&name, value).map(|entry| (name, entry)))
        .collect())
}

fn readable_option<'de, D: Deserializer<'de>, T: serde::de::DeserializeOwned>(
    deserializer: D,
) -> Result<Option<T>, D::Error> {
    let raw = Option::<serde_json::Value>::deserialize(deserializer)?;
    Ok(raw.and_then(|value| readable("option", value)))
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct SchemesManifest {
    #[serde(default, deserialize_with = "readable_map")]
    pub schemes: BTreeMap<String, CdnSchemeEntry>,
    #[serde(default)]
    pub addons: CdnAddonsSection,
    #[serde(default, deserialize_with = "readable_map")]
    pub models: BTreeMap<String, CdnEntry>,
    #[serde(default, deserialize_with = "readable_map")]
    pub git: BTreeMap<String, CdnEntry>,
    #[serde(default, deserialize_with = "readable_map")]
    pub mirrors: BTreeMap<String, CdnFile>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CdnSchemeEntry {
    #[serde(default)]
    pub version: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub published_at: Option<String>,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub asset_name: String,
    #[serde(flatten)]
    pub file: CdnFile,
}

/// An add-on, a model or a Git branch.
#[derive(Clone, Debug, Default, Deserialize)]
pub struct CdnEntry {
    #[serde(default)]
    pub version: String,
    #[serde(default, rename = "fileName")]
    pub file_name: String,
    #[serde(default)]
    pub source: String,
    #[serde(default)]
    pub format: Option<String>,
    #[serde(default, deserialize_with = "readable_option")]
    pub license: Option<String>,
    #[serde(default, rename = "licenseNote", deserialize_with = "readable_option")]
    pub license_note: Option<String>,
    #[serde(default, rename = "unpackedSize")]
    pub unpacked_size: Option<u64>,
    #[serde(default, rename = "unpackedSha256")]
    pub unpacked_sha256: Option<String>,
    #[serde(flatten)]
    pub file: CdnFile,
}

#[derive(Clone, Debug)]
pub(crate) struct SpeechModelPackage {
    pub(crate) version: String,
    pub(crate) file_name: String,
    pub(crate) format: String,
    pub(crate) file: CdnFile,
    pub(crate) unpacked_size: Option<u64>,
    pub(crate) unpacked_sha256: Option<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct CdnAddonsSection {
    #[serde(default, deserialize_with = "readable_option")]
    pub wanxiang: Option<CdnWanxiangEntry>,
    #[serde(flatten, deserialize_with = "readable_map")]
    pub entries: BTreeMap<String, CdnEntry>,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct CdnWanxiangEntry {
    #[serde(default)]
    pub version: String,
    #[serde(default)]
    pub source: String,
    #[serde(default)]
    pub variants: BTreeMap<String, CdnFile>,
}

struct BaseCache<T> {
    snapshot: Option<(Instant, T)>,
    failure: Option<(Instant, String)>,
}

type ManifestCache<T> = LazyLock<Mutex<HashMap<String, BaseCache<T>>>>;

static SCHEMES_CACHE: ManifestCache<SchemesManifest> = LazyLock::new(Default::default);
static RELEASES_CACHE: ManifestCache<AppReleaseIndex> = LazyLock::new(Default::default);

#[cfg(test)]
tokio::task_local! {
    static TEST_CDN_BASE_OVERRIDE: String;
}

/// Tests reach the CDN only inside this scope; elsewhere there is none.
#[cfg(test)]
pub(crate) async fn with_test_cdn_base<T>(
    base: &str,
    fut: impl std::future::Future<Output = T>,
) -> T {
    TEST_CDN_BASE_OVERRIDE.scope(base.to_owned(), fut).await
}

fn base_url() -> Result<String, String> {
    #[cfg(test)]
    let base = TEST_CDN_BASE_OVERRIDE
        .try_with(Clone::clone)
        .unwrap_or_default();
    #[cfg(not(test))]
    let base = std::env::var("KEYTAO_CDN_BASE_URL").unwrap_or_else(|_| DEFAULT_CDN_BASE_URL.into());
    let base = base.trim().trim_end_matches('/');
    if !is_valid_cdn_base(base) {
        return Err("下载服务器地址无效".into());
    }
    Ok(base.to_owned())
}

fn is_valid_cdn_base(raw: &str) -> bool {
    let Ok(url) = Url::parse(raw) else {
        return false;
    };
    if !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || url.host_str().is_none()
    {
        return false;
    }
    if url.scheme() == "https" {
        return true;
    }
    #[cfg(test)]
    if url.scheme() == "http" && matches!(url.host_str(), Some("127.0.0.1" | "localhost")) {
        return true;
    }
    false
}

fn is_allowed_cdn_asset_url(asset_url: &str, cdn_base: &str) -> bool {
    let (Ok(asset), Ok(base)) = (Url::parse(asset_url), Url::parse(cdn_base)) else {
        return false;
    };
    asset.scheme() == base.scheme()
        && asset.host_str() == base.host_str()
        && asset.port_or_known_default() == base.port_or_known_default()
        && asset.username().is_empty()
        && asset.password().is_none()
}

pub(crate) fn is_cdn_url(url: &str) -> Result<bool, String> {
    Ok(is_allowed_cdn_asset_url(url, &base_url()?))
}

/// Redirects are refused, so a CDN request cannot reach another host.
fn client(timeout: Duration) -> Result<Client, String> {
    cached_client(ClientProfile::Cdn { timeout }, || {
        Client::builder()
            .user_agent("KeyTao-CDN-Client/1.0")
            .connect_timeout(Duration::from_secs(10))
            .read_timeout(Duration::from_secs(30))
            .timeout(timeout)
            .redirect(reqwest::redirect::Policy::none())
            .https_only(cfg!(not(test)))
    })
}

/// Sends a CDN request with the one retry for connection errors and accepts only a 2xx answer.
pub(crate) async fn send(request: reqwest::RequestBuilder) -> Result<reqwest::Response, String> {
    let response = crate::download::send_get_with_retry(request)
        .await
        .map_err(|error| {
            tracing::warn!(%error, "CDN request failed");
            "无法连接下载服务器，请检查网络后重试".to_owned()
        })?;
    if !response.status().is_success() {
        return Err(format!(
            "下载服务器暂时不可用（HTTP {}），请稍后重试",
            response.status().as_u16()
        ));
    }
    Ok(response)
}

async fn fetch_json_bounded<T: serde::de::DeserializeOwned>(url: &str) -> Result<T, String> {
    const INVALID: &str = "下载服务器返回的数据无效，请稍后重试";
    let response = send(client(MANIFEST_TIMEOUT)?.get(url)).await?;
    let mut stream = response.bytes_stream();
    let mut bytes = Vec::new();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|error| {
            tracing::warn!(%error, "CDN manifest download was interrupted");
            "与下载服务器的连接中断，请重试".to_owned()
        })?;
        if bytes.len().saturating_add(chunk.len()) > MAX_MANIFEST_BYTES {
            return Err(INVALID.into());
        }
        bytes.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&bytes).map_err(|error| {
        tracing::warn!(%error, "CDN manifest is invalid");
        INVALID.into()
    })
}

async fn fetch_manifest_cached<T: Clone + serde::de::DeserializeOwned>(
    cache: &ManifestCache<T>,
    path: &str,
) -> Result<T, String> {
    let base = base_url()?;
    let called = Instant::now();
    let mut guard = cache.lock().await;
    let entry = guard.entry(base.clone()).or_insert(BaseCache {
        snapshot: None,
        failure: None,
    });
    if let Some((fetched_at, value)) = &entry.snapshot
        && fetched_at.elapsed() < MANIFEST_CACHE_TTL
    {
        return Ok(value.clone());
    }
    // Calls that waited for a failed request share its error; a later call is a retry.
    if let Some((failed_at, error)) = &entry.failure
        && *failed_at >= called
    {
        return Err(error.clone());
    }
    match fetch_json_bounded::<T>(&format!("{base}/{path}")).await {
        Ok(value) => {
            entry.snapshot = Some((Instant::now(), value.clone()));
            Ok(value)
        }
        Err(error) => {
            entry.failure = Some((Instant::now(), error.clone()));
            Err(error)
        }
    }
}

pub(crate) async fn app_release_index() -> Result<AppReleaseIndex, String> {
    fetch_manifest_cached(&RELEASES_CACHE, APP_RELEASE_INDEX_PATH).await
}

pub(crate) async fn schemes_manifest() -> Result<SchemesManifest, String> {
    fetch_manifest_cached(&SCHEMES_CACHE, SCHEMES_MANIFEST_PATH).await
}

/// Returns the cached schemes manifest if fresh, without making a network request.
pub(crate) async fn cached_schemes_manifest() -> Option<SchemesManifest> {
    let base = base_url().ok()?;
    let guard = SCHEMES_CACHE.lock().await;
    let entry = guard.get(&base)?;
    let (fetched_at, value) = entry.snapshot.as_ref()?;
    (fetched_at.elapsed() < MANIFEST_CACHE_TTL).then(|| value.clone())
}

/// A failed download may come from an outdated manifest; the retry reads a new one.
pub(crate) async fn forget_manifests() {
    let Ok(base) = base_url() else { return };
    if let Some(entry) = SCHEMES_CACHE.lock().await.get_mut(&base) {
        entry.snapshot = None;
    }
    if let Some(entry) = RELEASES_CACHE.lock().await.get_mut(&base) {
        entry.snapshot = None;
    }
}

pub fn parse_sha256_hex(hex: &str) -> Option<[u8; 32]> {
    if hex.len() != 64 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let mut out = [0u8; 32];
    for (index, slot) in out.iter_mut().enumerate() {
        *slot = u8::from_str_radix(&hex[index * 2..index * 2 + 2], 16).ok()?;
    }
    Some(out)
}

/// Looks an entry up. A missing one may be published by now, so the retry reads the manifest again.
async fn find<T>(entry: impl FnOnce(SchemesManifest) -> Option<T>) -> Result<T, String> {
    match entry(schemes_manifest().await?) {
        Some(entry) => Ok(entry),
        None => {
            forget_manifests().await;
            Err(MISSING_ENTRY.into())
        }
    }
}

pub(crate) async fn scheme_entry(key: &str) -> Result<CdnSchemeEntry, String> {
    find(|mut manifest| {
        let entry = manifest.schemes.remove(key)?;
        (!entry.version.trim().is_empty()).then_some(entry)
    })
    .await
}

fn package(version: String, source: String, file: CdnFile) -> Option<RemotePackage> {
    (!version.trim().is_empty()).then_some(RemotePackage {
        version,
        source,
        file,
    })
}

pub(crate) async fn wanxiang_package(variant: &str) -> Result<RemotePackage, String> {
    find(|manifest| {
        let mut entry = manifest.addons.wanxiang?;
        package(entry.version, entry.source, entry.variants.remove(variant)?)
    })
    .await
}

/// Resolves the CDN manifest key for an add-on.
/// Add-ons that ship prebuilt binary tables are bound to `<id>@<major.minor>`
/// of the running librime so Apps on different librime versions never mix tables.
pub(crate) fn addon_manifest_key(id: &str, librime_version: Option<&str>) -> Result<String, String> {
    if !crate::language_addons::is_prebuilt_table_addon(id) {
        return Ok(id.to_owned());
    }
    let version = librime_version
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .ok_or_else(|| "无法读取当前 librime 版本，请重启应用后重试".to_owned())?;
    let mut parts = version.split('.');
    let (Some(major), Some(minor)) = (parts.next(), parts.next()) else {
        return Err(format!("无法解析当前 librime 版本：{version}"));
    };
    let minor_digits: String = minor.chars().take_while(char::is_ascii_digit).collect();
    if major.is_empty()
        || !major.bytes().all(|b| b.is_ascii_digit())
        || minor_digits.is_empty()
    {
        return Err(format!("无法解析当前 librime 版本：{version}"));
    }
    Ok(format!("{id}@{major}.{minor_digits}"))
}

pub(crate) async fn addon_package(id: &str) -> Result<RemotePackage, String> {
    let entry = addon_entry(id).await?;
    package(entry.version, entry.source, entry.file).ok_or_else(|| MISSING_ENTRY.into())
}

pub(crate) async fn addon_entry(id: &str) -> Result<CdnEntry, String> {
    let manifest_key =
        addon_manifest_key(id, keytao_core::librime_runtime_version().as_deref())?;
    find(|mut manifest| {
        let entry = manifest.addons.entries.remove(&manifest_key)?;
        (!entry.version.trim().is_empty()).then_some(entry)
    })
    .await
}

pub(crate) async fn model_package(id: &str) -> Result<RemotePackage, String> {
    find(|mut manifest| {
        let entry = manifest.models.remove(id)?;
        package(entry.version, entry.source, entry.file)
    })
    .await
}

/// Returns the speech model manifest entry only when its `format` matches
/// `expected_format` and its CDN file entry is valid. Any other or missing
/// format counts as "no usable version" (`Ok(None)`). `fallbackUrl` is ignored.
pub(crate) async fn speech_model_package(
    id: &str,
    expected_format: &str,
) -> Result<Option<SpeechModelPackage>, String> {
    let mut manifest = schemes_manifest().await?;
    let Some(entry) = manifest.models.remove(id) else {
        forget_manifests().await;
        return Ok(None);
    };
    if entry.format.as_deref() != Some(expected_format)
        || entry.version.trim().is_empty()
        || entry.file.request().is_err()
    {
        return Ok(None);
    }
    Ok(Some(SpeechModelPackage {
        version: entry.version.trim().to_owned(),
        file_name: entry.file_name.trim().to_owned(),
        format: expected_format.to_owned(),
        file: entry.file,
        unpacked_size: entry.unpacked_size,
        unpacked_sha256: entry.unpacked_sha256,
    }))
}

/// Extracts a gzip-packed speech model package from a fetched manifest.
/// An entry without `unpackedSize` (> 0), valid `unpackedSha256`, valid `CdnFile`,
/// or with another `format` counts as not available (`None`).
pub(crate) fn extract_packed_speech_model(
    manifest: &SchemesManifest,
    id: &str,
    expected_format: &str,
) -> Option<SpeechModelPackage> {
    let entry = manifest.models.get(id)?;
    let unpacked_size = entry.unpacked_size.filter(|&size| size > 0)?;
    let unpacked_sha256 = entry
        .unpacked_sha256
        .as_deref()
        .filter(|sha| parse_sha256_hex(sha).is_some())?;
    if entry.format.as_deref() != Some(expected_format)
        || entry.version.trim().is_empty()
        || entry.file.request().is_err()
    {
        return None;
    }
    Some(SpeechModelPackage {
        version: entry.version.trim().to_owned(),
        file_name: entry.file_name.trim().to_owned(),
        format: expected_format.to_owned(),
        file: entry.file.clone(),
        unpacked_size: Some(unpacked_size),
        unpacked_sha256: Some(unpacked_sha256.to_ascii_lowercase()),
    })
}

pub(crate) async fn git_package(repo_url: &str) -> Result<RemotePackage, String> {
    find(|mut manifest| {
        let entry = manifest.git.remove(repo_url)?;
        package(entry.version, entry.source, entry.file)
    })
    .await
}

/// The CDN copy of a fixed upstream archive that an add-on depends on.
pub(crate) async fn mirror(upstream: &str) -> Result<CdnFile, String> {
    find(|mut manifest| manifest.mirrors.remove(upstream)).await
}

/// Download sizes in bytes for schemes, add-ons (including Wanxiang base) and recommended Git schemes.
pub async fn scheme_download_sizes() -> Result<BTreeMap<String, u64>, String> {
    let manifest = schemes_manifest().await?;
    Ok(extract_scheme_download_sizes(&manifest))
}

fn extract_scheme_download_sizes(manifest: &SchemesManifest) -> BTreeMap<String, u64> {
    let mut sizes = BTreeMap::new();
    for (key, entry) in &manifest.schemes {
        if let Some(size) = entry.file.size.filter(|&size| size > 0) {
            sizes.insert(key.clone(), size);
        }
    }
    if let Some(size) = manifest
        .addons
        .wanxiang
        .as_ref()
        .and_then(|entry| entry.variants.get("base"))
        .and_then(|file| file.size)
        .filter(|&size| size > 0)
    {
        sizes.insert(crate::wanxiang::SCHEMA_ID.to_owned(), size);
    }
    let librime_version = keytao_core::librime_runtime_version();
    for (key, entry) in &manifest.addons.entries {
        // `<id>@<librime>` entries count only for the librime of this App.
        let id = key.split_once('@').map_or(key.as_str(), |(id, _)| id);
        if addon_manifest_key(id, librime_version.as_deref()).as_ref() != Ok(key) {
            continue;
        }
        if let Some(size) = entry.file.size.filter(|&size| size > 0) {
            sizes.entry(id.to_owned()).or_insert(size);
        }
    }
    for (key, repo) in crate::packages::git_import::recommended_scheme_repos() {
        if let Some(size) = manifest
            .git
            .get(repo)
            .and_then(|entry| entry.file.size)
            .filter(|&size| size > 0)
        {
            sizes.insert(key.to_owned(), size);
        }
    }
    sizes
}

#[cfg(test)]
#[path = "cdn_tests.rs"]
pub(crate) mod tests;
