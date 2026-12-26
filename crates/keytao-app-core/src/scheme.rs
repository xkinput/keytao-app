use crate::{
    Core, CoreError,
    http_client::{ClientProfile, cached_client},
    packages::git_import::{ApiResult, fetch_api_json, pick_release_asset},
    scheme_types::*,
};
use reqwest::StatusCode;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::path::PathBuf;

const KEYTAO_GITHUB_API: &str = "https://api.github.com/repos/xkinput/KeyTao/releases/latest";
const KEYTAO_GITEE_API: &str = "https://gitee.com/api/v5/repos/xkinput/KeyTao/releases/latest";
const KEYDO_RELEASES_API: &str =
    "https://api.github.com/repos/pingshunhuangalex/rime-keydo/releases?per_page=10";

#[derive(Serialize, Deserialize, Clone)]
struct ReleaseCache {
    cached_at: u64,
    release: ReleaseInfo,
}

pub fn build_client(core: &Core) -> Result<reqwest::Client, String> {
    build_client_with_redirects(core, true)
}

pub(crate) fn build_client_with_redirects(
    core: &Core,
    follow_redirects: bool,
) -> Result<reqwest::Client, String> {
    let version = &core.env().app_version;
    let profile = ClientProfile::App {
        version: version.clone(),
        follow_redirects,
    };
    cached_client(profile, || {
        let builder = reqwest::Client::builder()
            .user_agent(format!("keytao-app/{version}"))
            .connect_timeout(std::time::Duration::from_secs(8));
        // Loopback HTTP fixtures must bypass the host's system proxy.
        #[cfg(test)]
        let builder = builder.no_proxy();
        if follow_redirects {
            builder
        } else {
            builder.redirect(reqwest::redirect::Policy::none())
        }
    })
}

async fn release_json(client: &reqwest::Client, url: &str, fallback: &str) -> Result<Value, String> {
    match fetch_api_json(client, url)
        .await
        .map_err(|error| error.to_string())?
    {
        ApiResult::Json(value) => Ok(value),
        ApiResult::NotFound => Err(format!("{fallback}，HTTP {}", StatusCode::NOT_FOUND)),
        ApiResult::RateLimited => Err(format!("{fallback}，HTTP {}", StatusCode::FORBIDDEN)),
    }
}

fn keytao_release_info(github: Option<&Value>, gitee: Option<&Value>) -> Option<ReleaseInfo> {
    fn platform_release(json: &Value) -> Option<PlatformRelease> {
        let tag = json["tag_name"].as_str()?.trim();
        if tag.is_empty() {
            return None;
        }
        let asset_name = format!("keytao-{tag}.zip");
        if !json["assets"]
            .as_array()?
            .iter()
            .any(|asset| asset["name"].as_str() == Some(asset_name.as_str()))
        {
            return None;
        }
        let (url, _) = pick_release_asset(json, Some(&asset_name), "KeyTao", None)?;
        Some(PlatformRelease {
            version: tag.to_owned(),
            download_url: Some(url),
            download_urls: DownloadUrls {
                macos: None,
                windows: None,
                linux: None,
                android: None,
                ios: None,
            },
        })
    }

    let metadata = github.or(gitee)?;
    let github = github.and_then(platform_release);
    let gitee = gitee.and_then(platform_release);
    let version = gitee.as_ref().or(github.as_ref())?.version.clone();
    Some(ReleaseInfo {
        version,
        name: metadata["name"].as_str().unwrap_or_default().to_owned(),
        published_at: metadata["published_at"]
            .as_str()
            .or_else(|| metadata["created_at"].as_str())
            .unwrap_or_default()
            .to_owned(),
        body: metadata["body"].as_str().unwrap_or_default().to_owned(),
        github,
        gitee,
    })
}

pub async fn fetch_latest_release(core: &Core) -> Result<ReleaseInfo, CoreError> {
    fetch_latest_release_with(core, true).await
}

