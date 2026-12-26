use crate::{
    AppRuntime, Core, CoreError,
    http_client::{ClientProfile, cached_client},
    scheme_types::AppUpdateInfo,
};
use reqwest::{Client, Url, header::LOCATION, redirect::Policy};
use semver::Version;
use std::time::{Duration, Instant};

#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "macos")]
mod macos;
mod package;
#[cfg(windows)]
mod windows;
pub(crate) use package::{VerifiedPackage, prune_app_update_cache};
pub use package::{download_app_update, open_app_update_package};

const RELEASES: &str = "https://github.com/xkinput/keytao-app/releases";
const RELEASE_TAG: &str = "https://github.com/xkinput/keytao-app/releases/tag/";

fn parse_version(tag: &str) -> Option<Version> {
    let trimmed = tag
        .strip_prefix("exact-v")
        .or_else(|| tag.strip_prefix('v'))
        .unwrap_or(tag);
    Version::parse(trimmed).ok()
}

pub fn update_runtime(core: &Core) -> AppRuntime {
    let state = core.lock_state();
    let stored = match core.runtime() {
        AppRuntime::Flutter => state.app_update_runtime.as_deref(),
        AppRuntime::Exact => state.exact_update_runtime.as_deref(),
    };
    stored
        .and_then(AppRuntime::from_str_opt)
        .unwrap_or_else(|| core.runtime())
}

pub fn update_runtime_str(core: &Core) -> &'static str {
    update_runtime(core).as_str()
}

pub async fn set_app_update_runtime(core: &Core, runtime: &str) -> Result<(), CoreError> {
    let parsed = AppRuntime::from_str_opt(runtime)
        .ok_or_else(|| CoreError::Other(format!("不支持的更新架构渠道：{runtime}")))?;
    let _package = core.app_update_package.lock().await;
    let host = core.runtime();
    core.update_state(|state| match host {
        AppRuntime::Flutter => state.app_update_runtime = Some(parsed.as_str().to_owned()),
        AppRuntime::Exact => state.exact_update_runtime = Some(parsed.as_str().to_owned()),
    })
}

pub fn includes_prereleases(core: &Core) -> bool {
    let state = core.lock_state();
    let stored = match core.runtime() {
        AppRuntime::Flutter => state.app_update_prereleases,
        AppRuntime::Exact => state.exact_update_prereleases,
    };
    stored.unwrap_or_else(|| {
        parse_version(&core.env().app_version).is_some_and(|version| !version.pre.is_empty())
    })
}

pub fn update_channel_str(core: &Core) -> &'static str {
    if includes_prereleases(core) {
        "alpha"
    } else {
        "stable"
    }
}

pub async fn set_app_update_prereleases(core: &Core, enabled: bool) -> Result<(), CoreError> {
    let _package = core.app_update_package.lock().await;
    let host = core.runtime();
    core.update_state(|state| match host {
        AppRuntime::Flutter => state.app_update_prereleases = Some(enabled),
        AppRuntime::Exact => state.exact_update_prereleases = Some(enabled),
    })
}

/// Returns true when switching from `(current, current_runtime)` to `(latest, target_runtime)`
/// crosses client runtimes (Flutter <-> Exact) or crosses a SemVer major version boundary
/// (e.g., `2.x` <-> `6.x` or `2.x` -> `3.x`). Such transitions must not use one-click in-place
/// installation; the user must uninstall the existing version first.
pub(crate) fn update_requires_uninstall(
    current: &str,
    current_runtime: AppRuntime,
    target_runtime: AppRuntime,
    latest: &str,
) -> bool {
    if target_runtime != current_runtime {
        return true;
    }
    match (parse_version(current), parse_version(latest)) {
        (Some(cur), Some(lat)) => cur.major != lat.major,
        _ => false,
    }
}

