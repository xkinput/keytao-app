use crate::{
    AppRuntime, Core, CoreError,
    http_client::{ClientProfile, cached_client},
    scheme_types::AppUpdateInfo,
};
use reqwest::{Client, redirect::Policy};
use semver::Version;
use std::time::{Duration, Instant};

#[cfg(target_os = "linux")]
mod linux;
mod package;
#[cfg(windows)]
mod windows;
pub(crate) use package::{VerifiedPackage, prune_app_update_cache};
pub use package::{download_app_update, open_app_update_package};

const RELEASES: &str = "https://github.com/xkinput/keytao-app/releases";
const RELEASE_TAG: &str = "https://github.com/xkinput/keytao-app/releases/tag/";

fn parse_version(tag: &str) -> Option<Version> {
    let trimmed = tag.strip_prefix("exact-v").unwrap_or(tag);
    Version::parse(trimmed).ok()
}

pub fn includes_prereleases(core: &Core) -> bool {
    let state = core.lock_state();
    state.exact_update_prereleases.unwrap_or_else(|| {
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
    core.update_state(|state| state.exact_update_prereleases = Some(enabled))
}

/// Returns true when upgrading crosses a SemVer major version boundary (e.g., `6.x` -> `7.x`).
/// Such transitions must not use one-click in-place installation; the user must uninstall first.
pub(crate) fn update_requires_uninstall(current: &str, latest: &str) -> bool {
    match (parse_version(current), parse_version(latest)) {
        (Some(cur), Some(lat)) => cur.major != lat.major,
        _ => false,
    }
}

/// Picks the highest-semver Exact (`exact-v*`) release for `include_prereleases`.
/// Returns `(version, tag_name, has_update, release_url)`.
pub(crate) fn pick_update_for_channel(
    current: &str,
    include_prereleases: bool,
    releases: &[(String, String)],
) -> (String, String, bool, String) {
    let best = releases
        .iter()
        .filter_map(|(tag, url)| {
            let v = AppRuntime::Exact.parse_tag(tag)?;
            if !include_prereleases && !v.pre.is_empty() {
                return None;
            }
            Some((v, tag, url))
        })
        .max_by(|a, b| a.0.cmp(&b.0));
    let Some((latest, tag, url)) = best else {
        return (String::new(), String::new(), false, String::new());
    };
    let has_update = parse_version(current).is_some_and(|cur| latest > cur);
    (latest.to_string(), tag.clone(), has_update, url.clone())
}

#[cfg(test)]
pub(crate) fn pick_update(current: &str, releases: &[(String, String)]) -> (String, bool, String) {
    let (latest, _tag, has_update, url) = pick_update_for_channel(current, true, releases);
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

async fn fetch_release_page(client: &Client, url: &str) -> Result<String, String> {
    let response = fetch_release_response(client, url).await?;
    if !response.status().is_success() {
        return Err(format!("GitHub 发布列表返回 HTTP {}", response.status()));
    }
    response.text().await.map_err(|error| error.to_string())
}

fn published_releases(page: &str) -> impl Iterator<Item = (String, String)> {
    // shortcut: the public cards exclude unpublished tags, until GitHub offers an equivalent feed.
    page.split("<section ").skip(1).filter_map(move |section| {
        let attributes = section.split_once('>')?.0;
        let tag = attributes.split_ascii_whitespace().find_map(|attribute| {
            attribute
                .strip_prefix("data-release-anchor=\"release-")?
                .strip_suffix('"')
        })?;
        AppRuntime::Exact.parse_tag(tag)?;
        Some((tag.to_owned(), format!("{RELEASE_TAG}{tag}")))
    })
}

async fn fetch_published_entries(
    client: &Client,
    releases: &str,
) -> Result<Vec<(String, String)>, String> {
    let older_page = format!("{releases}?page=2");
    let (first, second) = tokio::try_join!(
        fetch_release_page(client, releases),
        fetch_release_page(client, &older_page),
    )?;
    Ok(published_releases(&first)
        .chain(published_releases(&second))
        .collect())
}

async fn check_app_update_at(
    client: &Client,
    releases: &str,
    current: &str,
    include_prereleases: bool,
) -> Result<AppUpdateInfo, String> {
    let entries = fetch_published_entries(client, releases).await?;
    let (latest, tag_name, has_update, release_url) =
        pick_update_for_channel(current, include_prereleases, &entries);
    let channel = if include_prereleases { "alpha" } else { "stable" };
    if latest.is_empty() {
        return Ok(AppUpdateInfo {
            current_version: current.to_owned(),
            latest_version: String::new(),
            has_update: false,
            release_url: RELEASES.into(),
            install_mode: Some("link".into()),
            tag_name: String::new(),
            runtime: AppRuntime::Exact.as_str().to_owned(),
            channel: channel.to_owned(),
            current_runtime: AppRuntime::Exact.as_str().to_owned(),
            requires_uninstall: false,
        });
    }
    let requires_uninstall = has_update && update_requires_uninstall(current, &latest);
    Ok(AppUpdateInfo {
        current_version: current.to_owned(),
        latest_version: latest,
        has_update,
        release_url,
        install_mode: None,
        tag_name,
        runtime: AppRuntime::Exact.as_str().to_owned(),
        channel: channel.to_owned(),
        current_runtime: AppRuntime::Exact.as_str().to_owned(),
        requires_uninstall,
    })
}

pub async fn check_app_update(core: &Core) -> Result<AppUpdateInfo, CoreError> {
    let t0 = Instant::now();
    let current = &core.env().app_version;
    let include_prereleases = includes_prereleases(core);
    let client = cached_client(ClientProfile::AppUpdate(current.clone()), || {
        Client::builder()
            .user_agent(format!("keytao-exact/{current}"))
            .timeout(Duration::from_secs(8))
            .https_only(true)
            .redirect(Policy::none())
    })
    .map_err(CoreError::Other)?;
    let result = check_app_update_at(&client, RELEASES, current, include_prereleases).await;
    match &result {
        Ok(_) => tracing::info!(
            "[check_app_update] prereleases={} done in {}ms",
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
    use super::{AppUpdateInfo, Client, Duration, Policy, check_app_update_at, pick_update};
    use crate::{AppEnv, AppRuntime, Core, CoreEvent, EventSink, Platform};
    use std::{fs, sync::Arc};
    use tokio::{
        io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
        net::TcpListener,
    };

    struct TestSink;
    impl EventSink for TestSink {
        fn emit(&self, _event: CoreEvent) {}
    }

    async fn mock_update(
        current: &str,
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
        let query = check_app_update_at(&client, &base, current, include_prereleases);
        tokio::pin!(query);
        tokio::select! {
            result = &mut query => result,
            () = serve => query.await,
        }
    }

    #[tokio::test]
    async fn exact_alpha_reads_only_exact_tags_and_ignores_flutter() {
        let update = mock_update(
            "6.0.0-alpha.1",
            true,
            &[
                (
                    "/releases",
                    concat!(
                        "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n",
                        "<section data-release-anchor=\"release-v9.0.0\"></section>",
                        "<section data-release-anchor=\"release-exact-v6.0.0-alpha.2\"></section>",
                    ),
                ),
                (
                    "/releases?page=2",
                    "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n",
                ),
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
    async fn exact_refuses_flutter_release_even_when_only_flutter_exists() {
        for include_prereleases in [false, true] {
            let update = mock_update(
                "6.0.0-alpha.1",
                include_prereleases,
                &[
                    (
                        "/releases",
                        concat!(
                            "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n",
                            "<section data-release-anchor=\"release-v9.0.0\"></section>",
                            "<section data-release-anchor=\"release-v9.1.0-alpha.1\"></section>",
                        ),
                    ),
                    (
                        "/releases?page=2",
                        "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n",
                    ),
                ],
            )
            .await
            .unwrap();
            assert!(!update.has_update);
            assert_eq!(update.latest_version, "");
            assert_eq!(update.tag_name, "");
            assert_eq!(update.runtime, "exact");
        }
    }

    #[tokio::test]
    async fn exact_stable_ignores_exact_alpha_and_returns_no_update_when_none_published() {
        let update = mock_update(
            "6.0.0-alpha.1",
            false,
            &[
                (
                    "/releases",
                    concat!(
                        "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n",
                        "<section data-release-anchor=\"release-exact-v6.0.0-alpha.9\"></section>",
                    ),
                ),
                (
                    "/releases?page=2",
                    "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n",
                ),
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
            "6.0.0-alpha.1",
            false,
            &[
                (
                    "/releases",
                    "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                ),
                (
                    "/releases?page=2",
                    "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                ),
            ],
        )
        .await
        .err()
        .unwrap();
        assert!(error.contains("403"), "{error}");
    }

    #[test]
    fn legacy_stored_flutter_runtime_is_ignored_without_dropping_other_settings() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(
            dir.path().join("app-state.json"),
            r#"{
                "auth_token": "kept",
                "user": {"id": 5},
                "onboarding_completed": true,
                "onboarding_initialized": true,
                "legacy_imported": true,
                "exact_update_prereleases": true,
                "exact_update_runtime": "flutter",
                "app_update_runtime": "flutter"
            }"#,
        )
        .unwrap();
        let core = Core::new_with_runtime(
            AppEnv {
                data_dir: dir.path().to_owned(),
                cache_dir: dir.path().join("cache"),
                resource_dir: dir.path().join("resources"),
                app_version: "6.0.0-alpha.1".into(),
                platform: Platform::MacOs,
            },
            Arc::new(TestSink),
            AppRuntime::Exact,
        )
        .unwrap();
        assert_eq!(core.state().auth_token.as_deref(), Some("kept"));
        assert!(super::includes_prereleases(&core));
    }

    fn rel(tags: &[&str]) -> Vec<(String, String)> {
        tags.iter()
            .map(|t| (t.to_string(), format!("https://example/{t}")))
            .collect()
    }

    #[test]
    fn alpha_does_not_downgrade_to_older_stable() {
        let (latest, has, _) = pick_update("6.0.1-alpha.92", &rel(&["exact-v6.0.0"]));
        assert_eq!(latest, "6.0.0");
        assert!(!has);
    }

    #[test]
    fn alpha_updates_to_newer_alpha() {
        let (latest, has, url) = pick_update(
            "6.0.1-alpha.92",
            &rel(&["exact-v6.0.1-alpha.93", "exact-v6.0.0"]),
        );
        assert_eq!(latest, "6.0.1-alpha.93");
        assert!(has);
        assert_eq!(url, "https://example/exact-v6.0.1-alpha.93");
    }

    #[test]
    fn alpha_updates_to_same_stable() {
        let (latest, has, _) = pick_update("6.0.1-alpha.92", &rel(&["exact-v6.0.1"]));
        assert_eq!(latest, "6.0.1");
        assert!(has);
    }

    #[test]
    fn stable_equal_is_no_update() {
        assert!(!pick_update("6.0.0", &rel(&["exact-v6.0.0"])).1);
    }

    #[test]
    fn unparsable_current_is_no_update() {
        assert!(!pick_update("dev", &rel(&["exact-v9.9.9"])).1);
    }

    #[test]
    fn unparsable_and_flutter_tags_are_skipped() {
        let (latest, has, _) = pick_update("6.0.0", &rel(&["v9.9.9", "nightly", "garbage"]));
        assert_eq!(latest, "");
        assert!(!has);
    }

    #[test]
    fn numeric_prerelease_ordering() {
        let (latest, has, _) = pick_update(
            "6.0.1-alpha.92",
            &rel(&["exact-v6.0.1-alpha.100", "exact-v6.0.1-alpha.99"]),
        );
        assert_eq!(latest, "6.0.1-alpha.100");
        assert!(has);
    }

    #[test]
    fn cross_major_requires_uninstall_first() {
        assert!(super::update_requires_uninstall("6.0.0-alpha.1", "7.0.0"));
        assert!(!super::update_requires_uninstall(
            "6.0.0-alpha.1",
            "6.0.0-alpha.2"
        ));
        assert!(!super::update_requires_uninstall("6.0.0-alpha.1", "6.0.0"));
    }
}