pub(crate) async fn fetch_latest_release_with(
    core: &Core,
    allow_stale: bool,
) -> Result<ReleaseInfo, CoreError> {
    let result: Result<_, String> = async {
        let t0 = std::time::Instant::now();
        tracing::info!("[fetch_latest_release] start");
        let cache_path = Some(core.env().cache_dir.join("release_cache.json"));

        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();

        // Check disk cache (5 min TTL).
        let cached: Option<ReleaseCache> = cache_path.as_ref().and_then(|p| {
            std::fs::read_to_string(p)
                .ok()
                .and_then(|s| serde_json::from_str::<ReleaseCache>(&s).ok())
        });
        if let Some(ref c) = cached {
            if now.saturating_sub(c.cached_at) < 300 {
                tracing::info!(
                    "[fetch_latest_release] cache hit, {}ms",
                    t0.elapsed().as_millis()
                );
                return Ok(c.release.clone());
            }
        }

        let fetched = async {
            if let Some((cdn_base, manifest)) = crate::cdn::fetch_schemes_manifest().await
                && let Some(entry) = manifest.schemes.get("keytao")
                && !entry.version.trim().is_empty()
                && crate::cdn::is_allowed_cdn_asset_url(&entry.url, &cdn_base)
            {
                let empty_urls = DownloadUrls {
                    macos: None,
                    windows: None,
                    linux: None,
                    android: None,
                    ios: None,
                };
                let github_url = entry.fallback_url.clone().unwrap_or_else(|| {
                    format!(
                        "https://github.com/xkinput/KeyTao/releases/download/{0}/keytao-{0}.zip",
                        entry.version
                    )
                });
                let gitee_url = entry.gitee_fallback_url.clone().unwrap_or_else(|| {
                    format!(
                        "https://gitee.com/xkinput/KeyTao/releases/download/{0}/keytao-{0}.zip",
                        entry.version
                    )
                });
                return Ok(ReleaseInfo {
                    version: entry.version.clone(),
                    name: if entry.name.is_empty() {
                        format!("KeyTao {}", entry.version)
                    } else {
                        entry.name.clone()
                    },
                    published_at: entry.published_at.clone().unwrap_or_default(),
                    body: entry.body.clone(),
                    github: Some(PlatformRelease {
                        version: entry.version.clone(),
                        download_url: Some(github_url),
                        download_urls: empty_urls.clone(),
                    }),
                    gitee: Some(PlatformRelease {
                        version: entry.version.clone(),
                        download_url: Some(gitee_url),
                        download_urls: empty_urls,
                    }),
                });
            }

            let client = build_client(core)?;
            let (github, gitee) = futures_util::future::join(
                release_json(&client, KEYTAO_GITHUB_API, "获取版本信息失败"),
                release_json(&client, KEYTAO_GITEE_API, "获取版本信息失败"),
            )
            .await;
            keytao_release_info(github.as_ref().ok(), gitee.as_ref().ok()).ok_or_else(|| {
                gitee.err()
                    .or(github.err())
                    .unwrap_or_else(|| "获取版本信息失败".into())
            })
        }
        .await;
        let info = match fetched {
            Ok(info) => info,
            Err(error) if allow_stale => return cached.map(|cache| cache.release).ok_or(error),
            Err(error) => return Err(error),
        };

        if let Some(path) = cache_path {
            if let Some(dir) = path.parent() {
                std::fs::create_dir_all(dir).ok();
            }
            let cache = ReleaseCache {
                cached_at: now,
                release: info.clone(),
            };
            serde_json::to_string(&cache)
                .ok()
                .and_then(|s| std::fs::write(&path, s).ok());
        }

        tracing::info!(
            "[fetch_latest_release] done in {}ms",
            t0.elapsed().as_millis()
        );
        Ok(info)
    }
    .await;
    result.map_err(CoreError::Other)
}

pub async fn api_error_message(response: reqwest::Response, fallback: &str) -> String {
    let status = response.status();
    let text = response.text().await.unwrap_or_default();
    if let Ok(value) = serde_json::from_str::<serde_json::Value>(&text) {
        if let Some(error) = value.get("error").and_then(|v| v.as_str()) {
            return error.to_string();
        }
        if let Some(message) = value.get("message").and_then(|v| v.as_str()) {
            return message.to_string();
        }
    }
    let trimmed = text.trim();
    if trimmed.is_empty() {
        format!("{fallback}，HTTP {status}")
    } else {
        format!("{fallback}，HTTP {status}: {trimmed}")
    }
}

pub fn is_local_scheme_key(scheme: &str) -> bool {
    scheme.strip_prefix("local-").is_some_and(|slug| {
        !slug.is_empty()
            && slug.len() <= 100
            && !slug.starts_with('-')
            && !slug.ends_with('-')
            && slug
                .bytes()
                .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
    })
}

pub(crate) const BUILTIN_SCHEMES: &[&str] =
    &["keytao", "xmjd", "xmjd-feiding", "txjx", "keydo", "snow_jiandao"];