/// Picks the highest-semver release (tag, html_url) for `target_runtime` & `include_prereleases`.
/// Returns `(version, tag_name, has_update, release_url)`.
/// Cross-runtime switches (e.g. Flutter -> Exact or Exact -> Flutter) always report `has_update = true`
/// when a valid release exists on the target track.
pub(crate) fn pick_update_for_runtime(
    current: &str,
    current_runtime: AppRuntime,
    target_runtime: AppRuntime,
    include_prereleases: bool,
    releases: &[(String, String)],
) -> (String, String, bool, String) {
    let best = releases
        .iter()
        .filter_map(|(tag, url)| {
            let v = target_runtime.parse_tag(tag)?;
            if !include_prereleases && !v.pre.is_empty() {
                return None;
            }
            Some((v, tag, url))
        })
        .max_by(|a, b| a.0.cmp(&b.0));
    let Some((latest, tag, url)) = best else {
        return (String::new(), String::new(), false, String::new());
    };
    let has_update = if target_runtime != current_runtime {
        true
    } else {
        parse_version(current).is_some_and(|cur| latest > cur)
    };
    (latest.to_string(), tag.clone(), has_update, url.clone())
}

#[cfg(test)]
pub(crate) fn pick_update(current: &str, releases: &[(String, String)]) -> (String, bool, String) {
    let (latest, _tag, has_update, url) =
        pick_update_for_runtime(current, AppRuntime::Flutter, AppRuntime::Flutter, true, releases);
    (latest, has_update, url)
}

async fn fetch_release_response(client: &Client, url: &str) -> Result<reqwest::Response, String> {
    client
        .get(url)
        .send()
        .await
        .and_then(reqwest::Response::error_for_status)
        .map_err(|error| error.to_string())
}

async fn fetch_stable_release(client: &Client, releases: &str) -> Result<Option<(String, String)>, String> {
    let response = fetch_release_response(client, &format!("{releases}/latest")).await?;
    let location = response
        .headers()
        .get(LOCATION)
        .filter(|_| response.status().is_redirection())
        .and_then(|value| value.to_str().ok())
        .ok_or("GitHub 未返回正式版发布地址")?;
    let url = Url::parse(&format!("{RELEASES}/latest"))
        .and_then(|base| base.join(location))
        .map_err(|_| "GitHub 正式版发布地址无效")?;
    let Some(tag) = url.as_str().strip_prefix(RELEASE_TAG) else {
        return Err("GitHub 正式版发布地址无效".into());
    };
    if AppRuntime::Flutter
        .parse_tag(tag)
        .is_some_and(|version| version.pre.is_empty())
    {
        return Ok(Some((tag.to_owned(), url.into())));
    }
    Ok(None)
}

async fn fetch_release_page(client: &Client, url: &str) -> Result<String, String> {
    let response = fetch_release_response(client, url).await?;
    if !response.status().is_success() {
        return Err(format!("GitHub 发布列表返回 HTTP {}", response.status()));
    }
    response.text().await.map_err(|error| error.to_string())
}

fn published_releases(
    page: &str,
    target_runtime: AppRuntime,
) -> impl Iterator<Item = (String, String)> {
    // shortcut: the public cards exclude unpublished tags, until GitHub offers an equivalent feed.
    page.split("<section ").skip(1).filter_map(move |section| {
        let attributes = section.split_once('>')?.0;
        let tag = attributes.split_ascii_whitespace().find_map(|attribute| {
            attribute
                .strip_prefix("data-release-anchor=\"release-")?
                .strip_suffix('"')
        })?;
        target_runtime.parse_tag(tag)?;
        Some((tag.to_owned(), format!("{RELEASE_TAG}{tag}")))
    })
}

async fn fetch_published_entries(
    client: &Client,
    releases: &str,
    target_runtime: AppRuntime,
) -> Result<Vec<(String, String)>, String> {
    let older_page = format!("{releases}?page=2");
    let (first, second) = tokio::try_join!(
        fetch_release_page(client, releases),
        fetch_release_page(client, &older_page),
    )?;
    Ok(published_releases(&first, target_runtime)
        .chain(published_releases(&second, target_runtime))
        .collect())
}

