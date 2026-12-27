use crate::{AppRuntime, Core, CoreError, scheme_types::AppUpdateInfo};
use semver::Version;
use std::time::Instant;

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

/// Picks the highest-semver release (tag, release page) for `target_runtime` & `include_prereleases`.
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
            release_url: RELEASES.into(),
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

async fn check_release_index(
    current: &str,
    current_runtime: AppRuntime,
    target_runtime: AppRuntime,
    include_prereleases: bool,
) -> Result<AppUpdateInfo, String> {
    let index = crate::cdn::app_release_index().await?;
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
    let result = check_release_index(
        current,
        current_runtime,
        target_runtime,
        include_prereleases,
    )
    .await;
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
        AppRuntime, AppUpdateInfo, check_release_index, pick_update, pick_update_for_runtime,
    };
    use crate::cdn::{
        tests::{TestCdn, assert_only_the_cdn_was_contacted},
        with_test_cdn_base,
    };
    use serde_json::json;

    async fn check(
        current: &str,
        runtime: AppRuntime,
        include_prereleases: bool,
        tags: &[&str],
    ) -> AppUpdateInfo {
        let cdn = TestCdn::start().await;
        let releases: Vec<_> = tags
            .iter()
            .map(|tag| json!({"tag": tag, "assets": [{"name": "package"}]}))
            .collect();
        cdn.release_index(json!({"schemaVersion": 1, "releases": releases}));
        let check = check_release_index(current, runtime, runtime, include_prereleases);
        let update = with_test_cdn_base(&cdn.base, check).await.unwrap();
        assert_eq!(cdn.requests(), ["/releases/app/index.json"]);
        assert_only_the_cdn_was_contacted();
        update
    }

    #[tokio::test]
    async fn stable_checks_the_release_index_and_ignores_alphas() {
        let tags = ["v2.5.0-alpha.2", "v2.4.2", "v2.4.1"];
        let update = check("2.4.0", AppRuntime::Flutter, false, &tags).await;
        assert!(update.has_update);
        assert_eq!(update.latest_version, "2.4.2");
        assert_eq!(update.tag_name, "v2.4.2");
        assert_eq!(update.runtime, "flutter");
        assert_eq!(update.channel, "stable");
        assert_eq!(
            update.release_url,
            "https://github.com/xkinput/keytao-app/releases/tag/v2.4.2"
        );
        assert!(!check("2.4.2", AppRuntime::Flutter, false, &tags).await.has_update);
    }

    #[tokio::test]
    async fn alpha_takes_the_newest_release_and_ignores_exact_tags() {
        let tags = ["exact-v6.0.0-alpha.5", "v2.4.1-alpha.2", "v2.4.1-alpha.3"];
        let update = check("2.4.0", AppRuntime::Flutter, true, &tags).await;
        assert!(update.has_update);
        assert_eq!(update.latest_version, "2.4.1-alpha.3");
        assert_eq!(update.tag_name, "v2.4.1-alpha.3");
        assert_eq!(update.runtime, "flutter");
        assert_eq!(update.channel, "alpha");
    }

    #[tokio::test]
    async fn exact_alpha_reads_only_exact_tags_and_ignores_flutter() {
        let tags = ["v9.0.0", "exact-v6.0.0-alpha.2"];
        let update = check("6.0.0-alpha.1", AppRuntime::Exact, true, &tags).await;
        assert!(update.has_update);
        assert_eq!(update.latest_version, "6.0.0-alpha.2");
        assert_eq!(update.tag_name, "exact-v6.0.0-alpha.2");
        assert_eq!(update.runtime, "exact");
        assert_eq!(update.channel, "alpha");
    }

    #[tokio::test]
    async fn a_track_without_releases_has_no_update() {
        for (include_prereleases, channel) in [(false, "stable"), (true, "alpha")] {
            let tags = if include_prereleases { ["v2.5.0"] } else { ["exact-v6.0.0-alpha.9"] };
            let update =
                check("6.0.0-alpha.1", AppRuntime::Exact, include_prereleases, &tags).await;
            assert!(!update.has_update);
            assert_eq!(update.latest_version, "");
            assert_eq!(update.runtime, "exact");
            assert_eq!(update.channel, channel);
        }
    }

    #[tokio::test]
    async fn cdn_errors_are_not_reported_as_no_update() {
        let cdn = TestCdn::start().await;
        let check = || {
            let flutter = AppRuntime::Flutter;
            with_test_cdn_base(&cdn.base, check_release_index("2.4.0", flutter, flutter, false))
        };
        for (status, body, message) in [
            (502, "", "下载服务器暂时不可用（HTTP 502），请稍后重试"),
            (200, "<html>", "下载服务器返回的数据无效，请稍后重试"),
        ] {
            cdn.set("/releases/app/index.json", status, body);
            assert_eq!(check().await.err().unwrap(), message);
        }
        cdn.release_index(json!({"releases": [{"tag": "v2.4.2", "assets": [{"name": "a"}]}]}));
        assert!(check().await.unwrap().has_update);
        assert_only_the_cdn_was_contacted();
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
}
