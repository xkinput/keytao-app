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
    if tag.starts_with("exact-") {
        return None;
    }
    let trimmed = tag.strip_prefix('v').unwrap_or(tag);
    Version::parse(trimmed).ok()
}

pub fn includes_prereleases(core: &Core) -> bool {
    let state = core.lock_state();
    state.app_update_prereleases.unwrap_or_else(|| {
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
    core.update_state(|state| state.app_update_prereleases = Some(enabled))
}

/// Picks the highest-semver Flutter (`v*`) release for `include_prereleases`.
/// Returns `(version, tag_name, has_update, release_url)`.
pub(crate) fn pick_update_for_channel(
    current: &str,
    include_prereleases: bool,
    releases: &[(String, String)],
) -> (String, String, bool, String) {
    let best = releases
        .iter()
        .filter_map(|(tag, url)| {
            let v = AppRuntime::Flutter.parse_tag(tag)?;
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

fn app_update_info_from_entries(
    current: &str,
    include_prereleases: bool,
    entries: &[(String, String)],
) -> AppUpdateInfo {
    let (latest, tag_name, has_update, release_url) =
        pick_update_for_channel(current, include_prereleases, entries);
    let channel = if include_prereleases { "alpha" } else { "stable" };
    if latest.is_empty() {
        return AppUpdateInfo {
            current_version: current.to_owned(),
            latest_version: String::new(),
            has_update: false,
            release_url: RELEASES.into(),
            install_mode: Some("link".into()),
            tag_name: String::new(),
            channel: channel.to_owned(),
            notes: String::new(),
        };
    }
    AppUpdateInfo {
        current_version: current.to_owned(),
        latest_version: latest,
        has_update,
        release_url,
        install_mode: None,
        tag_name,
        channel: channel.to_owned(),
        notes: String::new(),
    }
}

async fn check_release_index(
    current: &str,
    include_prereleases: bool,
) -> Result<AppUpdateInfo, String> {
    let index = crate::cdn::app_release_index().await?;
    let mut notes_by_tag = std::collections::HashMap::new();
    let entries: Vec<(String, String)> = index
        .releases
        .into_iter()
        .filter(|rel| {
            !rel.assets.is_empty()
                && (rel.runtime.is_empty() || rel.runtime.eq_ignore_ascii_case("flutter"))
                && AppRuntime::Flutter.parse_tag(&rel.tag).is_some()
        })
        .map(|rel| {
            let release_url = if rel.release_url.trim().is_empty() {
                format!("{RELEASE_TAG}{}", rel.tag)
            } else {
                rel.release_url
            };
            notes_by_tag.insert(rel.tag.clone(), rel.notes);
            (rel.tag, release_url)
        })
        .collect();
    let mut info = app_update_info_from_entries(current, include_prereleases, &entries);
    if !info.tag_name.is_empty() {
        info.notes = notes_by_tag.remove(&info.tag_name).unwrap_or_default();
    }
    Ok(info)
}

pub async fn check_app_update(core: &Core) -> Result<AppUpdateInfo, CoreError> {
    let t0 = Instant::now();
    let current = &core.env().app_version;
    let include_prereleases = includes_prereleases(core);
    let result = check_release_index(current, include_prereleases).await;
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
    use super::{AppUpdateInfo, check_app_update, check_release_index, pick_update};
    use crate::{
        AppEnv, Core, Platform,
        cdn::{
            tests::{TestCdn, assert_only_the_cdn_was_contacted},
            with_test_cdn_base,
        },
        state::STATE_FILE,
    };
    use serde_json::json;
    use std::{fs, sync::Arc};

    async fn check(current: &str, include_prereleases: bool, tags: &[&str]) -> AppUpdateInfo {
        let cdn = TestCdn::start().await;
        let releases: Vec<_> = tags
            .iter()
            .map(|tag| json!({"tag": tag, "assets": [{"name": "package"}]}))
            .collect();
        cdn.release_index(json!({"schemaVersion": 1, "releases": releases}));
        let check = check_release_index(current, include_prereleases);
        let update = with_test_cdn_base(&cdn.base, check).await.unwrap();
        assert_eq!(cdn.requests(), ["/releases/app/index.json"]);
        assert_only_the_cdn_was_contacted();
        update
    }

    fn real_index_with_exact_newest() -> serde_json::Value {
        json!({
            "schemaVersion": 1,
            "generatedAt": "2026-12-30T00:00:00Z",
            "cdnBaseUrl": "https://dl.keytao.rea.ink",
            "repo": "xkinput/keytao-app",
            "latest": {
                "flutter": { "stable": "v4.0.0", "alpha": "v4.0.0-alpha.5" },
                "exact": { "stable": null, "alpha": "exact-v6.0.0-alpha.5" }
            },
            "releases": [
                {
                    "tag": "exact-v6.0.0-alpha.5",
                    "version": "6.0.0-alpha.5",
                    "runtime": "exact",
                    "prerelease": true,
                    "name": "KeyTao (Exact) exact-v6.0.0-alpha.5",
                    "publishedAt": "2026-12-30T00:00:00Z",
                    "releaseUrl": "https://github.com/xkinput/keytao-app/releases/tag/exact-v6.0.0-alpha.5",
                    "assets": [{
                        "name": "keytao-exact-6.0.0-alpha.5-macos-arm64.dmg",
                        "size": 12,
                        "sha256": "a".repeat(64),
                        "key": "releases/app/exact-v6.0.0-alpha.5/keytao-exact-6.0.0-alpha.5-macos-arm64.dmg",
                        "url": "https://dl.keytao.rea.ink/releases/app/exact-v6.0.0-alpha.5/keytao-exact-6.0.0-alpha.5-macos-arm64.dmg"
                    }]
                },
                {
                    "tag": "v4.0.0-alpha.5",
                    "version": "4.0.0-alpha.5",
                    "runtime": "flutter",
                    "prerelease": true,
                    "name": "KeyTao (Flutter) v4.0.0-alpha.5",
                    "publishedAt": "2026-12-29T00:00:00Z",
                    "releaseUrl": "https://github.com/xkinput/keytao-app/releases/tag/v4.0.0-alpha.5",
                    "assets": [{
                        "name": "keytao-app-4.0.0-alpha.5-macos-arm64.dmg",
                        "size": 12,
                        "sha256": "b".repeat(64),
                        "key": "releases/app/v4.0.0-alpha.5/keytao-app-4.0.0-alpha.5-macos-arm64.dmg",
                        "url": "https://dl.keytao.rea.ink/releases/app/v4.0.0-alpha.5/keytao-app-4.0.0-alpha.5-macos-arm64.dmg"
                    }]
                },
                {
                    "tag": "v4.0.0",
                    "version": "4.0.0",
                    "runtime": "flutter",
                    "prerelease": false,
                    "name": "KeyTao (Flutter) v4.0.0",
                    "publishedAt": "2026-12-28T00:00:00Z",
                    "releaseUrl": "https://github.com/xkinput/keytao-app/releases/tag/v4.0.0",
                    "assets": [{
                        "name": "keytao-app-4.0.0-macos-arm64.dmg",
                        "size": 12,
                        "sha256": "c".repeat(64),
                        "key": "releases/app/v4.0.0/keytao-app-4.0.0-macos-arm64.dmg",
                        "url": "https://dl.keytao.rea.ink/releases/app/v4.0.0/keytao-app-4.0.0-macos-arm64.dmg"
                    }]
                }
            ]
        })
    }

    #[tokio::test]
    async fn stable_checks_the_release_index_and_ignores_alphas() {
        let tags = ["v2.5.0-alpha.2", "v2.4.2", "v2.4.1"];
        let update = check("2.4.0", false, &tags).await;
        assert!(update.has_update);
        assert_eq!(update.latest_version, "2.4.2");
        assert_eq!(update.tag_name, "v2.4.2");
        assert_eq!(update.channel, "stable");
        assert_eq!(
            update.release_url,
            "https://github.com/xkinput/keytao-app/releases/tag/v2.4.2"
        );
        assert!(!check("2.4.2", false, &tags).await.has_update);
    }

    #[tokio::test]
    async fn refuses_exact_release_even_when_offered_as_newest_in_real_index_format() {
        let cdn = TestCdn::start().await;
        cdn.release_index(real_index_with_exact_newest());

        // When already on the latest Flutter release, exact-v6.0.0-alpha.5 is refused.
        let on_latest =
            with_test_cdn_base(&cdn.base, check_release_index("4.0.0", true))
                .await
                .unwrap();
        assert!(!on_latest.has_update);
        assert_eq!(on_latest.tag_name, "v4.0.0");

        // When an index only offers an exact-* release, no update is reported.
        let cdn_only_exact = TestCdn::start().await;
        cdn_only_exact.release_index(json!({
            "schemaVersion": 1,
            "latest": {
                "flutter": { "stable": null, "alpha": null },
                "exact": { "stable": "exact-v6.0.0", "alpha": "exact-v6.0.0" }
            },
            "releases": [
                {
                    "tag": "exact-v6.0.0",
                    "version": "6.0.0",
                    "runtime": "exact",
                    "prerelease": false,
                    "assets": [{"name": "keytao-exact-6.0.0-macos-arm64.dmg"}]
                },
                {
                    "tag": "v9.0.0",
                    "version": "9.0.0",
                    "runtime": "exact",
                    "prerelease": false,
                    "assets": [{"name": "keytao-exact-9.0.0-macos-arm64.dmg"}]
                }
            ]
        }));
        for include_prereleases in [false, true] {
            let update = with_test_cdn_base(
                &cdn_only_exact.base,
                check_release_index("3.0.4", include_prereleases),
            )
            .await
            .unwrap();
            assert!(!update.has_update);
            assert_eq!(update.latest_version, "");
            assert_eq!(update.tag_name, "");
        }
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn stored_exact_runtime_from_older_state_is_ignored_and_gets_flutter_updates() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(
            dir.path().join(STATE_FILE),
            r#"{
                "auth_token": "kept-token",
                "user": {"id": 9},
                "onboarding_completed": true,
                "onboarding_initialized": true,
                "legacy_imported": true,
                "app_update_prereleases": true,
                "app_update_runtime": "exact",
                "exact_update_runtime": "exact"
            }"#,
        )
        .unwrap();
        let core = Core::new(
            AppEnv {
                data_dir: dir.path().to_owned(),
                cache_dir: dir.path().join("cache"),
                resource_dir: dir.path().join("resources"),
                app_version: "3.0.4".into(),
                platform: Platform::MacOs,
            },
            Arc::new(crate::tests::NullSink),
        )
        .unwrap();
        assert_eq!(core.state().auth_token.as_deref(), Some("kept-token"));
        assert_eq!(core.state().app_update_prereleases, Some(true));

        let cdn = TestCdn::start().await;
        cdn.release_index(real_index_with_exact_newest());
        let update = with_test_cdn_base(&cdn.base, check_app_update(&core))
            .await
            .unwrap();
        assert!(update.has_update);
        assert_eq!(update.tag_name, "v4.0.0");
        assert_eq!(update.latest_version, "4.0.0");
        assert_eq!(update.channel, "alpha");
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn picked_release_carries_its_own_notes_and_missing_notes_still_work() {
        let cdn = TestCdn::start().await;
        cdn.release_index(json!({
            "schemaVersion": 1,
            "releases": [
                {
                    "tag": "v4.0.0-alpha.3",
                    "notes": "alpha notes",
                    "assets": [{"name": "package"}]
                },
                {
                    "tag": "v3.0.4",
                    "notes": "stable notes",
                    "assets": [{"name": "package"}]
                }
            ]
        }));
        let stable = with_test_cdn_base(&cdn.base, check_release_index("3.0.0", false))
            .await
            .unwrap();
        assert!(stable.has_update);
        assert_eq!(stable.tag_name, "v3.0.4");
        assert_eq!(stable.notes, "stable notes");

        let alpha = with_test_cdn_base(&cdn.base, check_release_index("3.0.0", true))
            .await
            .unwrap();
        assert!(alpha.has_update);
        assert_eq!(alpha.tag_name, "v4.0.0-alpha.3");
        assert_eq!(alpha.notes, "alpha notes");

        let without_notes = check("2.4.0", false, &["v2.4.2"]).await;
        assert!(without_notes.has_update);
        assert_eq!(without_notes.notes, "");
    }

    #[tokio::test]
    async fn cdn_errors_are_not_reported_as_no_update() {
        let cdn = TestCdn::start().await;
        let check = || with_test_cdn_base(&cdn.base, check_release_index("2.4.0", false));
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
}