fn app_update_info_from_entries(
    current: &str,
    current_runtime: AppRuntime,
    target_runtime: AppRuntime,
    include_prereleases: bool,
    entries: &[(String, String)],
) -> AppUpdateInfo {
    let (latest, tag_name, has_update, release_url) = pick_update_for_runtime(
        current,
        current_runtime,
        target_runtime,
        include_prereleases,
        entries,
    );
    let channel = if include_prereleases { "alpha" } else { "stable" };
    if latest.is_empty() {
        return AppUpdateInfo {
            current_version: current.to_owned(),
            latest_version: String::new(),
            has_update: false,
            release_url: format!("{RELEASES}"),
            install_mode: Some("link".into()),
            tag_name: String::new(),
            runtime: target_runtime.as_str().to_owned(),
            channel: channel.to_owned(),
            current_runtime: current_runtime.as_str().to_owned(),
            requires_uninstall: false,
        };
    }
    let requires_uninstall =
        has_update && update_requires_uninstall(current, current_runtime, target_runtime, &latest);
    AppUpdateInfo {
        current_version: current.to_owned(),
        latest_version: latest,
        has_update,
        release_url,
        install_mode: None,
        tag_name,
        runtime: target_runtime.as_str().to_owned(),
        channel: channel.to_owned(),
        current_runtime: current_runtime.as_str().to_owned(),
        requires_uninstall,
    }
}

async fn check_app_update_from_cdn_at(
    cdn_base: &str,
    current: &str,
    current_runtime: AppRuntime,
    target_runtime: AppRuntime,
    include_prereleases: bool,
) -> Result<Option<AppUpdateInfo>, String> {
    let index = crate::cdn::fetch_app_release_index_at(cdn_base).await?;
    let entries: Vec<(String, String)> = index
        .releases
        .into_iter()
        .filter(|rel| !rel.assets.is_empty() && target_runtime.parse_tag(&rel.tag).is_some())
        .map(|rel| {
            let release_url = if rel.release_url.trim().is_empty() {
                format!("{RELEASE_TAG}{}", rel.tag)
            } else {
                rel.release_url
            };
            (rel.tag, release_url)
        })
        .collect();
    let info = app_update_info_from_entries(
        current,
        current_runtime,
        target_runtime,
        include_prereleases,
        &entries,
    );
    if info.latest_version.is_empty() {
        // Target runtime/channel has not been synced to CDN yet; let GitHub verify authoritatively.
        return Ok(None);
    }
    Ok(Some(info))
}

async fn check_app_update_at(
    client: &Client,
    releases: &str,
    current: &str,
    current_runtime: AppRuntime,
    target_runtime: AppRuntime,
    include_prereleases: bool,
) -> Result<AppUpdateInfo, String> {
    let entries = if !include_prereleases && target_runtime == AppRuntime::Flutter {
        match fetch_stable_release(client, releases).await? {
            Some(entry) => vec![entry],
            None => fetch_published_entries(client, releases, target_runtime).await?,
        }
    } else {
        fetch_published_entries(client, releases, target_runtime).await?
    };
    Ok(app_update_info_from_entries(
        current,
        current_runtime,
        target_runtime,
        include_prereleases,
        &entries,
    ))
}

pub async fn check_app_update(core: &Core) -> Result<AppUpdateInfo, CoreError> {
    let t0 = Instant::now();
    let current = &core.env().app_version;
    let current_runtime = core.runtime();
    let target_runtime = update_runtime(core);
    let include_prereleases = includes_prereleases(core);
    let cdn_result = if let Some(cdn_base) = crate::cdn::configured_cdn_base_url() {
        match check_app_update_from_cdn_at(
            &cdn_base,
            current,
            current_runtime,
            target_runtime,
            include_prereleases,
        )
        .await
        {
            Ok(Some(info)) => Some(Ok(info)),
            Ok(None) => None,
            Err(error) => {
                tracing::warn!(%error, "[check_app_update] CDN index check failed; falling back to GitHub");
                None
            }
        }
    } else {
        None
    };

    let result = match cdn_result {
        Some(res) => res,
        None => {
            let client = cached_client(ClientProfile::AppUpdate(current.clone()), || {
                Client::builder()
                    .user_agent(format!("keytao-app/{current}"))
                    .timeout(Duration::from_secs(8))
                    .https_only(true)
                    .redirect(Policy::none())
            })
            .map_err(CoreError::Other)?;
            check_app_update_at(
                &client,
                RELEASES,
                current,
                current_runtime,
                target_runtime,
                include_prereleases,
            )
            .await
        }
    };
    match &result {
        Ok(_) => tracing::info!(
            "[check_app_update] runtime={}->{}, prereleases={} done in {}ms",
            current_runtime.as_str(),
            target_runtime.as_str(),
            include_prereleases,
            t0.elapsed().as_millis()
        ),
        Err(error) => tracing::warn!(
            "[check_app_update] failed after {}ms: {error}",
            t0.elapsed().as_millis()
        ),
    }
    let mut info = result.map_err(CoreError::Other)?;
    if !info.has_update {
        return Ok(info);
    }
    tokio::task::spawn_blocking(move || {
        info.install_mode = Some(package::install_mode(&info).into());
        info
    })
    .await
    .map_err(|error| CoreError::Other(error.to_string()))
}

