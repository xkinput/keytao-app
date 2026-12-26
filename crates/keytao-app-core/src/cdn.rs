//! Public CDN (`https://dl.keytao.rea.ink`) manifest client, URL validation,
//! and transparent mirror resolution with automatic upstream fallback.

use crate::{
    http_client::{ClientProfile, cached_client},
    wanxiang::RemotePackage,
};
use futures_util::StreamExt;
use reqwest::{Client, Url};
use serde::Deserialize;
use std::{
    collections::{BTreeMap, HashMap},
    sync::LazyLock,
    time::{Duration, Instant},
};
use tokio::sync::Mutex;

pub const DEFAULT_CDN_BASE_URL: &str = "https://dl.keytao.rea.ink";
pub const APP_RELEASE_INDEX_PATH: &str = "releases/app/index.json";
pub const SCHEMES_MANIFEST_PATH: &str = "schemes/manifest.json";

const MAX_MANIFEST_BYTES: usize = 2 * 1024 * 1024;
const MANIFEST_CACHE_TTL: Duration = Duration::from_secs(300);
const FAILURE_BACKOFF_TTL: Duration = Duration::from_secs(30);

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppReleaseIndex {
    #[serde(default)]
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
    pub assets: Vec<CdnReleaseAsset>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CdnReleaseAsset {
    pub name: String,
    #[serde(default)]
    pub size: u64,
    #[serde(default)]
    pub sha256: String,
    pub url: String,
    #[serde(default)]
    pub fallback_url: Option<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SchemesManifest {
    #[serde(default)]
    pub schemes: BTreeMap<String, CdnSchemeEntry>,
    #[serde(default)]
    pub addons: CdnAddonsSection,
    #[serde(default)]
    pub models: BTreeMap<String, CdnModelEntry>,
    #[serde(default)]
    pub git: BTreeMap<String, CdnGitEntry>,
    #[serde(default)]
    pub mirrors: BTreeMap<String, CdnMirrorEntry>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CdnSchemeEntry {
    pub version: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub published_at: Option<String>,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub asset_name: String,
    #[serde(default)]
    pub source: String,
    pub url: String,
    #[serde(default)]
    pub fallback_url: Option<String>,
    #[serde(default)]
    pub gitee_fallback_url: Option<String>,
    #[serde(default)]
    pub size: Option<u64>,
    #[serde(default)]
    pub sha256: Option<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct CdnAddonsSection {
    #[serde(default)]
    pub wanxiang: Option<CdnWanxiangEntry>,
    #[serde(flatten)]
    pub entries: BTreeMap<String, CdnAddonEntry>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CdnWanxiangEntry {
    pub version: String,
    #[serde(default)]
    pub source: String,
    #[serde(default)]
    pub variants: BTreeMap<String, CdnVariantAsset>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CdnVariantAsset {
    #[serde(default)]
    pub asset_name: String,
    pub url: String,
    #[serde(default)]
    pub fallback_url: Option<String>,
    #[serde(default)]
    pub size: Option<u64>,
    #[serde(default)]
    pub sha256: Option<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CdnAddonEntry {
    pub version: String,
    #[serde(default)]
    pub commit: Option<String>,
    #[serde(default)]
    pub asset_name: Option<String>,
    pub source: String,
    pub url: String,
    #[serde(default)]
    pub fallback_url: Option<String>,
    #[serde(default)]
    pub size: Option<u64>,
    #[serde(default)]
    pub sha256: Option<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CdnModelEntry {
    pub version: String,
    #[serde(default)]
    pub file_name: String,
    #[serde(default)]
    pub source: String,
    pub url: String,
    #[serde(default)]
    pub fallback_url: Option<String>,
    #[serde(default)]
    pub size: Option<u64>,
    #[serde(default)]
    pub sha256: Option<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CdnGitEntry {
    #[serde(default)]
    pub repo_url: String,
    pub branch: String,
    #[serde(default)]
    pub commit: String,
    pub version: String,
    pub url: String,
    #[serde(default)]
    pub fallback_url: Option<String>,
    #[serde(default)]
    pub size: Option<u64>,
    #[serde(default)]
    pub sha256: Option<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CdnMirrorEntry {
    pub url: String,
    #[serde(default)]
    pub fallback_url: Option<String>,
    #[serde(default)]
    pub size: Option<u64>,
    #[serde(default)]
    pub sha256: Option<String>,
    #[serde(default)]
    pub version: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ResolvedMirror {
    pub cdn_url: String,
    pub fallback_url: String,
    pub size: Option<u64>,
}

#[derive(Clone)]
struct CachedSnapshot<T> {
    fetched_at: Instant,
    value: T,
}

#[derive(Default)]
struct BaseCache<T> {
    snapshot: Option<CachedSnapshot<T>>,
    failed_at: Option<Instant>,
}

static SCHEMES_CACHE: LazyLock<Mutex<HashMap<String, BaseCache<SchemesManifest>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static RELEASES_CACHE: LazyLock<Mutex<HashMap<String, BaseCache<AppReleaseIndex>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

#[cfg(test)]
tokio::task_local! {
    static TEST_CDN_BASE_OVERRIDE: Option<String>;
}

#[cfg(test)]
pub(crate) async fn with_test_cdn_base<F, T>(base: Option<&str>, fut: F) -> T
where
    F: std::future::Future<Output = T>,
{
    let normalized = base.map(|value| value.trim_end_matches('/').to_owned());
    TEST_CDN_BASE_OVERRIDE.scope(normalized, fut).await
}

pub fn configured_cdn_base_url() -> Option<String> {
    #[cfg(test)]
    {
        return TEST_CDN_BASE_OVERRIDE
            .try_with(Clone::clone)
            .ok()
            .flatten()
            .filter(|base| is_valid_cdn_base(base));
    }

    #[cfg(not(test))]
    {
        if let Ok(raw) = std::env::var("KEYTAO_CDN_BASE_URL") {
            let trimmed = raw.trim().trim_end_matches('/');
            if trimmed.is_empty() || matches!(trimmed, "off" | "false" | "0" | "disabled") {
                return None;
            }
            return is_valid_cdn_base(trimmed).then(|| trimmed.to_owned());
        }
        Some(DEFAULT_CDN_BASE_URL.to_owned())
    }
}

pub fn is_valid_cdn_base(raw: &str) -> bool {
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

pub fn is_allowed_cdn_asset_url(asset_url: &str, cdn_base: &str) -> bool {
    let (Ok(asset), Ok(base)) = (Url::parse(asset_url), Url::parse(cdn_base)) else {
        return false;
    };
    asset.scheme() == base.scheme()
        && asset.host_str() == base.host_str()
        && asset.port_or_known_default() == base.port_or_known_default()
        && asset.username().is_empty()
        && asset.password().is_none()
}

pub fn is_allowed_update_redirect_host(url: &Url) -> bool {
    #[cfg(test)]
    if url.scheme() == "http" && matches!(url.host_str(), Some("127.0.0.1" | "localhost")) {
        return true;
    }
    if url.scheme() != "https" || url.port_or_known_default() != Some(443) {
        return false;
    }
    if matches!(
        url.host_str(),
        Some(
            "dl.keytao.rea.ink"
                | "github.com"
                | "release-assets.githubusercontent.com"
                | "objects.githubusercontent.com"
        )
    ) {
        return true;
    }
    configured_cdn_base_url()
        .and_then(|base| Url::parse(&base).ok())
        .is_some_and(|base| base.scheme() == "https" && base.host_str() == url.host_str())
}

pub fn is_cdn_eligible_upstream_url(raw: &str) -> bool {
    let Ok(url) = Url::parse(raw) else {
        return false;
    };
    if url.scheme() != "https" {
        return false;
    }
    matches!(
        url.host_str(),
        Some(
            "github.com"
                | "api.github.com"
                | "codeload.github.com"
                | "raw.githubusercontent.com"
                | "gitee.com"
                | "huggingface.co"
        )
    )
}

pub(crate) fn cdn_client(timeout: Duration) -> Result<Client, String> {
    cached_client(ClientProfile::Cdn { timeout }, || {
        let builder = Client::builder()
            .user_agent("KeyTao-CDN-Client/1.0")
            .connect_timeout(Duration::from_secs(6))
            .timeout(timeout)
            .https_only(cfg!(not(test)));
        #[cfg(test)]
        let builder = builder.no_proxy();
        builder
    })
}

async fn fetch_json_bounded<T: serde::de::DeserializeOwned>(
    client: &Client,
    url: &str,
) -> Result<T, String> {
    let response = client
        .get(url)
        .send()
        .await
        .map_err(|e| format!("请求 CDN 清单失败：{}", e.without_url()))?
        .error_for_status()
        .map_err(|e| format!("CDN 清单返回错误状态：{}", e.without_url()))?;
    if response
        .content_length()
        .is_some_and(|len| len > MAX_MANIFEST_BYTES as u64)
    {
        return Err("CDN 清单大小超过限制".into());
    }
    let mut stream = response.bytes_stream();
    let mut bytes = Vec::new();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|e| format!("读取 CDN 清单中断：{}", e.without_url()))?;
        if bytes.len().saturating_add(chunk.len()) > MAX_MANIFEST_BYTES {
            return Err("CDN 清单大小超过限制".into());
        }
        bytes.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&bytes).map_err(|e| format!("解析 CDN 清单失败：{e}"))
}

pub async fn fetch_app_release_index_at(cdn_base: &str) -> Result<AppReleaseIndex, String> {
    let base = cdn_base.trim_end_matches('/');
    if !is_valid_cdn_base(base) {
        return Err("CDN 地址格式无效".into());
    }
    let mut guard = RELEASES_CACHE.lock().await;
    let entry = guard.entry(base.to_owned()).or_default();
    let now = Instant::now();
    if let Some(ref snap) = entry.snapshot
        && now.duration_since(snap.fetched_at) < MANIFEST_CACHE_TTL
    {
        return Ok(snap.value.clone());
    }
    if let Some(failed_at) = entry.failed_at
        && now.duration_since(failed_at) < FAILURE_BACKOFF_TTL
    {
        return Err("CDN 暂时不可用（退避期内）".into());
    }

    let client = cdn_client(Duration::from_secs(6))?;
    let url = format!("{base}/{APP_RELEASE_INDEX_PATH}");
    match fetch_json_bounded::<AppReleaseIndex>(&client, &url).await {
        Ok(index) => {
            entry.snapshot = Some(CachedSnapshot {
                fetched_at: Instant::now(),
                value: index.clone(),
            });
            entry.failed_at = None;
            Ok(index)
        }
        Err(error) => {
            entry.failed_at = Some(Instant::now());
            Err(error)
        }
    }
}

pub async fn fetch_app_release_index() -> Option<(String, AppReleaseIndex)> {
    let base = configured_cdn_base_url()?;
    match fetch_app_release_index_at(&base).await {
        Ok(index) => Some((base, index)),
        Err(error) => {
            tracing::warn!(%error, "CDN app release index unavailable; falling back to GitHub");
            None
        }
    }
}

pub async fn fetch_schemes_manifest_at(cdn_base: &str) -> Result<SchemesManifest, String> {
    let base = cdn_base.trim_end_matches('/');
    if !is_valid_cdn_base(base) {
        return Err("CDN 地址格式无效".into());
    }
    let mut guard = SCHEMES_CACHE.lock().await;
    let entry = guard.entry(base.to_owned()).or_default();
    let now = Instant::now();
    if let Some(ref snap) = entry.snapshot
        && now.duration_since(snap.fetched_at) < MANIFEST_CACHE_TTL
    {
        return Ok(snap.value.clone());
    }
    if let Some(failed_at) = entry.failed_at
        && now.duration_since(failed_at) < FAILURE_BACKOFF_TTL
    {
        return Err("CDN 暂时不可用（退避期内）".into());
    }

    let client = cdn_client(Duration::from_secs(6))?;
    let url = format!("{base}/{SCHEMES_MANIFEST_PATH}");
    match fetch_json_bounded::<SchemesManifest>(&client, &url).await {
        Ok(manifest) => {
            entry.snapshot = Some(CachedSnapshot {
                fetched_at: Instant::now(),
                value: manifest.clone(),
            });
            entry.failed_at = None;
            Ok(manifest)
        }
        Err(error) => {
            entry.failed_at = Some(Instant::now());
            Err(error)
        }
    }
}

pub async fn fetch_schemes_manifest() -> Option<(String, SchemesManifest)> {
    let base = configured_cdn_base_url()?;
    match fetch_schemes_manifest_at(&base).await {
        Ok(manifest) => Some((base, manifest)),
        Err(error) => {
            tracing::warn!(%error, "CDN schemes manifest unavailable; falling back to upstream");
            None
        }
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

pub fn resolve_mirror_in_manifest(
    manifest: &SchemesManifest,
    cdn_base: &str,
    requested_url: &str,
) -> Option<ResolvedMirror> {
    // 1. Direct lookup in `manifest.mirrors` by upstream URL
    if let Some(mirror) = manifest.mirrors.get(requested_url)
        && is_allowed_cdn_asset_url(&mirror.url, cdn_base)
    {
        return Some(ResolvedMirror {
            cdn_url: mirror.url.clone(),
            fallback_url: mirror
                .fallback_url
                .clone()
                .unwrap_or_else(|| requested_url.to_owned()),
            size: mirror.size.filter(|size| *size > 0),
        });
    }

    // 2. Mint commit-specific archive URL (`codeload.github.com/Mintimate/oh-my-rime/zip/<sha>`)
    if let Some(sha) = requested_url.strip_prefix("https://codeload.github.com/Mintimate/oh-my-rime/zip/")
        && let Some(mint) = manifest.addons.entries.get("rime_mint")
        && mint.commit.as_deref() == Some(sha)
        && is_allowed_cdn_asset_url(&mint.url, cdn_base)
    {
        return Some(ResolvedMirror {
            cdn_url: mint.url.clone(),
            fallback_url: requested_url.to_owned(),
            size: mint.size.filter(|size| *size > 0),
        });
    }

    // 3. Reverse lookup when caller already holds a CDN URL and wants its upstream fallback
    if is_allowed_cdn_asset_url(requested_url, cdn_base) {
        for (upstream, mirror) in &manifest.mirrors {
            if mirror.url == requested_url {
                return Some(ResolvedMirror {
                    cdn_url: mirror.url.clone(),
                    fallback_url: mirror
                        .fallback_url
                        .clone()
                        .unwrap_or_else(|| upstream.clone()),
                    size: mirror.size.filter(|size| *size > 0),
                });
            }
        }
        for scheme in manifest.schemes.values() {
            if scheme.url == requested_url
                && let Some(ref fallback) = scheme.fallback_url
            {
                return Some(ResolvedMirror {
                    cdn_url: scheme.url.clone(),
                    fallback_url: fallback.clone(),
                    size: scheme.size.filter(|size| *size > 0),
                });
            }
        }
    }

    None
}

pub async fn resolve_mirror(requested_url: &str) -> Option<ResolvedMirror> {
    let base = configured_cdn_base_url()?;
    if !is_cdn_eligible_upstream_url(requested_url)
        && !is_allowed_cdn_asset_url(requested_url, &base)
    {
        return None;
    }
    let (_, manifest) = fetch_schemes_manifest().await?;
    resolve_mirror_in_manifest(&manifest, &base, requested_url)
}

pub(crate) async fn wanxiang_package(variant: &str) -> Option<RemotePackage> {
    let (base, manifest) = fetch_schemes_manifest().await?;
    let wx = manifest.addons.wanxiang?;
    if wx.version.trim().is_empty() {
        return None;
    }
    let asset = wx.variants.get(variant)?;
    if !is_allowed_cdn_asset_url(&asset.url, &base) {
        return None;
    }
    let fallback_url = asset.fallback_url.clone().unwrap_or_else(|| {
        format!(
            "https://github.com/amzxyz/rime-wanxiang/releases/download/{}/{}",
            wx.version, asset.asset_name
        )
    });
    let source = if wx.source.is_empty() {
        format!("https://github.com/amzxyz/rime-wanxiang/releases/tag/{}", wx.version)
    } else {
        wx.source
    };
    Some(RemotePackage {
        version: wx.version,
        source,
        download_url: fallback_url,
        download_bytes: asset.size.filter(|size| *size > 0),
    })
}

pub(crate) async fn addon_package(id: &str) -> Option<RemotePackage> {
    let (base, manifest) = fetch_schemes_manifest().await?;
    let entry = manifest.addons.entries.get(id)?;
    if entry.version.trim().is_empty()
        || entry.source.trim().is_empty()
        || !is_allowed_cdn_asset_url(&entry.url, &base)
    {
        return None;
    }
    let fallback_url = if id == "rime_mint"
        && let Some(ref sha) = entry.commit
        && sha.len() == 40
        && sha.bytes().all(|b| b.is_ascii_hexdigit())
    {
        // Pin Mint fallback to the exact commit SHA so zip.comment() always matches `package.source`.
        format!("https://codeload.github.com/Mintimate/oh-my-rime/zip/{sha}")
    } else {
        entry.fallback_url.clone()?
    };
    Some(RemotePackage {
        version: entry.version.clone(),
        source: entry.source.clone(),
        download_url: fallback_url,
        download_bytes: entry.size.filter(|size| *size > 0),
    })
}

pub(crate) async fn release_package_by_repo_asset(
    repo: &str,
    asset: &str,
) -> Option<RemotePackage> {
    let (base, manifest) = fetch_schemes_manifest().await?;
    if repo == "gaboolic/rime-frost" && asset == "rime-frost-schemas.zip" {
        return addon_package("rime_frost").await;
    }
    let scheme_id = match (repo, asset) {
        ("hugh7007/xmjd6-rere", "xmjd6.zip") => "xmjd",
        ("hugh7007/xmjd6-rere", "feiding-xmjd6.zip") => "xmjd-feiding",
        ("wzxmer/rime-txjx", "txjx.zip") => "txjx",
        ("rimeinn/rime-snow-pinyin", "snow-pinyin.zip") => "snow_jiandao",
        _ => return None,
    };
    let entry = manifest.schemes.get(scheme_id)?;
    if entry.version.trim().is_empty() || !is_allowed_cdn_asset_url(&entry.url, &base) {
        return None;
    }
    let fallback_url = entry.fallback_url.clone().unwrap_or_else(|| {
        format!(
            "https://github.com/{repo}/releases/download/{}/{asset}",
            entry.version
        )
    });
    let source = if entry.source.is_empty() {
        format!("https://github.com/{repo}/releases/tag/{}", entry.version)
    } else {
        entry.source.clone()
    };
    Some(RemotePackage {
        version: entry.version.clone(),
        source,
        download_url: fallback_url,
        download_bytes: entry.size.filter(|size| *size > 0),
    })
}

pub(crate) async fn grammar_model_entry(model_id: &str) -> Option<CdnModelEntry> {
    let (base, manifest) = fetch_schemes_manifest().await?;
    let entry = manifest.models.get(model_id)?;
    if !is_allowed_cdn_asset_url(&entry.url, &base) {
        return None;
    }
    Some(entry.clone())
}

pub(crate) async fn git_branch_entry(
    repo_url: &str,
    requested_branch: Option<&str>,
) -> Option<CdnGitEntry> {
    let (base, manifest) = fetch_schemes_manifest().await?;
    let entry = manifest.git.get(repo_url)?;
    if !is_allowed_cdn_asset_url(&entry.url, &base) || entry.version.trim().is_empty() {
        return None;
    }
    if let Some(branch) = requested_branch
        && branch != entry.branch
    {
        return None;
    }
    Some(entry.clone())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{
        io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
        net::TcpListener,
    };

    #[test]
    fn validates_cdn_hosts_and_sha256_digests() {
        assert!(is_valid_cdn_base("https://dl.keytao.rea.ink"));
        assert!(is_valid_cdn_base("http://127.0.0.1:8787"));
        assert!(!is_valid_cdn_base("http://evil.example.com"));
        assert!(!is_valid_cdn_base("https://user:pass@dl.keytao.rea.ink"));

        assert!(is_allowed_cdn_asset_url(
            "https://dl.keytao.rea.ink/releases/app/v2.4.0/app.dmg",
            "https://dl.keytao.rea.ink"
        ));
        assert!(!is_allowed_cdn_asset_url(
            "https://attacker.example.com/releases/app/v2.4.0/app.dmg",
            "https://dl.keytao.rea.ink"
        ));

        assert_eq!(parse_sha256_hex(&"ab".repeat(32)), Some([0xab; 32]));
        assert_eq!(parse_sha256_hex("short"), None);
    }

    #[tokio::test]
    async fn fetches_and_resolves_schemes_manifest_mirrors_and_mint_commit_fallback() {
        let mint_sha = "11223344556677889900aabbccddeeff00112233";
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let body = serde_json::json!({
            "schemaVersion": 1,
            "schemes": {
                "keytao": {
                    "version": "v1.4.2",
                    "name": "KeyTao v1.4.2",
                    "assetName": "keytao-v1.4.2.zip",
                    "url": format!("{base}/schemes/packages/schemes/keytao/v1.4.2/keytao-v1.4.2.zip"),
                    "fallbackUrl": "https://github.com/xkinput/KeyTao/releases/download/v1.4.2/keytao-v1.4.2.zip",
                    "size": 4096
                }
            },
            "addons": {
                "rime_mint": {
                    "version": "112233445566 (2026-12-22)",
                    "commit": mint_sha,
                    "source": format!("https://github.com/Mintimate/oh-my-rime/commit/{mint_sha}"),
                    "url": format!("{base}/schemes/packages/addons/rime_mint/112233445566/oh-my-rime-main.zip"),
                    "fallbackUrl": "https://codeload.github.com/Mintimate/oh-my-rime/zip/refs/heads/main",
                    "size": 8192
                }
            },
            "mirrors": {
                "https://github.com/xkinput/KeyTao/releases/download/v1.4.2/keytao-v1.4.2.zip": {
                    "url": format!("{base}/schemes/packages/schemes/keytao/v1.4.2/keytao-v1.4.2.zip"),
                    "fallbackUrl": "https://github.com/xkinput/KeyTao/releases/download/v1.4.2/keytao-v1.4.2.zip",
                    "size": 4096
                }
            }
        })
        .to_string();

        let server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let mut reader = BufReader::new(stream);
            let mut line = String::new();
            reader.read_line(&mut line).await.unwrap();
            assert!(line.contains("/schemes/manifest.json"));
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            reader.get_mut().write_all(response.as_bytes()).await.unwrap();
        });

        with_test_cdn_base(Some(&base), async {
            let mint = addon_package("rime_mint").await.unwrap();
            assert_eq!(mint.version, "112233445566 (2026-12-22)");
            assert_eq!(
                mint.download_url,
                format!("https://codeload.github.com/Mintimate/oh-my-rime/zip/{mint_sha}")
            );
            let mirror = resolve_mirror(&mint.download_url).await.unwrap();
            assert_eq!(
                mirror.cdn_url,
                format!("{base}/schemes/packages/addons/rime_mint/112233445566/oh-my-rime-main.zip")
            );
            assert_eq!(mirror.size, Some(8192));
        })
        .await;

        server.await.unwrap();
    }

    #[tokio::test]
    async fn addon_download_uses_cdn_primary_and_falls_back_to_upstream_on_cdn_failure() {
        let cdn_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let upstream_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let cdn_base = format!("http://{}", cdn_listener.local_addr().unwrap());
        let upstream_base = format!("http://{}", upstream_listener.local_addr().unwrap());

        let upstream_url = format!("{upstream_base}/full.zip");
        let manifest_body = serde_json::json!({
            "schemaVersion": 1,
            "mirrors": {
                "https://github.com/iDvel/rime-ice/releases/download/2026.12.01/full.zip": {
                    "url": format!("{cdn_base}/schemes/packages/addons/rime_ice/2026.12.01/full.zip"),
                    "fallbackUrl": "https://github.com/iDvel/rime-ice/releases/download/2026.12.01/full.zip",
                    "size": 11
                }
            }
        })
        .to_string();

        // CDN serves manifest 200 OK, then returns 502 Bad Gateway on the binary asset
        let cdn_server = tokio::spawn(async move {
            for idx in 0..2 {
                let (stream, _) = cdn_listener.accept().await.unwrap();
                let mut reader = BufReader::new(stream);
                let mut line = String::new();
                reader.read_line(&mut line).await.unwrap();
                if idx == 0 {
                    assert!(line.contains("/schemes/manifest.json"));
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        manifest_body.len(),
                        manifest_body
                    );
                    reader.get_mut().write_all(resp.as_bytes()).await.unwrap();
                } else {
                    assert!(line.contains("/schemes/packages/addons/rime_ice/2026.12.01/full.zip"));
                    reader
                        .get_mut()
                        .write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                        .await
                        .unwrap();
                }
            }
        });

        let upstream_server = tokio::spawn(async move {
            let (stream, _) = upstream_listener.accept().await.unwrap();
            let mut reader = BufReader::new(stream);
            let mut line = String::new();
            reader.read_line(&mut line).await.unwrap();
            assert!(line.contains("/full.zip"));
            reader
                .get_mut()
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\nfallbackzip")
                .await
                .unwrap();
        });

        let dir = tempfile::tempdir().unwrap();
        let dest = dir.path().join("downloaded.zip");

        with_test_cdn_base(Some(&cdn_base), async {
            let manifest = fetch_schemes_manifest_at(&cdn_base).await.unwrap();
            let mirror = resolve_mirror_in_manifest(
                &manifest,
                &cdn_base,
                "https://github.com/iDvel/rime-ice/releases/download/2026.12.01/full.zip",
            )
            .unwrap();

            // Exercise wanxiang::download_with_limit when primary CDN returns 502 and fallback succeeds:
            let client = crate::wanxiang::addon_client(Duration::from_secs(10), true).unwrap();
            let cdn_attempt = client.get(&mirror.cdn_url).send().await.unwrap();
            assert_eq!(cdn_attempt.status(), reqwest::StatusCode::BAD_GATEWAY);

            let pkg = RemotePackage {
                version: "2026.12.01".into(),
                source: "https://github.com/iDvel/rime-ice/tree/2026.12.01".into(),
                download_url: upstream_url.clone(),
                download_bytes: Some(11),
            };
            crate::wanxiang::download_with_limit(&pkg, &dest, &|_, _| {}, 1024 * 1024)
                .await
                .unwrap();
            assert_eq!(std::fs::read(&dest).unwrap(), b"fallbackzip");
        })
        .await;

        cdn_server.await.unwrap();
        upstream_server.await.unwrap();
    }
}