pub fn validate_scheme_key(scheme: &str) -> Result<&str, String> {
    if BUILTIN_SCHEMES.contains(&scheme) || is_local_scheme_key(scheme) {
        Ok(scheme)
    } else {
        Err("不支持的方案".into())
    }
}

pub async fn fetch_scheme_release(
    core: &Core,
    scheme: String,
) -> Result<SchemeReleaseInfo, CoreError> {
    let result: Result<_, String> = async {
        let scheme = validate_scheme_key(scheme.trim())?;
        if is_local_scheme_key(scheme) {
            return Err("本地方案请重新导入".into());
        }
        let (repo, asset) = match scheme {
            "xmjd" => ("hugh7007/xmjd6-rere", "xmjd6.zip"),
            "xmjd-feiding" => ("hugh7007/xmjd6-rere", "feiding-xmjd6.zip"),
            "txjx" => ("wzxmer/rime-txjx", "txjx.zip"),
            crate::rime_snow::SCHEMA_ID => (crate::rime_snow::REPO, "snow-pinyin.zip"),
            "keydo" => return keydo_release(core).await,
            _ => return Err("不支持的方案".into()),
        };
        let package = if scheme == crate::rime_snow::SCHEMA_ID {
            crate::rime_snow::latest_package().await
        } else {
            crate::rime_frost::latest_release(repo, asset).await
        }?;
        Ok(SchemeReleaseInfo {
            scheme: scheme.into(),
            source_type: Some("github".into()),
            label: scheme.into(),
            version: package.version.clone(),
            name: package.version,
            published_at: None,
            download_url: package.download_url,
            asset_name: asset.into(),
        })
    }
    .await;
    result.map_err(CoreError::Other)
}

fn keydo_asset(list: &Value) -> Option<(String, String)> {
    let release = list.as_array()?.iter().find(|release| {
        release["prerelease"].as_bool() == Some(true) && release["draft"].as_bool() != Some(true)
    })?;
    let (url, tag) = pick_release_asset(release, Some("*.zip"), "rime-keydo", None)?;
    Some((url, tag?))
}

async fn keydo_release(core: &Core) -> Result<SchemeReleaseInfo, String> {
    if let Some((cdn_base, manifest)) = crate::cdn::fetch_schemes_manifest().await
        && let Some(entry) = manifest.schemes.get("keydo")
        && !entry.version.trim().is_empty()
        && crate::cdn::is_allowed_cdn_asset_url(&entry.url, &cdn_base)
    {
        let download_url = entry.fallback_url.clone().unwrap_or_else(|| entry.url.clone());
        let asset_name = if entry.asset_name.is_empty() {
            download_url.rsplit('/').next().unwrap_or_default().to_owned()
        } else {
            entry.asset_name.clone()
        };
        return Ok(SchemeReleaseInfo {
            scheme: "keydo".into(),
            source_type: Some("github".into()),
            label: "keydo".into(),
            version: entry.version.clone(),
            name: if entry.name.is_empty() {
                entry.version.clone()
            } else {
                entry.name.clone()
            },
            published_at: entry.published_at.clone(),
            download_url,
            asset_name,
        });
    }

    let client = build_client(core)?;
    // ponytail: one REST call per check (prereleases are invisible to /releases/latest); add a 5-min cache if rate-limit warnings appear
    let releases = release_json(&client, KEYDO_RELEASES_API, "获取方案版本失败").await?;
    let (download_url, version) = keydo_asset(&releases).ok_or("获取方案版本失败")?;
    let asset_name = download_url
        .rsplit('/')
        .next()
        .unwrap_or_default()
        .to_owned();
    Ok(SchemeReleaseInfo {
        scheme: "keydo".into(),
        source_type: Some("github".into()),
        label: "keydo".into(),
        version: version.clone(),
        name: version,
        published_at: None,
        download_url,
        asset_name,
    })
}