#[cfg(test)]
mod tests {
    use super::{
        AppRuntime, AppUpdateInfo, Client, Duration, Policy, check_app_update_at, pick_update,
        pick_update_for_runtime,
    };
    use tokio::{
        io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
        net::TcpListener,
    };

    async fn mock_update_with_runtime(
        current: &str,
        current_runtime: AppRuntime,
        target_runtime: AppRuntime,
        include_prereleases: bool,
        routes: &[(&str, &str)],
    ) -> Result<AppUpdateInfo, String> {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let client = Client::builder()
            .no_proxy()
            .redirect(Policy::none())
            .timeout(Duration::from_secs(5))
            .build()
            .unwrap();
        let base = format!("http://{address}/releases");
        let serve = async {
            for _ in routes {
                let (stream, _) = listener.accept().await.unwrap();
                let mut stream = BufReader::new(stream);
                let mut line = String::new();
                stream.read_line(&mut line).await.unwrap();
                let path = line.split_whitespace().nth(1).unwrap();
                let response = routes.iter().find(|(route, _)| *route == path).unwrap().1;
                stream
                    .get_mut()
                    .write_all(response.as_bytes())
                    .await
                    .unwrap();
            }
        };
        let query = check_app_update_at(
            &client,
            &base,
            current,
            current_runtime,
            target_runtime,
            include_prereleases,
        );
        tokio::pin!(query);
        tokio::select! {
            result = &mut query => result,
            () = serve => query.await,
        }
    }

    async fn mock_update(
        current: &str,
        include_prereleases: bool,
        routes: &[(&str, &str)],
    ) -> Result<AppUpdateInfo, String> {
        mock_update_with_runtime(
            current,
            AppRuntime::Flutter,
            AppRuntime::Flutter,
            include_prereleases,
            routes,
        )
        .await
    }

    #[tokio::test]
    async fn stable_checks_the_latest_release_redirect() {
        let update = mock_update("1.2.14-alpha.1", false, &[(
            "/releases/latest",
            "HTTP/1.1 302 Found\r\nLocation: tag/v1.2.15\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )]).await.unwrap();
        assert!(update.has_update);
        assert_eq!(update.latest_version, "1.2.15");
        assert_eq!(update.tag_name, "v1.2.15");
        assert_eq!(update.runtime, "flutter");
        assert_eq!(update.channel, "stable");
        assert_eq!(
            update.release_url,
            "https://github.com/xkinput/keytao-app/releases/tag/v1.2.15"
        );
    }

    #[tokio::test]
    async fn alpha_uses_published_releases_from_both_pages_and_ignores_exact_tags() {
        let update = mock_update("2.4.0", true, &[
            ("/releases", concat!(
                "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n",
                "<section data-release-anchor=\"release-exact-v6.0.0-alpha.5\"></section>",
                "<section data-release-anchor=\"release-v2.4.1-alpha.2\">",
                "<a href=\"/xkinput/keytao-app/releases/tag/v9.9.9\">Mentioned in notes</a></section>",
            )),
            ("/releases?page=2", concat!(
                "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n",
                "<section data-release-anchor=\"release-v2.4.1-alpha.3\"></section>",
            )),
        ]).await.unwrap();
        assert!(update.has_update);
        assert_eq!(update.latest_version, "2.4.1-alpha.3");
        assert_eq!(update.tag_name, "v2.4.1-alpha.3");
        assert_eq!(update.runtime, "flutter");
        assert_eq!(update.channel, "alpha");
    }

    #[tokio::test]
    async fn exact_alpha_reads_only_exact_tags_and_ignores_flutter() {
        let update = mock_update_with_runtime(
            "6.0.0-alpha.1",
            AppRuntime::Exact,
            AppRuntime::Exact,
            true,
            &[
                ("/releases", concat!(
                    "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n",
                    "<section data-release-anchor=\"release-v9.0.0\"></section>",
                    "<section data-release-anchor=\"release-exact-v6.0.0-alpha.2\"></section>",
                )),
                ("/releases?page=2", "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n"),
            ],
        )
        .await
        .unwrap();
        assert!(update.has_update);
        assert_eq!(update.latest_version, "6.0.0-alpha.2");
        assert_eq!(update.tag_name, "exact-v6.0.0-alpha.2");
        assert_eq!(update.runtime, "exact");
        assert_eq!(update.channel, "alpha");
    }

    #[tokio::test]
    async fn exact_stable_ignores_exact_alpha_and_returns_no_update_when_none_published() {
        let update = mock_update_with_runtime(
            "6.0.0-alpha.1",
            AppRuntime::Exact,
            AppRuntime::Exact,
            false,
            &[
                ("/releases", concat!(
                    "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n",
                    "<section data-release-anchor=\"release-exact-v6.0.0-alpha.9\"></section>",
                )),
                ("/releases?page=2", "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n"),
            ],
        )
        .await
        .unwrap();
        assert!(!update.has_update);
        assert_eq!(update.latest_version, "");
        assert_eq!(update.runtime, "exact");
        assert_eq!(update.channel, "stable");
    }

    #[tokio::test]
    async fn github_http_errors_are_not_reported_as_no_update() {
        let error = mock_update(
            "1.2.15",
            false,
            &[(
                "/releases/latest",
                "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            )],
        )
        .await
        .err()
        .unwrap();
        assert!(error.contains("403"), "{error}");
    }

    fn rel(tags: &[&str]) -> Vec<(String, String)> {
        tags.iter()
            .map(|t| (t.to_string(), format!("https://example/{t}")))
            .collect()
    }

    #[test]
    fn cross_runtime_switch_reports_update_even_when_version_is_lower() {
        let (latest, tag, has, _) = pick_update_for_runtime(
            "6.0.0-alpha.1",
            AppRuntime::Exact,
            AppRuntime::Flutter,
            false,
            &rel(&["v2.4.0", "exact-v6.0.0-alpha.2"]),
        );
        assert_eq!(latest, "2.4.0");
        assert_eq!(tag, "v2.4.0");
        assert!(has);
    }

    #[test]
    fn alpha_does_not_downgrade_to_older_stable() {
        let (latest, has, _) = pick_update("1.2.1-alpha.92", &rel(&["v1.2.0"]));
        assert_eq!(latest, "1.2.0");
        assert!(!has);
    }

    #[test]
    fn alpha_updates_to_newer_alpha() {
        let (latest, has, url) =
            pick_update("1.2.1-alpha.92", &rel(&["v1.2.1-alpha.93", "v1.2.0"]));
        assert_eq!(latest, "1.2.1-alpha.93");
        assert!(has);
        assert_eq!(url, "https://example/v1.2.1-alpha.93");
    }

    #[test]
    fn alpha_updates_to_same_stable() {
        let (latest, has, _) = pick_update("1.2.1-alpha.92", &rel(&["v1.2.1"]));
        assert_eq!(latest, "1.2.1");
        assert!(has);
    }

    #[test]
    fn stable_equal_is_no_update() {
        assert!(!pick_update("1.2.0", &rel(&["v1.2.0"])).1);
    }

    #[test]
    fn unparsable_current_is_no_update() {
        assert!(!pick_update("dev", &rel(&["v9.9.9"])).1);
    }

    #[test]
    fn unparsable_tags_are_skipped() {
        let (latest, has, _) = pick_update("1.2.0", &rel(&["nightly", "garbage"]));
        assert_eq!(latest, "");
        assert!(!has);
    }

    #[test]
    fn numeric_prerelease_ordering() {
        let (latest, has, _) = pick_update(
            "1.2.1-alpha.92",
            &rel(&["v1.2.1-alpha.100", "v1.2.1-alpha.99"]),
        );
        assert_eq!(latest, "1.2.1-alpha.100");
        assert!(has);
    }

    #[test]
    fn cross_runtime_and_cross_major_require_uninstall_first() {
        // Cross-runtime switches always require uninstalling the existing app first.
        assert!(super::update_requires_uninstall(
            "2.4.0",
            AppRuntime::Flutter,
            AppRuntime::Exact,
            "6.0.0-alpha.1"
        ));
        assert!(super::update_requires_uninstall(
            "6.0.0-alpha.1",
            AppRuntime::Exact,
            AppRuntime::Flutter,
            "2.4.0"
        ));
        // Same runtime, cross-major jump also requires uninstalling first.
        assert!(super::update_requires_uninstall(
            "2.4.0",
            AppRuntime::Flutter,
            AppRuntime::Flutter,
            "3.0.0"
        ));
        assert!(super::update_requires_uninstall(
            "6.0.0-alpha.1",
            AppRuntime::Exact,
            AppRuntime::Exact,
            "7.0.0"
        ));
        // Same runtime, same major version allows normal in-place upgrade.
        assert!(!super::update_requires_uninstall(
            "2.4.0",
            AppRuntime::Flutter,
            AppRuntime::Flutter,
            "2.5.0"
        ));
        assert!(!super::update_requires_uninstall(
            "6.0.0-alpha.1",
            AppRuntime::Exact,
            AppRuntime::Exact,
            "6.0.0-alpha.2"
        ));
        assert!(!super::update_requires_uninstall(
            "6.0.0-alpha.1",
            AppRuntime::Exact,
            AppRuntime::Exact,
            "6.0.0"
        ));
    }

    #[tokio::test]
    async fn cdn_release_index_picks_matching_channel_and_falls_back_when_track_missing() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let index_json = serde_json::json!({
            "schemaVersion": 1,
            "releases": [
                {
                    "tag": "v2.5.0-alpha.2",
                    "version": "2.5.0-alpha.2",
                    "runtime": "flutter",
                    "prerelease": true,
                    "releaseUrl": "https://github.com/xkinput/keytao-app/releases/tag/v2.5.0-alpha.2",
                    "assets": [{ "name": "keytao-app-2.5.0-alpha.2-macos-arm64.dmg", "size": 10, "sha256": "ab".repeat(32), "url": format!("{base}/releases/app/v2.5.0-alpha.2/keytao-app-2.5.0-alpha.2-macos-arm64.dmg") }]
                },
                {
                    "tag": "v2.4.2",
                    "version": "2.4.2",
                    "runtime": "flutter",
                    "prerelease": false,
                    "releaseUrl": "https://github.com/xkinput/keytao-app/releases/tag/v2.4.2",
                    "assets": [{ "name": "keytao-app-2.4.2-macos-arm64.dmg", "size": 10, "sha256": "cd".repeat(32), "url": format!("{base}/releases/app/v2.4.2/keytao-app-2.4.2-macos-arm64.dmg") }]
                }
            ]
        })
        .to_string();

        let server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let mut stream = BufReader::new(stream);
            let mut line = String::new();
            stream.read_line(&mut line).await.unwrap();
            assert!(line.contains("/releases/app/index.json"));
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                index_json.len(),
                index_json
            );
            stream.get_mut().write_all(response.as_bytes()).await.unwrap();
        });

        let stable = super::check_app_update_from_cdn_at(
            &base,
            "2.4.0",
            AppRuntime::Flutter,
            AppRuntime::Flutter,
            false,
        )
        .await
        .unwrap()
        .unwrap();
        assert!(stable.has_update);
        assert_eq!(stable.latest_version, "2.4.2");
        assert_eq!(stable.tag_name, "v2.4.2");

        // Cached index answers alpha and missing-track queries without extra network roundtrips
        let alpha = super::check_app_update_from_cdn_at(
            &base,
            "2.4.2",
            AppRuntime::Flutter,
            AppRuntime::Flutter,
            true,
        )
        .await
        .unwrap()
        .unwrap();
        assert!(alpha.has_update);
        assert_eq!(alpha.latest_version, "2.5.0-alpha.2");

        let missing_exact = super::check_app_update_from_cdn_at(
            &base,
            "6.0.0-alpha.1",
            AppRuntime::Exact,
            AppRuntime::Exact,
            true,
        )
        .await
        .unwrap();
        assert!(missing_exact.is_none());

        server.await.unwrap();
    }
}