pub fn check_local_schema(core: &Core, dir: Option<PathBuf>) -> Result<LocalSchemaInfo, CoreError> {
    let Some(dir) = dir else {
        return Ok(LocalSchemaInfo {
            installed: false,
            deployed: false,
            build_available: false,
            version: None,
            schemas: vec![],
            deploy_warning: None,
        });
    };

    let shared = crate::deploy::deploy_shared_data_dir(core, &dir);
    let state = keytao_core::schema_install_state_with_shared(&dir, &shared);
    let build_available = state.deployed
        || keytao_core::isolated_ime_schema_state(&dir, &shared)
            .is_some_and(|build| build.deployed);
    let installed = state.installed
        || !core.lock_state().installed_packages.is_empty()
        || crate::addon_store::IDS.iter().any(|id| {
                    crate::package_store::PackageStore::new(core)
                        .checked_addon_path(id)
                        .is_ok_and(|path| path.is_dir())
                });
    let version = state
        .installed
        .then(|| {
            keytao_core::RuntimeDirs::resolve(&dir, &shared).ok()
                .and_then(|dirs| std::fs::read_to_string(dirs.user_data_dir.join("version.txt"))
                    .or_else(|_| std::fs::read_to_string(dirs.shared_data_dir.join("version.txt"))).ok())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        })
        .flatten();

    Ok(LocalSchemaInfo {
        installed,
        deployed: state.deployed,
        build_available,
        version,
        schemas: state.schemas,
        deploy_warning: keytao_core::deployment_warning_with_shared(&dir, &shared),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    struct NullSink;
    impl crate::EventSink for NullSink {
        fn emit(&self, _: crate::CoreEvent) {}
    }

    #[tokio::test]
    async fn shared_clients_reuse_one_tcp_connection_across_cores() {
        use tokio::{
            io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
            net::TcpListener,
        };

        let dir = tempfile::tempdir().unwrap();
        let mut env = crate::AppEnv {
            data_dir: dir.path().join("first"),
            cache_dir: dir.path().join("cache"),
            resource_dir: dir.path().join("resources"),
            app_version: "keep-alive-test".into(),
            platform: crate::Platform::MacOs,
        };
        let first = Core::new(env.clone(), std::sync::Arc::new(NullSink)).unwrap();
        env.data_dir = dir.path().join("second");
        let second = Core::new(env, std::sync::Arc::new(NullSink)).unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let serve = async {
            let (socket, _) = listener.accept().await.unwrap();
            let mut socket = BufReader::new(socket);
            let mut line = String::new();
            for request in ["GET /first HTTP/1.1\r\n", "GET /second HTTP/1.1\r\n"] {
                line.clear();
                socket.read_line(&mut line).await.unwrap();
                assert_eq!(line, request);
                loop {
                    line.clear();
                    assert_ne!(socket.read_line(&mut line).await.unwrap(), 0);
                    if line == "\r\n" {
                        break;
                    }
                }
                socket
                    .get_mut()
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
                    .await
                    .unwrap();
            }
        };
        let request = async {
            for (core, path) in [(&first, "first"), (&second, "second")] {
                let body = build_client(core)
                    .unwrap()
                    .get(format!("http://{address}/{path}"))
                    .send()
                    .await
                    .unwrap()
                    .text()
                    .await
                    .unwrap();
                assert_eq!(body, "ok");
            }
        };
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            tokio::join!(serve, request);
        })
        .await
        .expect("both requests must complete over the one accepted connection");
    }

    #[tokio::test]
    async fn stale_release_cache_survives_request_setup_failure() {
        let dir = tempfile::tempdir().unwrap();
        let core = Core::new(
            crate::AppEnv {
                data_dir: dir.path().join("state"),
                cache_dir: dir.path().to_owned(),
                resource_dir: dir.path().join("resources"),
                app_version: "invalid\nuser-agent".into(),
                platform: crate::Platform::MacOs,
            },
            std::sync::Arc::new(NullSink),
        )
        .unwrap();
        assert!(build_client(&core).is_err());
        let release = serde_json::json!({
            "version": "v1", "name": "release", "published_at": "date", "body": "notes",
            "github": null, "gitee": null,
        });
        let cache = serde_json::json!({
            "cached_at": 0, "release": release,
        });
        let path = dir.path().join("release_cache.json");
        let bytes = serde_json::to_vec(&cache).unwrap();
        std::fs::write(&path, &bytes).unwrap();
        let actual = fetch_latest_release(&core).await.unwrap();
        assert_eq!(serde_json::to_value(actual).unwrap(), release);
        assert_eq!(std::fs::read(path).unwrap(), bytes);
    }

    #[tokio::test]
    async fn fresh_release_cache_preserves_all_source_payloads_without_network() {
        let dir = tempfile::tempdir().unwrap();
        let core = Core::new(
            crate::AppEnv {
                data_dir: dir.path().join("state"),
                cache_dir: dir.path().to_owned(),
                resource_dir: dir.path().join("resources"),
                app_version: "test".into(),
                platform: crate::Platform::MacOs,
            },
            std::sync::Arc::new(NullSink),
        )
        .unwrap();
        let release = serde_json::json!({
            "version": "v1", "name": "release", "published_at": "date", "body": "notes",
            "github": { "version": "g1", "download_urls": {
                "macos": "github-mac", "windows": "github-win", "linux": null, "android": null, "ios": null
            } },
            "gitee": { "version": "g2", "download_urls": {
                "macos": null, "windows": null, "linux": "gitee-linux", "android": "gitee-android", "ios": "gitee-ios"
            } }
        });
        let cache = serde_json::json!({
            "etag": "legacy-etag", "cached_at": std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH).unwrap().as_secs(),
            "release": release,
        });
        let path = dir.path().join("release_cache.json");
        let bytes = serde_json::to_vec(&cache).unwrap();
        std::fs::write(&path, &bytes).unwrap();
        let actual = fetch_latest_release(&core).await.unwrap();
        assert_eq!(serde_json::to_value(actual).unwrap(), release);
        assert_eq!(std::fs::read(path).unwrap(), bytes);
    }

    #[test]
    fn keytao_release_info_picks_universal_zip_and_skips_source_archives() {
        let gitee = serde_json::json!({
            "tag_name": " v1.4.2 ",
            "name": "Gitee release",
            "created_at": "2026-12-01",
            "assets": [
                { "name": "v1.4.2.zip", "browser_download_url": "source-zip" },
                { "name": "v1.4.2.tar.gz", "browser_download_url": "source-tar" },
                { "name": "keytao-v1.4.2.zip", "browser_download_url": "universal-zip" }
            ]
        });
        let mut github = serde_json::json!({
            "tag_name": "v1.4.2",
            "name": "GitHub release",
            "published_at": "2026-12-02",
            "body": "Release notes",
            "assets": [
                { "name": "keytao-mac-v1.4.2.zip", "browser_download_url": "mac-zip" }
            ]
        });
        let info = keytao_release_info(None, Some(&gitee)).unwrap();
        assert_eq!(info.version, "v1.4.2");
        assert_eq!(info.name, "Gitee release");
        assert_eq!(info.published_at, "2026-12-01");
        let release = info.gitee.unwrap();
        assert_eq!(release.version, "v1.4.2");
        assert_eq!(release.download_url.as_deref(), Some("universal-zip"));

        let info = keytao_release_info(Some(&github), Some(&gitee)).unwrap();
        assert!(info.github.is_none());
        assert_eq!(info.name, "GitHub release");
        assert_eq!(info.published_at, "2026-12-02");
        assert_eq!(info.body, "Release notes");

        let source_archives = serde_json::json!({
            "tag_name": "v1.4.2",
            "assets": &gitee["assets"].as_array().unwrap()[..2],
        });
        assert!(keytao_release_info(Some(&github), Some(&source_archives)).is_none());
        github["assets"][0]["name"] = serde_json::json!("KeyTao-v1.4.2.zip");
        assert!(keytao_release_info(Some(&github), None).is_none());
    }

    #[test]
    fn keydo_asset_takes_first_prerelease_zip() {
        let releases = serde_json::json!([
            {
                "tag_name": "draft", "prerelease": true, "draft": true,
                "assets": [{ "name": "draft.zip", "browser_download_url": "draft-zip" }]
            },
            {
                "tag_name": "v1", "prerelease": false,
                "assets": [{ "name": "release.zip", "browser_download_url": "release-zip" }]
            },
            {
                "tag_name": "nightly", "prerelease": true, "draft": false,
                "assets": [
                    { "name": "notes.txt", "browser_download_url": "notes" },
                    { "name": "mac.zip", "browser_download_url": "mac-zip" },
                    { "name": "win.zip", "browser_download_url": "win-zip" }
                ]
            }
        ]);
        assert_eq!(
            keydo_asset(&releases),
            Some(("mac-zip".into(), "nightly".into()))
        );
        assert_eq!(keydo_asset(&serde_json::json!([])), None);
    }

    #[tokio::test]
    async fn scheme_release_rejects_unknown_without_network() {
        let dir = tempfile::tempdir().unwrap();
        let core = Core::new(
            crate::AppEnv {
                data_dir: dir.path().join("state"),
                cache_dir: dir.path().join("cache"),
                resource_dir: dir.path().join("resources"),
                app_version: "invalid\nuser-agent".into(),
                platform: crate::Platform::MacOs,
            },
            std::sync::Arc::new(NullSink),
        )
        .unwrap();
        for scheme in ["keytao", "foo"] {
            assert!(matches!(
                fetch_scheme_release(&core, scheme.into()).await,
                Err(CoreError::Other(message)) if message == "不支持的方案"
            ));
        }
    }
}
